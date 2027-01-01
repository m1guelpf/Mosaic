import os
import AppKit
import WebKit
import WebKitSPI
import Foundation
import SQLiteData
import Observation
import Dependencies
import IdentifiedCollections

@MainActor @Observable
final class ExtensionManager: NSObject, WKWebExtensionControllerDelegate {
	typealias CRXDownloader = @Sendable (URL) async throws -> Data

	@ObservationIgnored @Dependency(\.defaultDatabase) private var database
	@ObservationIgnored @Dependency(\.uuid) private var uuid
	@ObservationIgnored @Dependency(\.date.now) private var now

	private(set) var installed: IdentifiedArrayOf<InstalledExtension> = []
	private(set) var runtimeErrors: [UUID: String] = [:]
	private(set) var actionRevision: Int = 0
	private(set) var pinnedActionRevision: Int = 0
	private(set) var metadataRevision: Int = 0
	private var installingCount = 0
	var isInstalling: Bool {
		installingCount > 0
	}

	private struct CachedStaticMetadata {
		let description: String?
		let requestedPatterns: [String]
		let accessesAllSites: Bool
		let hasActiveTabOnly: Bool
		let hasManifestOptionsPage: Bool
		let defaultActionLabel: String?
		let hasSidebar: Bool
		let lazyPatterns: [WKWebExtension.MatchPattern]?
		var iconsBySize: [Int: NSImage] = [:]
	}

	private enum StartState {
		case idle, starting(Task<Void, Never>), started

		var task: Task<Void, Never>? {
			if case let .starting(task) = self { task } else { nil }
		}

		var isIdle: Bool {
			if case .idle = self { true } else { false }
		}
	}

	@MainActor
	private struct ActiveContext {
		let context: WKWebExtensionContext
		var loggedErrors: Set<String> = []
		var lastActivityAt: Date
		var isFreshInstall = false
		private var synthesizedActiveTab = false
		weak var popupAnchor: NSView?
		let sidebars = NSHashTable<_WKWebExtensionSidebar>.weakObjects()

		mutating func apply(_ policy: ExtensionSiteAccessPolicy) {
			if context.isLoaded {
				for case let tab as any WKWebExtensionTab in context.openTabs {
					context.clearUserGesture(in: tab)
				}
			}
			let ext = context.webExtension
			// WebKit uses activeTab for temporary access, even if the extension requested host patterns instead.
			if policy.mode == .onClick, !ext.allRequestedMatchPatterns.isEmpty,
			   !context.hasPermission(.activeTab), !context.permissionStatus(for: .activeTab).isDenied
			{
				context.setPermissionStatus(.grantedExplicitly, for: .activeTab)
				synthesizedActiveTab = true
			} else if synthesizedActiveTab, policy.mode != .onClick {
				context.setPermissionStatus(.unknown, for: .activeTab)
				synthesizedActiveTab = false
			}
			let (grants, denials) = policy.resolvedHostPermissions(for: ext)
			// Apply grants before denials; setting grantedPermissionMatchPatterns clears overlapping denials (e.g. <all_urls>).
			context.grantedPermissionMatchPatterns = Dictionary(uniqueKeysWithValues: grants.map { ($0, .distantFuture) })
			context.deniedPermissionMatchPatterns = Dictionary(uniqueKeysWithValues: denials.map { ($0, .distantFuture) })
		}

		func allowsClick(on url: URL, policy: ExtensionSiteAccessPolicy) -> Bool {
			guard context.hasPermission(.activeTab), !context.permissionStatus(for: url).isDenied else { return false }
			return switch policy.mode {
				case .allAllowed: true
				case .specificSites: false
				case .onClick: !synthesizedActiveTab || context.webExtension.allRequestedMatchPatterns.contains { $0.matches(url) }
			}
		}
	}

	private struct ExtensionRuntime {
		var webExtension: WKWebExtension?
		var active: ActiveContext?
		var staticMetadata: CachedStaticMetadata?

		var context: WKWebExtensionContext? { active?.context }
	}

	private struct ProfileRuntime {
		var controller: WKWebExtensionController?
		var webStoreBridge: ChromeWebStoreBridge?
		var lastCompatCaps: [String: Set<String>] = [:]
		var startState: StartState = .idle

		var isActive: Bool {
			controller != nil || !startState.isIdle
		}
	}

	@ObservationIgnored weak var browserHost: (any ExtensionBrowserHost)? {
		didSet { windowRegistry.browserHost = browserHost }
	}

	@ObservationIgnored var permissionPromptHandler: ((String, String) async -> Bool)?
	@ObservationIgnored var dataStoreProvider: (UUID) -> WKWebsiteDataStore
	@ObservationIgnored let nativeMessaging: NativeMessagingBridge
	@ObservationIgnored let compatBridge: ExtensionCompatBridge
	@ObservationIgnored private let windowRegistry = ExtensionWindowRegistry()
	@ObservationIgnored private let storageRoot: URL?
	@ObservationIgnored private let downloader: CRXDownloader
	@ObservationIgnored private let logger = Logger(subsystem: "build.miguel.Mosaic", category: "Extensions")

	@ObservationIgnored private var profiles: [UUID: ProfileRuntime] = [:]
	@ObservationIgnored private var profileIDByController: [ObjectIdentifier: UUID] = [:]
	@ObservationIgnored private var runtimes: [UUID: ExtensionRuntime] = [:]
	@ObservationIgnored private var activePopup: (extensionID: UUID, popover: NSPopover)?
	@ObservationIgnored private var permissionPromptCount = 0 {
		didSet {
			if (oldValue > 0) != (permissionPromptCount > 0) {
				activePopup?.popover.behavior = popupBehavior
			}
		}
	}

	private var popupBehavior: NSPopover.Behavior {
		permissionPromptCount > 0 ? .applicationDefined : .transient
	}
	@ObservationIgnored private var pendingActionLoads: Set<UUID> = []
	@ObservationIgnored private var isApplyingSiteAccess = false

	init(
		storageRoot: URL? = nil,
		dataStoreProvider: @escaping (UUID) -> WKWebsiteDataStore = { WKWebsiteDataStore(forIdentifier: $0) },
		nativeMessaging: NativeMessagingBridge = NativeMessagingBridge(),
		downloadManager: DownloadManager? = .shared,
		notifications: (any NotificationCenterClient)? = nil,
		downloader: @escaping CRXDownloader = ExtensionInstaller.defaultDownload
	) {
		self.storageRoot = storageRoot ?? (try? MosaicPaths.subdirectory("Extensions"))
		self.dataStoreProvider = dataStoreProvider
		_ = Self.registerExtensionScheme
		self.nativeMessaging = nativeMessaging
		compatBridge = ExtensionCompatBridge(downloadManager: downloadManager, notifications: notifications)
		self.downloader = downloader
		super.init()
		windowRegistry.controllerLookup = { [weak self] in self?.profiles[$0]?.controller }
		compatBridge.hostWindowProvider = { [weak self] in self?.browserHost?.extensionHostWindow() }
		withErrorReporting {
			installed = try database.read { try IdentifiedArray(uniqueElements: InstalledExtension.order(by: \.installedAt).fetchAll($0)) }
		}
	}

	func attach(to configuration: WKWebViewConfiguration, profileID: UUID, isPrivate: Bool) {
		configuration.webExtensionController = controller(for: profileID)
		start(profileID: profileID)
		configuration.userContentController.addUserScript(ExtensionCompatScript.embeddedExtensionFrameUserScript)
		if !isPrivate {
			let bridge = profiles[profileID]?.webStoreBridge ?? {
				let b = ChromeWebStoreBridge(manager: self, profileID: profileID)
				profiles[profileID, default: ProfileRuntime()].webStoreBridge = b
				return b
			}()
			bridge.attach(to: configuration.userContentController)
		}
	}

	func stop() {
		for (profileID, runtime) in profiles {
			runtime.startState.task?.cancel()
			runtime.controller?.delegate = nil
			windowRegistry.removeProfile(profileID)
		}
		for runtime in runtimes.values {
			if let context = runtime.context { stopObserving(context) }
		}
		runtimes.removeAll()
		profiles.removeAll()
		profileIDByController.removeAll()
		pendingActionLoads.removeAll()
		activePopup?.popover.close()
		activePopup = nil
		compatBridge.stop()
		nativeMessaging.disconnectAll(immediate: true)
	}

	func extensions(for profileID: UUID) -> [InstalledExtension] {
		installed.elements.filter { $0.profileID == profileID }
	}

	func activeExtensions(for profileID: UUID, matching predicate: (InstalledExtension) -> Bool = { _ in true }) -> [InstalledExtension] {
		let (controllerPID, privWin) = windowRegistry.resolveProfile(profileID)
		return installed.elements.filter { $0.profileID == controllerPID && $0.isEnabled && (privWin == nil || $0.allowInPrivate) && predicate($0) }
	}

	private func activeContext(for extensionID: UUID, profileID: UUID) -> WKWebExtensionContext? {
		guard let ctx = runtimes[extensionID]?.context,
		      windowRegistry.privateWindow(for: profileID) == nil || ctx.hasAccessToPrivateData else { return nil }
		return ctx
	}

	private func webExtension(for extensionID: UUID) -> WKWebExtension? {
		runtimes[extensionID]?.context?.webExtension ?? runtimes[extensionID]?.webExtension
	}

	private func extensionDirectory(for folderName: String) -> URL? {
		storageRoot?.appending(path: folderName, directoryHint: .isDirectory)
	}

	// MARK: - Window & Tab Lifecycle

	func registerPrivateWindow(host: any ExtensionBrowserHost, sourceProfileID: UUID, privateProfileID: UUID) {
		windowRegistry.registerPrivateWindow(host: host, sourceProfileID: sourceProfileID, privateProfileID: privateProfileID, controller: controller(for: sourceProfileID))
		start(profileID: sourceProfileID)
	}

	func unregisterPrivateWindow(privateProfileID: UUID) {
		windowRegistry.unregisterPrivateWindow(privateProfileID: privateProfileID)
	}

	func notifyWindowFocused(profileID: UUID) {
		windowRegistry.notifyWindowFocused(profileID: profileID)
	}

	func notifyTabOpened(_ tabID: UUID, profileID: UUID) {
		windowRegistry.notifyTabOpened(tabID, profileID: profileID)
	}

	func notifyTabClosed(_ tabID: UUID, profileID: UUID) {
		windowRegistry.notifyTabClosed(tabID, profileID: profileID)
	}

	func notifyTabChanged(_ tabID: UUID, profileID: UUID, properties: WKWebExtension.TabChangedProperties) {
		windowRegistry.notifyTabChanged(tabID, profileID: profileID, properties: properties)
	}

	func unregisterPopupWindow(tabID: UUID, profileID: UUID) {
		windowRegistry.unregisterPopupWindow(tabID: tabID, profileID: profileID)
	}

	func notifyTabActivated(_ tabID: UUID, previousTabID: UUID?, profileID: UUID) {
		windowRegistry.notifyTabActivated(tabID, previousTabID: previousTabID, profileID: profileID)
		actionRevision &+= 1
		if !activeExtensions(for: profileID, matching: \.isPinned).isEmpty {
			pinnedActionRevision &+= 1
		}
	}

	func registerPopupWindow(tabID: UUID, profileID: UUID, window: NSWindow, webView: WKWebView, sourceTabID: UUID? = nil, sourceFrameID: Int = 0, url: URL, onClose: (@MainActor () -> Void)? = nil) {
		windowRegistry.registerPopupWindow(tabID: tabID, profileID: profileID, window: window, webView: webView, url: url, onClose: onClose)
		if let sourceTabID {
			notifyCreatedNavigationTarget(sourceTabID: sourceTabID, sourceFrameID: sourceFrameID, targetTabID: tabID, url: url, profileID: profileID)
		}
	}

	func handleAuthChallenge(_ challenge: WebAuthChallengeInfo, tabID: UUID, profileID: UUID) async -> WebAuthChallengeResponse {
		let ids = activeExtensions(for: profileID).map(\.id)
		guard !ids.isEmpty else { return .defaultHandling }
		return await compatBridge.dispatchAuthChallenge(challenge, tabMeta: windowRegistry.tabMeta(for: tabID, profileID: profileID, url: challenge.url), candidateIDs: ids)
	}

	func notifyCreatedNavigationTarget(sourceTabID: UUID, sourceFrameID: Int = 0, targetTabID: UUID, url: URL, profileID: UUID) {
		let ids = activeExtensions(for: profileID).map(\.id)
		guard !ids.isEmpty else { return }
		let host = windowRegistry.privateWindow(for: profileID)?.host ?? browserHost
		compatBridge.emitCreatedNavigationTarget(
			url: url, sourceFrameID: sourceFrameID,
			sourceTabMeta: windowRegistry.tabMeta(for: sourceTabID, profileID: profileID, url: host?.extensionTabInfo(for: sourceTabID)?.url),
			targetTabMeta: windowRegistry.tabMeta(for: targetTabID, profileID: profileID, url: url),
			extensionIDs: ids
		)
	}

	// MARK: - Controller & Installation

	func controller(for profileID: UUID) -> WKWebExtensionController {
		if let existing = profiles[profileID]?.controller {
			return existing
		}
		let dataStore = dataStoreProvider(profileID)
		let config: WKWebExtensionController.Configuration = dataStore.isPersistent ? .init(identifier: profileID) : .nonPersistent()
		config.defaultWebsiteDataStore = dataStore
		config.webViewConfiguration = MosaicCreateExtensionWebViewConfiguration(dataStore)
		let controller = WKWebExtensionController(configuration: config)
		controller.delegate = self
		profiles[profileID, default: ProfileRuntime()].controller = controller
		profileIDByController[ObjectIdentifier(controller)] = profileID
		controller.didOpenWindow(windowRegistry.windowAdapter(for: profileID))
		return controller
	}

	func hasLoadedController(for profileID: UUID) -> Bool {
		profiles[profileID]?.controller != nil
	}

	static func injectedContentCount(in manifest: [String: Any]) -> Int {
		guard let scripts = manifest["content_scripts"] as? [[String: Any]] else { return 0 }
		return scripts.reduce(0) { total, entry in
			let jsCount = (entry["js"] as? [Any])?.count { ($0 as? String) != ExtensionCompatScript.contentCleanupFilename } ?? 0
			return total + ((entry["css"] as? [Any])?.count ?? 0) + jsCount
		}
	}

	private func matchesActivationURL(
		_ url: URL,
		isPrivate: Bool,
		for record: InstalledExtension,
		lazyPatterns: [WKWebExtension.MatchPattern]?
	) -> Bool {
		guard !isPrivate || record.allowInPrivate else { return false }
		if url.isWebExtension {
			if let baseURL = runtimes[record.id]?.context?.baseURL, baseURL.isSameWebExtensionOrigin(as: url) {
				return true
			}
			return record.matchesHost(url.normalizedHost)
		}
		guard url.isHTTPOrHTTPS, let lazyPatterns else { return false }
		return lazyPatterns.contains { $0.matches(url) } && record.siteAccessPolicy.allowsAutomaticAccess(to: url)
	}

	private func loadBundles(for records: some Sequence<InstalledExtension>) async {
		let toFetch: [(InstalledExtension, URL)] = records.compactMap { record in
			guard runtimes[record.id]?.webExtension == nil, let dirURL = extensionDirectory(for: record.folderName) else { return nil }
			return (record, dirURL)
		}
		guard !toFetch.isEmpty else { return }
		let tasks = toFetch.map { (record, dirURL) in
			(record, Task { @MainActor in try await Self.loadExtensionBundle(for: record, at: dirURL) })
		}
		defer { tasks.forEach { $0.1.cancel() } }
		for (record, task) in tasks {
			guard !Task.isCancelled else { break }
			switch await task.result {
				case let .success(ext):
					if installed[id: record.id] != nil {
						runtimes[record.id, default: ExtensionRuntime()].webExtension = ext
						runtimeErrors.removeValue(forKey: record.id)
					}
				case let .failure(error):
					if installed[id: record.id]?.isEnabled == true {
						runtimeErrors[record.id] = error.localizedDescription
						logger.error("Failed to load extension \(record.name): \(error.localizedDescription)")
					}
			}
		}
	}

	private func prepareAttachments(_ records: some Sequence<InstalledExtension>, profileID: UUID) -> [UUID] {
		let candidates: [(id: UUID, weight: Int)] = records.compactMap { record in
			guard runtimes[record.id]?.context == nil,
			      installed[id: record.id]?.isEnabled == true,
			      let ext = runtimes[record.id]?.webExtension else { return nil }
			return (record.id, Self.injectedContentCount(in: ext.manifest))
		}
		guard !candidates.isEmpty else { return [] }
		_ = controller(for: profileID)
		syncCompatUserScripts(for: profileID)
		// Load large script sets first. WebKit can then send them together to each new process.
		return candidates.sorted { $0.weight > $1.weight }.map(\.id)
	}

	@discardableResult
	private func attach(_ id: UUID, syncCompat: Bool = true) -> Bool {
		guard let record = installed[id: id], record.isEnabled,
		      runtimes[id]?.context == nil, let ext = runtimes[id]?.webExtension else { return false }
		do {
			runtimeErrors.removeValue(forKey: id)
			try attachWebExtension(ext, for: record, syncCompat: syncCompat)
			return true
		} catch {
			runtimeErrors[id] = error.localizedDescription
			logger.error("Failed to load extension \(record.name): \(error.localizedDescription)")
			return false
		}
	}

	private func matchesLiveTabs(_ record: InstalledExtension, urls: [(url: URL, isPrivate: Bool)]) -> Bool {
		guard let patterns = cachedStaticMetadata(for: record.id)?.lazyPatterns else { return true }
		return urls.contains { matchesActivationURL($0.url, isPrivate: $0.isPrivate, for: record, lazyPatterns: patterns) }
	}

	@discardableResult
	private func activateIfNeeded(_ record: InstalledExtension) -> Bool {
		guard matchesLiveTabs(record, urls: windowRegistry.liveURLs(for: record.profileID)) else { return false }
		return attach(record.id)
	}

	private func activateCachedExtension(_ extensionID: UUID, profileID: UUID) -> WKWebExtensionContext? {
		let (controllerPID, privWin) = windowRegistry.resolveProfile(profileID)
		guard let record = installed[id: extensionID], record.profileID == controllerPID, record.isEnabled,
		      privWin == nil || record.allowInPrivate else { return nil }
		if attach(extensionID) {
			bumpAllRevisions()
		}
		guard let ctx = activeContext(for: extensionID, profileID: profileID) else { return nil }
		runtimes[extensionID]?.active?.lastActivityAt = now
		return ctx
	}

	func start(profileID: UUID) {
		guard profiles[profileID]?.startState.isIdle ?? true else { return }
		let enabled = installed.filter { $0.profileID == profileID && $0.isEnabled }
		guard !enabled.isEmpty else {
			profiles[profileID, default: ProfileRuntime()].startState = .started
			return
		}
		let task = Task { @MainActor [weak self] in
			guard let self else { return }
			var span = PerformanceMonitor.shared.begin("ext.startup")
			let pending = enabled.filter { runtimes[$0.id]?.context == nil }
			await loadBundles(for: pending)
			guard !Task.isCancelled else { return }
			let urls = windowRegistry.liveURLs(for: profileID)
			let candidates = pending.filter { matchesLiveTabs($0, urls: urls) }
			let deferred = pending.count - candidates.count
			let ids = prepareAttachments(candidates, profileID: profileID)
			var loadedCount = 0
			for (index, id) in ids.enumerated() {
				// Let WebKit process launch replies between synchronous loads.
				if index > 0 { await Task.yield() }
				guard !Task.isCancelled else { return }
				if attach(id, syncCompat: false) { loadedCount += 1 }
			}
			profiles[profileID]?.startState = .started
			bumpAllRevisions()
			if deferred > 0 {
				logger.info("Deferred \(deferred) site-specific extension(s) for lazy on-demand loading")
			}
			span.finish { [
				"enabled": enabled.count,
				"loaded": loadedCount,
				"deferred": deferred,
			] }
		}
		profiles[profileID, default: ProfileRuntime()].startState = .starting(task)
	}

	func ensureStarted(profileID: UUID) async {
		start(profileID: profileID)
		await profiles[profileID]?.startState.task?.value
	}

	func ensureExtensionsLoaded(for url: URL, profileID: UUID, isPrivate: Bool) async {
		let (controllerPID, privWin) = windowRegistry.resolveProfile(profileID)
		guard let profile = profiles[controllerPID], profile.isActive else { return }
		guard installed.contains(where: { $0.profileID == controllerPID && $0.isEnabled && runtimes[$0.id]?.context == nil }) else { return }
		var span = PerformanceMonitor.shared.begin("ext.lazy_load")
		if let task = profile.startState.task {
			await task.value
		}
		let effectivePrivate = isPrivate || privWin != nil
		let toLoad = installed.filter { record in
			record.profileID == controllerPID && record.isEnabled && runtimes[record.id]?.context == nil
				&& matchesActivationURL(url, isPrivate: effectivePrivate, for: record, lazyPatterns: cachedStaticMetadata(for: record.id)?.lazyPatterns)
		}
		var loadedIDs: [UUID] = []
		for id in prepareAttachments(toLoad, profileID: controllerPID) where attach(id, syncCompat: false) {
			loadedIDs.append(id)
		}
		if !loadedIDs.isEmpty {
			bumpAllRevisions()
			logger.info("Lazily loaded \(loadedIDs.count) site-specific extension(s) for \(url.normalizedHost ?? "page", privacy: .public)")
		}
		span.finish(minMs: 10, always: !loadedIDs.isEmpty) { [
			"host": Perf.host(url, private: effectivePrivate),
			"count": loadedIDs.count,
			"names": loadedIDs.compactMap { installed[id: $0]?.name }.joined(separator: ","),
		] }
	}

	@discardableResult
	func ensureExtensionLoaded(_ extensionID: UUID, profileID: UUID) async -> Bool {
		if activateCachedExtension(extensionID, profileID: profileID) != nil {
			return true
		}
		let (controllerPID, privWin) = windowRegistry.resolveProfile(profileID)
		guard let record = installed[id: extensionID], record.profileID == controllerPID, record.isEnabled,
		      privWin == nil || record.allowInPrivate else { return false }
		await ensureStarted(profileID: controllerPID)
		if runtimes[extensionID]?.webExtension == nil, let current = installed[id: extensionID], current.isEnabled {
			await loadBundles(for: [current])
		}
		return activateCachedExtension(extensionID, profileID: profileID) != nil
	}

	@discardableResult
	func unloadIdleLazyExtensions(pressure: MemoryPressureLevel = .normal, idleTimeoutOverride: TimeInterval? = nil) -> Int {
		let defaultTimeout: TimeInterval = switch pressure {
			case .normal: 600
			case .warning: 120
			case .critical: 0
		}
		let idleTimeout = idleTimeoutOverride ?? defaultTimeout
		let shownPopupID = activePopup?.popover.isShown == true ? activePopup?.extensionID : nil
		var liveURLsByProfile: [UUID: [(url: URL, isPrivate: Bool)]] = [:]
		var toUnload: [UUID] = []

		for record in installed where record.isEnabled {
			guard let active = runtimes[record.id]?.active, !active.isFreshInstall,
			      let lazyPatterns = cachedStaticMetadata(for: record.id)?.lazyPatterns else { continue }
			let liveURLs = liveURLsByProfile[record.profileID] ?? {
				let urls = windowRegistry.liveURLs(for: record.profileID)
				liveURLsByProfile[record.profileID] = urls
				return urls
			}()
			let hasVisibleSidebar = active.sidebars.allObjects.contains { ($0.viewController?.view ?? $0.webView)?.window != nil }
			let hasOpenPort = nativeMessaging.hasOpenPort(for: record.id)
			let stillNeeded = record.id == shownPopupID || hasVisibleSidebar || hasOpenPort || liveURLs.contains {
				matchesActivationURL($0.url, isPrivate: $0.isPrivate, for: record, lazyPatterns: lazyPatterns)
			}
			if stillNeeded {
				runtimes[record.id]?.active?.lastActivityAt = now
			} else if now.timeIntervalSince(active.lastActivityAt) >= idleTimeout {
				toUnload.append(record.id)
			}
		}

		guard !toUnload.isEmpty else { return 0 }
		for id in toUnload {
			unloadFromController(id, keepMetadata: true, syncCompat: false)
		}
		bumpAllRevisions()
		logger.info("Unloaded \(toUnload.count) idle site-specific extension(s)")
		PerformanceMonitor.shared.log("ext.unload") { [
			"count": toUnload.count,
			"pressure": "\(pressure)",
			"names": toUnload.compactMap { installed[id: $0]?.name }.joined(separator: ","),
		] }
		return toUnload.count
	}

	@discardableResult
	func installUnpacked(from sourceURL: URL, profileID: UUID) async throws -> InstalledExtension {
		try await performInstall(profileID: profileID) { destURL in
			try await Task.detached(priority: .utility) { try ExtensionInstaller.copyDirectorySafely(from: sourceURL, to: destURL) }.value
			return nil
		}
	}

	@discardableResult
	func installFromChromeWebStore(_ chromeID: String, profileID: UUID, fallbackName: String? = nil, confirm: (@MainActor (ExtensionInstallPrompt) async -> Bool)? = nil) async throws -> InstalledExtension {
		let normalizedID = chromeID.trimmed.lowercased()
		guard let downloadURL = ChromeWebStore.downloadURL(for: normalizedID) else { throw CRX3Error.invalidCrxID }
		let download = downloader
		return try await performInstall(profileID: profileID, fallbackName: fallbackName, confirm: confirm) { destURL in
			try await ExtensionInstaller.verifyAndExtractCRX(await download(downloadURL), expectedChromeID: normalizedID, to: destURL)
		}
	}

	private func performInstall(profileID: UUID, fallbackName: String? = nil, confirm: (@MainActor (ExtensionInstallPrompt) async -> Bool)? = nil, prepare: @MainActor (URL) async throws -> String?) async throws -> InstalledExtension {
		guard let storageRoot else { throw ExtensionInstallError.storageUnavailable }
		installingCount += 1; defer { installingCount -= 1 }
		let extensionID = uuid(), folderName = extensionID.uuidString
		let destURL = storageRoot.appending(path: folderName, directoryHint: .isDirectory)
		do {
			let verifiedID = try await prepare(destURL)
			let normalized = try await Task.detached(priority: .utility) { try ManifestNormalizer.normalizeDirectory(at: destURL) }.value
			let chromeID = verifiedID ?? normalized.chromeID
			let webExtension: WKWebExtension
			do { webExtension = try await WKWebExtension(resourceBaseURL: destURL) }
			catch { throw ExtensionInstallError.loadFailed(error.localizedDescription) }
			if let confirm {
				let prompt = ExtensionInstaller.makeInstallPrompt(webExtension: webExtension, result: normalized, fallbackName: fallbackName ?? chromeID ?? normalized.name)
				guard await confirm(prompt) else { throw ExtensionInstallError.userCancelled }
			}
			let record = InstalledExtension(
				id: extensionID, profileID: profileID, chromeID: chromeID,
				name: webExtension.displayName ?? normalized.name, version: webExtension.version ?? normalized.version,
				folderName: folderName, isEnabled: true, installedAt: now, manifestMeta: normalized.metadata
			)
			try await database.write { try InstalledExtension.insert { record }.execute($0) }
			installed.append(record)
			try attachWebExtension(webExtension, for: record, isFreshInstall: true)
			bumpAllRevisions()
			return record
		} catch {
			try? FileManager.default.removeItem(at: destURL)
			throw error
		}
	}

	func setEnabled(_ extensionID: UUID, isEnabled: Bool) async {
		updateRecord(extensionID, bumpAction: false) { $0.isEnabled = isEnabled }
		if isEnabled, let record = installed[id: extensionID] {
			await profiles[record.profileID]?.startState.task?.value
			if profiles[record.profileID]?.isActive == true,
			   let current = installed[id: extensionID], current.isEnabled
			{
				await loadBundles(for: [current])
				activateIfNeeded(current)
			}
		} else {
			unloadFromController(extensionID)
		}
		bumpAllRevisions()
	}

	func setPinned(_ extensionID: UUID, isPinned: Bool) {
		updateRecord(extensionID, bumpPinned: true) { $0.isPinned = isPinned }
	}

	func setAllowInPrivate(_ extensionID: UUID, allow: Bool) {
		let isPinned = installed[id: extensionID]?.isPinned == true
		updateRecord(extensionID, bumpPinned: isPinned) { $0.allowInPrivate = allow }
		if let ctx = runtimes[extensionID]?.context {
			ctx.hasAccessToPrivateData = allow
		} else if allow, let record = installed[id: extensionID], profiles[record.profileID]?.isActive == true,
		          activateIfNeeded(record)
		{
			bumpAllRevisions()
		}
	}

	@discardableResult
	func updateSiteAccess<R>(for extensionID: UUID, _ mutate: (inout ExtensionSiteAccessPolicy) -> R) -> R {
		var policy = siteAccessPolicy(for: extensionID)
		let result = mutate(&policy)
		guard let existing = installed[id: extensionID], policy != existing.siteAccessPolicy else { return result }
		updateRecord(extensionID, bumpAction: false) { $0.siteAccessPolicy = policy }
		if runtimes[extensionID]?.active != nil {
			applySiteAccess(for: extensionID, policy: policy)
		} else if profiles[existing.profileID]?.isActive == true, let record = installed[id: extensionID], activateIfNeeded(record) {
			bumpAllRevisions()
		}
		return result
	}

	func siteAccessPolicy(for extensionID: UUID) -> ExtensionSiteAccessPolicy {
		installed[id: extensionID]?.siteAccessPolicy ?? ExtensionSiteAccessPolicy()
	}

	private func purgeExtension(id: UUID, folderName: String?, syncCompat: Bool = true) {
		unloadFromController(id, keepMetadata: false, syncCompat: syncCompat)
		runtimeErrors.removeValue(forKey: id)
		runtimes.removeValue(forKey: id)
		if let folderName, let dirURL = extensionDirectory(for: folderName) {
			try? FileManager.default.removeItem(at: dirURL)
		}
	}

	func uninstall(_ extensionID: UUID) async {
		let folderName = installed.remove(id: extensionID)?.folderName
		purgeExtension(id: extensionID, folderName: folderName)
		withErrorReporting { try database.write { try InstalledExtension.find(extensionID).delete().execute($0) } }
		bumpAllRevisions()
	}

	func removeProfile(_ profileID: UUID) {
		profiles[profileID]?.startState.task?.cancel()
		let removed = installed.filter { $0.profileID == profileID }
		installed.removeAll { $0.profileID == profileID }
		for record in removed {
			purgeExtension(id: record.id, folderName: record.folderName, syncCompat: false)
		}
		windowRegistry.removeProfile(profileID)
		if let removed = profiles.removeValue(forKey: profileID)?.controller {
			profileIDByController.removeValue(forKey: ObjectIdentifier(removed))
		}
		bumpAllRevisions()
	}

	// MARK: - Toolbar, Details & Navigation

	func toolbarItems(for profileID: UUID, activeTabID: UUID?, pinnedOnly: Bool = false) -> [ExtensionToolbarItem] {
		let tab = activeTabID.map { windowRegistry.tabAdapter(for: $0, profileID: profileID) }
		return activeExtensions(for: profileID, matching: pinnedOnly ? \.isPinned : { _ in true }).compactMap { record in
			if let ctx = runtimes[record.id]?.context {
				guard let action = ctx.action(for: tab) else { return nil }
				return ExtensionToolbarItem(
					id: record.id, label: action.label.isEmpty ? record.name : action.label, badgeText: action.badgeText,
					icon: action.icon(for: CGSize(width: 20, height: 20)) ?? ctx.webExtension.icon(for: CGSize(width: 20, height: 20)),
					hasSidebar: ctx.sidebar(for: tab) != nil,
					hasOptionsPage: ctx.optionsPageURL != nil, isPinned: record.isPinned
				)
			}
			guard let meta = cachedStaticMetadata(for: record.id) else { return nil }
			return ExtensionToolbarItem(
				id: record.id, label: meta.defaultActionLabel ?? record.name, badgeText: "",
				icon: icon(for: record.id, size: CGSize(width: 20, height: 20)),
				hasSidebar: meta.hasSidebar,
				hasOptionsPage: meta.hasManifestOptionsPage, isPinned: record.isPinned
			)
		}
	}

	func triggerAction(for extensionID: UUID, profileID: UUID, activeTabID: UUID?, relativeTo anchor: NSView) {
		if let ctx = activateCachedExtension(extensionID, profileID: profileID) {
			performLoadedAction(ctx, extensionID: extensionID, profileID: profileID, activeTabID: activeTabID, relativeTo: anchor)
			return
		}
		guard installed[id: extensionID]?.isEnabled == true, pendingActionLoads.insert(extensionID).inserted else { return }
		Task { @MainActor [weak self, weak anchor] in
			defer { self?.pendingActionLoads.remove(extensionID) }
			guard let self,
			      await self.ensureExtensionLoaded(extensionID, profileID: profileID),
			      let anchor, anchor.window != nil,
			      let ctx = self.activeContext(for: extensionID, profileID: profileID) else { return }
			self.performLoadedAction(ctx, extensionID: extensionID, profileID: profileID, activeTabID: activeTabID, relativeTo: anchor)
		}
	}

	private func performLoadedAction(_ ctx: WKWebExtensionContext, extensionID: UUID, profileID: UUID, activeTabID: UUID?, relativeTo anchor: NSView) {
		let tab = activeTabID.map { windowRegistry.tabAdapter(for: $0, profileID: profileID) }
		runtimes[extensionID]?.active?.popupAnchor = anchor
		ctx.performAction(for: tab)
	}

	func preloadMetadata(for profileID: UUID) async {
		let pending = installed.filter { $0.profileID == profileID && webExtension(for: $0.id) == nil }
		guard !pending.isEmpty else { return }
		await loadBundles(for: pending)
		if pending.contains(where: { webExtension(for: $0.id) != nil }) {
			metadataRevision &+= 1
		}
	}

	private func cachedStaticMetadata(for extensionID: UUID) -> CachedStaticMetadata? {
		if let cached = runtimes[extensionID]?.staticMetadata {
			return cached
		}
		guard let ext = webExtension(for: extensionID) else { return nil }
		let requested = ExtensionInstaller.requestedSitePatterns(for: ext)
		let manifest = ext.manifest
		let hasSidebar = manifest["side_panel"] != nil || manifest["sidebar_action"] != nil
		let lazyPatterns = installed[id: extensionID].flatMap { ExtensionInstaller.lazyActivationPatterns(for: ext, record: $0, requested: requested) }
		let meta = CachedStaticMetadata(
			description: ext.displayDescription?.nonEmptyTrimmed,
			requestedPatterns: requested.allSites ? [] : requested.patterns.map(\.string).sorted(),
			accessesAllSites: requested.allSites,
			hasActiveTabOnly: requested.patterns.isEmpty && ext.requestedPermissions.contains(.activeTab),
			hasManifestOptionsPage: ext.hasOptionsPage,
			defaultActionLabel: ext.displayActionLabel?.nonEmptyTrimmed ?? ext.displayName?.nonEmptyTrimmed,
			hasSidebar: hasSidebar,
			lazyPatterns: lazyPatterns
		)
		runtimes[extensionID, default: ExtensionRuntime()].staticMetadata = meta
		return meta
	}

	func icon(for extensionID: UUID, size: CGSize) -> NSImage? {
		let key = Int(size.width.rounded())
		if let cached = runtimes[extensionID]?.staticMetadata?.iconsBySize[key] {
			return cached
		}
		guard let image = webExtension(for: extensionID)?.icon(for: size) ?? runtimes[extensionID]?.context?.action(for: nil)?.icon(for: size) else { return nil }
		if cachedStaticMetadata(for: extensionID) != nil {
			runtimes[extensionID]?.staticMetadata?.iconsBySize[key] = image
		}
		return image
	}

	func details(for extensionID: UUID, iconSize: CGSize) -> ExtensionDetails {
		let ctx = runtimes[extensionID]?.context
		let meta = cachedStaticMetadata(for: extensionID)
		return ExtensionDetails(
			icon: icon(for: extensionID, size: iconSize),
			description: meta?.description,
			requestedPatterns: meta?.requestedPatterns ?? [],
			permissions: ManifestNormalizer.permissionDescriptions(for: installed[id: extensionID]?.manifestMeta.requiredPermissions ?? []),
			accessesAllSites: meta?.accessesAllSites ?? false,
			hasActiveTabOnly: meta?.hasActiveTabOnly ?? false,
			hasOptionsPage: ctx?.optionsPageURL != nil || (meta?.hasManifestOptionsPage ?? false),
			siteAccessPolicy: siteAccessPolicy(for: extensionID)
		)
	}

	func webViewConfiguration(for url: URL, profileID: UUID) -> (configuration: WKWebViewConfiguration, baseURL: URL)? {
		let (controllerPID, privWin) = windowRegistry.resolveProfile(profileID)
		guard url.isWebExtension, let controller = profiles[controllerPID]?.controller else { return nil }
		guard let ctx = runtimes.values.compactMap(\.context).first(where: {
			$0.webExtensionController === controller
				&& $0.baseURL.isSameWebExtensionOrigin(as: url)
				&& (privWin == nil || $0.hasAccessToPrivateData)
		}), let config = ctx.webViewConfiguration else { return nil }
		return (config, ctx.baseURL)
	}

	func resolveExtensionNavigationURL(_ url: URL, profileID: UUID) -> URL? {
		guard url.isWebExtension, let host = url.normalizedHost,
		      let record = activeExtensions(for: profileID, matching: { $0.matchesHost(host) }).first,
		      let ctx = activateCachedExtension(record.id, profileID: profileID) else { return nil }
		let rawPath = url.path(percentEncoded: false)
		let resourcePath = rawPath.hasPrefix("/") ? String(rawPath.dropFirst()) : rawPath
		guard !resourcePath.isEmpty, !resourcePath.split(separator: "/").contains(".."),
		      ExtensionInstaller.isNavigableExtensionResource(resourcePath, manifest: ctx.webExtension.manifest),
		      var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
		      let targetScheme = ctx.baseURL.scheme, let targetHost = ctx.baseURL.host(percentEncoded: false) else { return nil }
		components.scheme = targetScheme; components.host = targetHost
		return components.url
	}

	func resolveExtensionNavigationURLAsync(_ url: URL, profileID: UUID) async -> URL? {
		if let resolved = resolveExtensionNavigationURL(url, profileID: profileID) {
			return resolved
		}
		guard url.isWebExtension else { return nil }
		let (controllerPID, _) = windowRegistry.resolveProfile(profileID)
		await profiles[controllerPID]?.startState.task?.value
		return resolveExtensionNavigationURL(url, profileID: profileID)
	}

	@discardableResult
	func openOptionsPage(for extensionID: UUID) async -> Bool {
		guard let record = installed[id: extensionID],
		      await ensureExtensionLoaded(extensionID, profileID: record.profileID),
		      let ctx = runtimes[extensionID]?.context else { return false }
		return openOptionsPage(for: ctx, profileID: record.profileID)
	}

	@discardableResult
	private func openOptionsPage(for context: WKWebExtensionContext, profileID: UUID) -> Bool {
		guard let url = context.optionsPageURL, browserHost?.extensionOpenTab(url: url, profileID: profileID, activate: true, pinned: false) != nil else { return false }
		browserHost?.extensionHostWindow()?.makeKeyAndOrderFront(nil)
		return true
	}

	func sidebarHandle(for extensionID: UUID, profileID: UUID, activeTabID: UUID?) -> _WKWebExtensionSidebar? {
		guard let ctx = activateCachedExtension(extensionID, profileID: profileID),
		      let handle = ctx.sidebar(for: activeTabID.map { windowRegistry.tabAdapter(for: $0, profileID: profileID) }) else { return nil }
		runtimes[extensionID]?.active?.sidebars.add(handle)
		return handle
	}

	// MARK: - Loading & Unloading

	private static func loadExtensionBundle(for record: InstalledExtension, at dirURL: URL) async throws -> WKWebExtension {
		let metadata = record.manifestMeta
		await Task.detached(priority: .utility) {
			try? ManifestNormalizer.prepareBundleForLoad(at: dirURL, metadata: metadata)
		}.value
		return try await WKWebExtension(resourceBaseURL: dirURL)
	}

	private static let registerExtensionScheme: Void = { WKWebExtension.MatchPattern.registerCustomURLScheme(URL.webExtensionScheme) }()

	private func baseURL(for record: InstalledExtension) -> URL? {
		if let rawID = record.chromeID?.lowercased(), ChromeWebStore.isValidExtensionID(rawID),
		   let chromeURL = URL(string: "\(URL.webExtensionScheme)://\(rawID)/"),
		   installed.first(where: { $0.profileID == record.profileID && $0.isEnabled && $0.chromeID?.lowercased() == rawID })?.id == record.id,
		   !(profiles[record.profileID]?.controller?.extensionContexts.contains(where: { $0.baseURL == chromeURL && $0.uniqueIdentifier != record.id.uuidString }) ?? false)
		{
			return chromeURL
		}
		return URL(string: "\(URL.webExtensionScheme)://\(record.id.uuidString.lowercased())/")
	}

	private func attachWebExtension(_ ext: WKWebExtension, for record: InstalledExtension, syncCompat: Bool = true, isFreshInstall: Bool = false) throws {
		try PerformanceMonitor.shared.traceMain("ext.attach") {
			let ctrl = controller(for: record.profileID)
			let ctx = WKWebExtensionContext(for: ext)
			ctx.uniqueIdentifier = record.id.uuidString
			if let url = baseURL(for: record) {
				ctx.baseURL = url
			}
			ctx.isInspectable = true
			ctx.hasAccessToPrivateData = record.allowInPrivate
			ext.requestedPermissions.forEach { ctx.setPermissionStatus(.grantedExplicitly, for: $0) }
			var active = ActiveContext(context: ctx, lastActivityAt: now, isFreshInstall: isFreshInstall)
			active.apply(record.siteAccessPolicy)
			if record.manifestMeta.needsCompatBridge, let dirURL = extensionDirectory(for: record.folderName) {
				compatBridge.register(extensionID: record.id, permissions: Set(record.manifestMeta.compatPermissions), bundleDirectory: dirURL, baseURL: ctx.baseURL, context: ctx)
			}
			if syncCompat {
				syncCompatUserScripts(for: record.profileID, freshInstallID: isFreshInstall ? record.id : nil)
			}
			do { try ctrl.load(ctx) }
			catch {
				compatBridge.unregister(extensionID: record.id)
				if syncCompat {
					syncCompatUserScripts(for: record.profileID)
				}
				throw error
			}
			var runtime = runtimes[record.id] ?? ExtensionRuntime()
			runtime.webExtension = ext
			runtime.active = active
			runtimes[record.id] = runtime
			windowRegistry.markTabsOpened(browserHost?.extensionTabIDs(for: record.profileID) ?? [])
			if let store = ctx.webViewConfiguration?.websiteDataStore, store.isPersistent {
				store.logUserInteraction(for: ctx.baseURL) {}
			}
			syncContextErrors(ctx, extensionID: record.id)
			startObserving(ctx)
		}
	}

	private static let optionalHostNotifications: [Notification.Name] = [
		WKWebExtensionContext.permissionMatchPatternsWereGrantedNotification,
		WKWebExtensionContext.permissionMatchPatternsWereDeniedNotification,
		WKWebExtensionContext.grantedPermissionMatchPatternsWereRemovedNotification,
		WKWebExtensionContext.deniedPermissionMatchPatternsWereRemovedNotification,
	]

	private func startObserving(_ context: WKWebExtensionContext) {
		NotificationCenter.default.addObserver(self, selector: #selector(contextDidChange), name: WKWebExtensionContext.errorsDidUpdateNotification, object: context)
		guard !context.webExtension.optionalPermissionMatchPatterns.isEmpty else { return }
		for name in Self.optionalHostNotifications {
			NotificationCenter.default.addObserver(self, selector: #selector(contextDidChange), name: name, object: context)
		}
	}

	@objc private func contextDidChange(_ notification: Notification) {
		guard let context = notification.object as? WKWebExtensionContext, let record = activeRecord(for: context) else { return }
		if notification.name == WKWebExtensionContext.errorsDidUpdateNotification {
			syncContextErrors(context, extensionID: record.id)
		} else {
			syncOptionalHosts(from: context, id: record.id)
		}
	}

	private func applySiteAccess(for id: UUID, policy: ExtensionSiteAccessPolicy) {
		guard runtimes[id]?.active != nil else { return }
		isApplyingSiteAccess = true
		defer { isApplyingSiteAccess = false }
		runtimes[id]?.active?.apply(policy)
	}

	private func syncOptionalHosts(from context: WKWebExtensionContext, id: UUID) {
		guard !isApplyingSiteAccess, let record = installed[id: id], record.siteAccessPolicy.mode == .allAllowed else { return }
		let updated = ExtensionSiteAccessPolicy.optionalHostDecisions(in: context)
		guard updated != record.siteAccessPolicy.optionalHosts else { return }
		updateRecord(id, bumpAction: false) { $0.siteAccessPolicy.optionalHosts = updated }
	}

	private func stopObserving(_ context: WKWebExtensionContext) {
		NotificationCenter.default.removeObserver(self, name: nil, object: context)
	}

	private func activeRecord(for context: WKWebExtensionContext) -> InstalledExtension? {
		guard let id = UUID(uuidString: context.uniqueIdentifier), runtimes[id]?.context === context else { return nil }
		return installed[id: id]
	}

	private func syncCompatUserScripts(for profileID: UUID, freshInstallID: UUID? = nil) {
		guard let ucc = profiles[profileID]?.controller?.configuration.webViewConfiguration?.userContentController else { return }
		var capsByHost: [String: Set<String>] = [:]
		for record in installed where record.profileID == profileID && record.isEnabled {
			let isFresh = record.id == freshInstallID || runtimes[record.id]?.active?.isFreshInstall == true
			let webExt = runtimes[record.id]?.webExtension
			guard webExt != nil || record.id == freshInstallID else { continue }
			let suppressInstall = !isFresh && !record.manifestMeta.hasServiceWorker && webExt?.hasBackgroundContent == true
			guard record.manifestMeta.needsCompatBridge || suppressInstall,
			      let host = (runtimes[record.id]?.context?.baseURL ?? baseURL(for: record))?.host(percentEncoded: false) else { continue }
			var caps = Set(record.manifestMeta.compatPermissions)
			if suppressInstall { caps.insert(ExtensionCompatScript.suppressInstallCap) }
			capsByHost[host.lowercased()] = caps
		}
		guard profiles[profileID]?.lastCompatCaps != capsByHost else { return }
		profiles[profileID]?.lastCompatCaps = capsByHost
		ucc.removeAllUserScripts()
		guard !capsByHost.isEmpty else { return }
		ucc.addUserScript(ExtensionCompatScript.makeMultiHostConfigScript(capsByHost: capsByHost))
		ucc.addUserScript(ExtensionCompatScript.sharedMultiHostBodyScript)
	}

	private func syncContextErrors(_ context: WKWebExtensionContext, extensionID: UUID) {
		let messages = MosaicExtensionContextErrorMessages(context)
		guard let last = messages.last else { runtimeErrors.removeValue(forKey: extensionID); return }
		runtimeErrors[extensionID] = last
		let extName = context.webExtension.displayName ?? installed[id: extensionID]?.name ?? extensionID.uuidString
		var seen = runtimes[extensionID]?.active?.loggedErrors ?? []
		guard seen.count < 64 else { return }
		for raw in messages {
			let sanitized = raw.replacing(/((?:https?|wss?|chrome-extension):\/\/[^\s'"<>?#]+)[?#][^\s'"<>]*/) { "\($0.output.1)" }
			if seen.insert(sanitized).inserted {
				logger.error("Extension error [\(extName, privacy: .public)]: \(sanitized, privacy: .public)")
				if seen.count >= 64 {
					break
				}
			}
		}
		runtimes[extensionID]?.active?.loggedErrors = seen
	}

	private func unloadFromController(_ extensionID: UUID, keepMetadata: Bool = true, syncCompat: Bool = true) {
		compatBridge.unregister(extensionID: extensionID)
		nativeMessaging.disconnectAll(for: extensionID)
		guard var runtime = runtimes[extensionID], let active = runtime.active else { return }
		stopObserving(active.context)
		runtime.active = nil
		if activePopup?.extensionID == extensionID {
			activePopup?.popover.close()
			activePopup = nil
		}
		if keepMetadata && !active.isFreshInstall {
			runtime.webExtension = active.context.webExtension
			runtimes[extensionID] = runtime
		} else {
			runtimes.removeValue(forKey: extensionID)
		}
		if let ctrl = active.context.webExtensionController {
			let pid = profileID(for: ctrl)
			try? ctrl.unload(active.context)
			if syncCompat, let pid {
				syncCompatUserScripts(for: pid)
			}
		}
	}

	private func profileID(for controller: WKWebExtensionController) -> UUID? {
		profileIDByController[ObjectIdentifier(controller)]
	}

	private func bumpAllRevisions() {
		actionRevision &+= 1
		pinnedActionRevision &+= 1
		metadataRevision &+= 1
	}

	private func updateRecord(_ id: UUID, bumpAction: Bool = true, bumpPinned: Bool = false, _ mutate: (inout InstalledExtension) -> Void) {
		guard installed[id: id] != nil else { return }
		mutate(&installed[id: id]!)
		let updated = installed[id: id]!
		withErrorReporting { try database.write { try InstalledExtension.upsert { updated }.execute($0) } }
		if bumpAction {
			actionRevision &+= 1
		}
		if bumpPinned {
			pinnedActionRevision &+= 1
		}
	}

	// MARK: - WKWebExtensionControllerDelegate

	func webExtensionController(_ controller: WKWebExtensionController, openWindowsFor context: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
		profileID(for: controller).map { windowRegistry.openWindows(for: $0, includePrivate: context.hasAccessToPrivateData) } ?? []
	}

	func webExtensionController(_ controller: WKWebExtensionController, focusedWindowFor context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
		profileID(for: controller).flatMap { windowRegistry.focusedWindow(for: $0, includePrivate: context.hasAccessToPrivateData) }
	}

	func webExtensionController(_ controller: WKWebExtensionController, openNewTabUsing configuration: WKWebExtension.TabConfiguration, for context: WKWebExtensionContext, completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void) {
		let priv = (configuration.window as? MosaicExtensionWindowAdapter).flatMap { $0.isPrivate ? $0 : nil }
		guard let pid = profileID(for: controller), priv == nil || context.hasAccessToPrivateData,
		      let targetPID = Optional(priv?.hostProfileID ?? pid),
		      let tabID = (priv?.host ?? browserHost)?.extensionOpenTab(url: configuration.url, profileID: targetPID, activate: configuration.shouldBeActive, pinned: priv == nil && configuration.shouldBePinned) else
		{
			completionHandler(nil, nil); return
		}
		completionHandler(windowRegistry.tabAdapter(for: tabID, profileID: targetPID), nil)
	}

	func webExtensionController(_ controller: WKWebExtensionController, openOptionsPageFor extensionContext: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
		if let pid = profileID(for: controller) {
			openOptionsPage(for: extensionContext, profileID: pid)
		}
		completionHandler(nil)
	}

	func webExtensionController(_: WKWebExtensionController, promptForPermissions permissions: Set<WKWebExtension.Permission>, in _: (any WKWebExtensionTab)?, for context: WKWebExtensionContext, completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void) {
		promptAndGrant(permissions.filter { !context.permissionStatus(for: $0).isDenied }, for: context, titleSuffix: "permissions", message: { items in
			let note = items.contains(.nativeMessaging) ? "\n\nNative messaging lets this extension communicate with cooperating native applications on your Mac." : ""
			return "Requested: \(items.map(\.rawValue).sorted().joined(separator: ", "))\(note)"
		}, onDeny: { $0.forEach { context.setPermissionStatus(.deniedExplicitly, for: $0) } }, completionHandler: completionHandler)
	}

	func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext, url: URL) -> Bool {
		guard let record = activeRecord(for: context) else { return false }
		return runtimes[record.id]?.active?.allowsClick(on: url, policy: record.siteAccessPolicy) ?? false
	}

	private static func declaredMatchPatterns(for ext: WKWebExtension) -> Set<WKWebExtension.MatchPattern> {
		ext.allRequestedMatchPatterns.union(ext.optionalPermissionMatchPatterns)
	}

	func webExtensionController(_: WKWebExtensionController, promptForPermissionToAccess urls: Set<URL>, in _: (any WKWebExtensionTab)?, for context: WKWebExtensionContext, completionHandler: @escaping (Set<URL>, Date?) -> Void) {
		let hasActiveTab = context.hasPermission(.activeTab)
		let declared = Self.declaredMatchPatterns(for: context.webExtension)
		let eligible = urls.filter { url in
			!context.permissionStatus(for: url).isDenied && (hasActiveTab || declared.contains { $0.matches(url) })
		}
		promptAndGrant(eligible, for: context, forHosts: true, titleSuffix: "website access", message: { items in
			let hosts = Set(items.compactMap { $0.host(percentEncoded: false) }).sorted().prefix(5).joined(separator: ", ")
			return hosts.isEmpty ? "\(items.count) URL(s)" : hosts
		}, onDeny: { $0.forEach { context.setPermissionStatus(.deniedExplicitly, for: $0) } }, completionHandler: completionHandler)
	}

	func webExtensionController(_: WKWebExtensionController, promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>, in _: (any WKWebExtensionTab)?, for context: WKWebExtensionContext, completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void) {
		let declared = Self.declaredMatchPatterns(for: context.webExtension)
		let eligible = matchPatterns.filter { pattern in
			!context.permissionStatus(for: pattern).isDenied && declared.contains { $0.matches(pattern) }
		}
		promptAndGrant(
			eligible, for: context, forHosts: true, titleSuffix: "host access",
			message: { $0.map(\.string).sorted().prefix(5).joined(separator: ", ") },
			onDeny: { $0.forEach { context.setPermissionStatus(.deniedExplicitly, for: $0) } }, completionHandler: completionHandler
		)
	}

	private func promptAndGrant<T: Hashable>(_ items: Set<T>, for context: WKWebExtensionContext, forHosts: Bool = false, titleSuffix: String, message: (Set<T>) -> String, onDeny: @escaping @MainActor (Set<T>) -> Void, completionHandler: @escaping (Set<T>, Date?) -> Void) {
		guard !items.isEmpty, let record = activeRecord(for: context), !forHosts || record.siteAccessPolicy.mode == .allAllowed else {
			completionHandler([], nil); return
		}
		let (title, body) = ("Allow \"\(context.webExtension.displayName ?? "Extension")\" \(titleSuffix)?", message(items))
		Task { @MainActor [weak self] in
			let allowed = await self?.confirmPermission(title: title, message: body) ?? false
			guard let self, let current = self.activeRecord(for: context), !forHosts || current.siteAccessPolicy.mode == .allAllowed else {
				completionHandler([], nil); return
			}
			if !allowed { onDeny(items) }
			completionHandler(allowed ? items : [], nil)
		}
	}

	private func confirmPermission(title: String, message: String) async -> Bool {
		permissionPromptCount += 1; defer { permissionPromptCount -= 1 }
		if let permissionPromptHandler {
			return await permissionPromptHandler(title, message)
		}
		return await NSAlert.confirm(title: title, message: message, buttons: ["Allow", "Deny"], in: browserHost?.extensionHostWindow())
	}

	func webExtensionController(_: WKWebExtensionController, didUpdate _: WKWebExtension.Action, forExtensionContext context: WKWebExtensionContext) {
		actionRevision &+= 1
		if activeRecord(for: context)?.isPinned == true {
			pinnedActionRevision &+= 1
		}
	}

	func webExtensionController(_: WKWebExtensionController, presentActionPopup action: WKWebExtension.Action, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
		defer { completionHandler(nil) }
		guard let id = activeRecord(for: context)?.id else { return }
		let tab = action.associatedTab as? MosaicExtensionTabAdapter
		let tabWindow = tab?.windowAdapter?.backingWindow
		let origin = runtimes[id]?.active?.popupAnchor
		runtimes[id]?.active?.popupAnchor = nil
		let validOrigin = origin.flatMap { $0.window != nil && (tabWindow == nil || $0.window === tabWindow) ? $0 : nil }
		guard let anchor = validOrigin ?? (tab?.host ?? browserHost)?.extensionPopupAnchor(for: id),
		      let window = anchor.window, let popover = action.popupPopover else { return }

		activePopup?.popover.close()
		popover.behavior = popupBehavior
		popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
		popover.contentViewController?.view.window?.sharingType = window.sharingType
		activePopup = (id, popover)
		action.hasUnreadBadgeText = false
		actionRevision &+= 1
	}

	func webExtensionController(_: WKWebExtensionController, sendMessage message: Any, toApplicationWithIdentifier applicationIdentifier: String?, for extensionContext: WKWebExtensionContext) async throws -> Any? {
		let (extID, chromeID, hostName) = try validateNativeTarget(applicationIdentifier, for: extensionContext)
		return try await nativeMessaging.sendOneShot(jsonObject: message, extensionID: extID, hostName: hostName, chromeID: chromeID)
	}

	func webExtensionController(_: WKWebExtensionController, connectUsing messagePort: WKWebExtension.MessagePort, for extensionContext: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
		if messagePort.applicationIdentifier == ExtensionCompatScript.internalPortID {
			guard let extID = activeRecord(for: extensionContext)?.id else { completionHandler(NativeMessagingError.missingExtensionID); return }
			compatBridge.attach(port: messagePort, extensionID: extID)
			completionHandler(nil); return
		}
		do {
			let (extID, chromeID, hostName) = try validateNativeTarget(messagePort.applicationIdentifier, for: extensionContext)
			nativeMessaging.connect(port: messagePort, extensionID: extID, hostName: hostName, chromeID: chromeID, completionHandler: completionHandler)
		} catch { completionHandler(error) }
	}

	private func validateNativeTarget(_ applicationIdentifier: String?, for context: WKWebExtensionContext) throws -> (UUID, String, String) {
		guard let record = activeRecord(for: context), let chromeID = record.chromeID else { throw NativeMessagingError.missingExtensionID }
		guard let hostName = applicationIdentifier, !hostName.isEmpty else { throw NativeMessagingError.invalidHostName(applicationIdentifier ?? "") }
		guard record.manifestMeta.usesNativeMessaging else { throw NativeMessagingError.permissionDenied(hostName) }
		return (record.id, chromeID, hostName)
	}
}
