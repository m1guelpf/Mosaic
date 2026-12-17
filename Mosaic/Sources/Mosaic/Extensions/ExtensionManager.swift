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
		var iconsBySize: [Int: NSImage] = [:]
	}

	private struct ExtensionRuntime {
		var webExtension: WKWebExtension?
		var context: WKWebExtensionContext?
		var errorObserver: (any NSObjectProtocol)?
		var loggedErrors: Set<String> = []
		var staticMetadata: CachedStaticMetadata?
	}

	private struct ProfileRuntime {
		var controller: WKWebExtensionController?
		var webStoreBridge: ChromeWebStoreBridge?
		var lastCompatCaps: [String: Set<String>] = [:]
		var startTask: Task<Void, Never>?

		var isActive: Bool {
			controller != nil || startTask != nil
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
	@ObservationIgnored private var activePopupPopover: NSPopover?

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
			runtime.startTask?.cancel()
			runtime.controller?.delegate = nil
			windowRegistry.removeProfile(profileID)
		}
		for runtime in runtimes.values {
			if let obs = runtime.errorObserver { NotificationCenter.default.removeObserver(obs) }
		}
		runtimes.removeAll()
		profiles.removeAll()
		profileIDByController.removeAll()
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
		if installed.contains(where: { $0.profileID == profileID && $0.isEnabled && $0.isPinned }) {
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
		let webConfig = WKWebViewConfiguration()
		webConfig.writingToolsBehavior = .none
		webConfig.websiteDataStore = dataStore
		webConfig.userContentController = WKUserContentController()
		config.webViewConfiguration = webConfig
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
			total + ((entry["css"] as? [Any])?.count ?? 0) + ((entry["js"] as? [Any])?.count ?? 0)
		}
	}

	func start(profileID: UUID) {
		guard profiles[profileID]?.startTask == nil else { return }
		let enabled = installed.filter { $0.profileID == profileID && $0.isEnabled }
		guard !enabled.isEmpty else {
			profiles[profileID, default: ProfileRuntime()].startTask = Task {}
			return
		}
		profiles[profileID, default: ProfileRuntime()].startTask = Task { @MainActor [weak self] in
			guard let self else { return }
			let prefetched: [(InstalledExtension, Task<WKWebExtension, any Error>)] = enabled.compactMap { record in
				guard runtimes[record.id]?.context == nil, let dirURL = extensionDirectory(for: record.folderName) else { return nil }
				return (record, Task { @MainActor in try await Self.loadExtensionBundle(for: record, at: dirURL) })
			}
			defer { prefetched.forEach { $0.1.cancel() } }
			var loaded: [(InstalledExtension, Result<WKWebExtension, any Error>, Int)] = []
			for (record, task) in prefetched {
				guard !Task.isCancelled else { return }
				let result = await task.result
				let weight = (try? result.get()).map { Self.injectedContentCount(in: $0.manifest) } ?? -1
				loaded.append((record, result, weight))
			}
			guard !Task.isCancelled else { return }
			// Load content-script-heavy extensions first so later-spawning background processes
			// receive prior scripts/styles in one WebPageCreationParameters IPC instead of individual updates.
			var needsCompatSync = false
			for (record, bundle, _) in loaded.sorted(by: { $0.2 > $1.2 }) where !Task.isCancelled {
				if attachLoaded(bundle, for: record, syncCompat: false), record.manifestMeta.needsCompatBridge {
					needsCompatSync = true
				}
			}
			guard !Task.isCancelled else { return }
			if needsCompatSync { syncCompatUserScripts(for: profileID) }
			bumpAllRevisions()
		}
	}

	func ensureStarted(profileID: UUID) async {
		start(profileID: profileID)
		await profiles[profileID]?.startTask?.value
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
			let chromeID = try await prepare(destURL)
			let normalized = try await Task.detached(priority: .utility) { try ManifestNormalizer.normalizeDirectory(at: destURL) }.value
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
			try attachWebExtension(webExtension, for: record)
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
			if let task = profiles[record.profileID]?.startTask {
				await task.value
			}
			if profiles[record.profileID]?.isActive == true,
			   let current = installed[id: extensionID], current.isEnabled
			{
				await loadIntoController(current)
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
		runtimes[extensionID]?.context?.hasAccessToPrivateData = allow
	}

	@discardableResult
	func updateSiteAccess<R>(for extensionID: UUID, _ mutate: (inout ExtensionSiteAccessPolicy) -> R) -> R {
		var policy = siteAccessPolicy(for: extensionID)
		let result = mutate(&policy)
		updateRecord(extensionID, bumpAction: false) { $0.siteAccessPolicy = policy }
		if let context = runtimes[extensionID]?.context {
			applySiteAccessPolicy(policy, to: context)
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
		purgeExtension(id: extensionID, folderName: installed[id: extensionID]?.folderName)
		installed.remove(id: extensionID)
		withErrorReporting { try database.write { try InstalledExtension.find(extensionID).delete().execute($0) } }
		bumpAllRevisions()
	}

	func removeProfile(_ profileID: UUID) {
		profiles[profileID]?.startTask?.cancel()
		for record in installed where record.profileID == profileID {
			purgeExtension(id: record.id, folderName: record.folderName, syncCompat: false)
		}
		installed.removeAll { $0.profileID == profileID }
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
			guard let ctx = runtimes[record.id]?.context, let action = ctx.action(for: tab) else { return nil }
			return ExtensionToolbarItem(
				id: record.id, label: action.label.isEmpty ? record.name : action.label, badgeText: action.badgeText,
				icon: action.icon(for: CGSize(width: 20, height: 20)) ?? ctx.webExtension.icon(for: CGSize(width: 20, height: 20)),
				presentsPopup: action.presentsPopup, hasSidebar: ctx.sidebar(for: tab) != nil,
				hasOptionsPage: ctx.optionsPageURL != nil, isPinned: record.isPinned
			)
		}
	}

	func triggerAction(for extensionID: UUID, profileID: UUID, activeTabID: UUID?, relativeTo anchor: NSView) {
		guard let ctx = activeContext(for: extensionID, profileID: profileID) else { return }
		let tab = activeTabID.map { windowRegistry.tabAdapter(for: $0, profileID: profileID) }
		if let action = ctx.action(for: tab), action.presentsPopup, let popover = action.popupPopover {
			showPopup(popover, action: action, relativeTo: anchor)
		} else {
			ctx.performAction(for: tab)
		}
	}

	private func showPopup(_ popover: NSPopover, action: WKWebExtension.Action, relativeTo anchor: NSView) {
		activePopupPopover?.close()
		popover.behavior = .transient
		popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
		if let sharingType = anchor.window?.sharingType {
			popover.contentViewController?.view.window?.sharingType = sharingType
		}
		activePopupPopover = popover
		action.hasUnreadBadgeText = false
		actionRevision &+= 1
	}

	func preloadMetadata(for profileID: UUID) async {
		let pending = installed.filter { $0.profileID == profileID && webExtension(for: $0.id) == nil }
		guard !pending.isEmpty else { return }
		let tasks = pending.compactMap { record -> Task<Bool, Never>? in
			guard let dirURL = extensionDirectory(for: record.folderName) else { return nil }
			let id = record.id
			return Task { @MainActor [weak self] in
				guard let ext = try? await WKWebExtension(resourceBaseURL: dirURL),
				      let self, self.installed[id: id] != nil, self.runtimes[id]?.context == nil else { return false }
				self.runtimes[id, default: ExtensionRuntime()].webExtension = ext
				return true
			}
		}
		var loadedAny = false
		for task in tasks where await task.value {
			loadedAny = true
		}
		if loadedAny {
			metadataRevision &+= 1
		}
	}

	private func cachedStaticMetadata(for extensionID: UUID) -> CachedStaticMetadata? {
		if let cached = runtimes[extensionID]?.staticMetadata {
			return cached
		}
		guard let ext = webExtension(for: extensionID) else { return nil }
		let (patterns, allSites) = ExtensionInstaller.requestedSitePatterns(for: ext)
		let meta = CachedStaticMetadata(
			description: ext.displayDescription?.nonEmptyTrimmed,
			requestedPatterns: allSites ? [] : patterns.map(\.string).sorted(),
			accessesAllSites: allSites,
			hasActiveTabOnly: patterns.isEmpty && ext.requestedPermissions.contains(.activeTab),
			hasManifestOptionsPage: ext.hasOptionsPage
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

	private func applySiteAccessPolicy(_ policy: ExtensionSiteAccessPolicy, to context: WKWebExtensionContext) {
		let (requested, allSites) = ExtensionInstaller.requestedSitePatterns(for: context.webExtension)
		let map: ([WKWebExtension.MatchPattern]) -> [WKWebExtension.MatchPattern: Date] = { Dictionary(uniqueKeysWithValues: $0.map { ($0, .distantFuture) }) }
		switch policy.mode {
			case .allAllowed:
				context.deniedPermissionMatchPatterns = [:]; context.grantedPermissionMatchPatterns = map(requested)
			case .onClick:
				context.grantedPermissionMatchPatterns = [:]; context.deniedPermissionMatchPatterns = map(requested)
			case .specificSites:
				if allSites {
					context.deniedPermissionMatchPatterns = [:]
					context.grantedPermissionMatchPatterns = map(policy.allowedPatterns.compactMap { try? WKWebExtension.MatchPattern(string: $0) })
				} else {
					let allowed = Set(policy.allowedPatterns)
					context.grantedPermissionMatchPatterns = map(requested.filter { allowed.contains($0.string) })
					context.deniedPermissionMatchPatterns = map(requested.filter { !allowed.contains($0.string) })
				}
		}
	}

	func webViewConfiguration(for url: URL, profileID: UUID) -> WKWebViewConfiguration? {
		let (controllerPID, privWin) = windowRegistry.resolveProfile(profileID)
		guard url.isWebExtension, let controller = profiles[controllerPID]?.controller else { return nil }
		return runtimes.values.compactMap(\.context).first {
			$0.webExtensionController === controller
				&& $0.baseURL.isSameWebExtensionOrigin(as: url)
				&& (privWin == nil || $0.hasAccessToPrivateData)
		}?.webViewConfiguration
	}

	func resolveExtensionNavigationURL(_ url: URL, profileID: UUID) -> URL? {
		guard url.isWebExtension, let host = url.normalizedHost,
		      let record = activeExtensions(for: profileID, matching: { $0.chromeID?.lowercased() == host || $0.id.uuidString.lowercased() == host }).first,
		      let ctx = runtimes[record.id]?.context else { return nil }
		let rawPath = url.path(percentEncoded: false)
		let resourcePath = rawPath.hasPrefix("/") ? String(rawPath.dropFirst()) : rawPath
		guard !resourcePath.isEmpty, !resourcePath.split(separator: "/").contains(".."),
		      ExtensionInstaller.isNavigableExtensionResource(resourcePath, manifest: ctx.webExtension.manifest),
		      var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
		      let targetScheme = ctx.baseURL.scheme, let targetHost = ctx.baseURL.host(percentEncoded: false) else { return nil }
		components.scheme = targetScheme; components.host = targetHost
		return components.url
	}

	@discardableResult
	func openOptionsPage(for extensionID: UUID) async -> Bool {
		guard let record = installed[id: extensionID], record.isEnabled else { return false }
		if runtimes[extensionID]?.context == nil {
			await ensureStarted(profileID: record.profileID)
			if runtimes[extensionID]?.context == nil {
				await loadIntoController(record)
			}
		}
		guard let ctx = runtimes[extensionID]?.context else { return false }
		return openOptionsPage(for: ctx, profileID: record.profileID)
	}

	@discardableResult
	private func openOptionsPage(for context: WKWebExtensionContext, profileID: UUID) -> Bool {
		guard let url = context.optionsPageURL, browserHost?.extensionOpenTab(url: url, profileID: profileID, activate: true, pinned: false) != nil else { return false }
		browserHost?.extensionHostWindow()?.makeKeyAndOrderFront(nil)
		return true
	}

	func sidebarHandle(for extensionID: UUID, profileID: UUID, activeTabID: UUID?) -> _WKWebExtensionSidebar? {
		activeContext(for: extensionID, profileID: profileID)?.sidebar(for: activeTabID.map { windowRegistry.tabAdapter(for: $0, profileID: profileID) })
	}

	// MARK: - Loading & Unloading

	private static func loadExtensionBundle(for record: InstalledExtension, at dirURL: URL) async throws -> WKWebExtension {
		if record.manifestMeta.needsCompatBridge {
			let perms = Set(record.manifestMeta.compatPermissions)
			await Task.detached(priority: .utility) { try? ExtensionCompatScript.writeCompatScript(in: dirURL, permissions: perms) }.value
		}
		return try await WKWebExtension(resourceBaseURL: dirURL)
	}

	@discardableResult
	private func loadIntoController(_ record: InstalledExtension, syncCompat: Bool = true) async -> Bool {
		guard runtimes[record.id]?.context == nil, let dirURL = extensionDirectory(for: record.folderName) else { return false }
		let result: Result<WKWebExtension, any Error>
		do { result = .success(try await Self.loadExtensionBundle(for: record, at: dirURL)) }
		catch { result = .failure(error) }
		return attachLoaded(result, for: record, syncCompat: syncCompat)
	}

	@discardableResult
	private func attachLoaded(_ bundle: Result<WKWebExtension, any Error>, for record: InstalledExtension, syncCompat: Bool) -> Bool {
		guard !Task.isCancelled, runtimes[record.id]?.context == nil, installed[id: record.id]?.isEnabled == true else { return false }
		do {
			let ext = try bundle.get()
			runtimeErrors.removeValue(forKey: record.id)
			try attachWebExtension(ext, for: record, syncCompat: syncCompat)
			return true
		} catch {
			runtimeErrors[record.id] = error.localizedDescription
			logger.error("Failed to load extension \(record.name): \(error.localizedDescription)")
			return false
		}
	}

	private static let registerExtensionScheme: Void = { WKWebExtension.MatchPattern.registerCustomURLScheme(URL.webExtensionScheme) }()

	private static func preferredBaseURL(for record: InstalledExtension, in controller: WKWebExtensionController) -> URL? {
		if let rawID = record.chromeID?.lowercased(), ChromeWebStore.isValidExtensionID(rawID),
		   let chromeURL = URL(string: "\(URL.webExtensionScheme)://\(rawID)/"),
		   !controller.extensionContexts.contains(where: { $0.baseURL == chromeURL })
		{
			return chromeURL
		}
		return URL(string: "\(URL.webExtensionScheme)://\(record.id.uuidString.lowercased())/")
	}

	private func attachWebExtension(_ ext: WKWebExtension, for record: InstalledExtension, syncCompat: Bool = true) throws {
		let ctrl = controller(for: record.profileID)
		let ctx = WKWebExtensionContext(for: ext)
		ctx.uniqueIdentifier = record.id.uuidString
		if let baseURL = Self.preferredBaseURL(for: record, in: ctrl) {
			ctx.baseURL = baseURL
		}
		ctx.isInspectable = true
		ctx.hasAccessToPrivateData = record.allowInPrivate
		ext.requestedPermissions.forEach { ctx.setPermissionStatus(.grantedExplicitly, for: $0) }
		applySiteAccessPolicy(siteAccessPolicy(for: record.id), to: ctx)
		let compatSet = Set(record.manifestMeta.compatPermissions)
		if record.manifestMeta.needsCompatBridge, let dirURL = extensionDirectory(for: record.folderName) {
			compatBridge.register(extensionID: record.id, permissions: compatSet, bundleDirectory: dirURL, baseURL: ctx.baseURL, context: ctx)
			if syncCompat, let host = ctx.baseURL.host(percentEncoded: false) {
				syncCompatUserScripts(for: record.profileID, extra: (host, compatSet))
			}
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
		runtime.context = ctx
		runtime.loggedErrors.removeAll()
		runtimes[record.id] = runtime
		windowRegistry.markTabsOpened(browserHost?.extensionTabIDs(for: record.profileID) ?? [])
		if let store = ctx.webViewConfiguration?.websiteDataStore, store.isPersistent {
			store.logUserInteraction(for: ctx.baseURL) {}
		}
		syncContextErrors(ctx, extensionID: record.id)
		runtimes[record.id]?.errorObserver = NotificationCenter.default.addObserver(forName: WKWebExtensionContext.errorsDidUpdateNotification, object: ctx, queue: .main) { [weak self, weak ctx] _ in
			MainActor.assumeIsolated {
				if let self, let ctx {
					self.syncContextErrors(ctx, extensionID: record.id)
				}
			}
		}
	}

	private func syncCompatUserScripts(for profileID: UUID, extra: (host: String, permissions: Set<String>)? = nil) {
		guard let ucc = profiles[profileID]?.controller?.configuration.webViewConfiguration?.userContentController else { return }
		var capsByHost: [String: Set<String>] = [:]
		for record in installed where record.profileID == profileID && record.isEnabled && record.manifestMeta.needsCompatBridge {
			if let host = runtimes[record.id]?.context?.baseURL.host(percentEncoded: false) {
				capsByHost[host.lowercased()] = Set(record.manifestMeta.compatPermissions)
			}
		}
		if let extra {
			capsByHost[extra.host.lowercased()] = extra.permissions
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
		var seen = runtimes[extensionID]?.loggedErrors ?? []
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
		runtimes[extensionID]?.loggedErrors = seen
	}

	private func unloadFromController(_ extensionID: UUID, keepMetadata: Bool = true, syncCompat: Bool = true) {
		compatBridge.unregister(extensionID: extensionID)
		nativeMessaging.disconnectAll(for: extensionID)
		guard var runtime = runtimes[extensionID], let ctx = runtime.context else { return }
		if let observer = runtime.errorObserver {
			NotificationCenter.default.removeObserver(observer)
		}
		runtime.context = nil
		runtime.errorObserver = nil
		runtime.loggedErrors.removeAll()
		if keepMetadata {
			runtime.webExtension = ctx.webExtension
			runtimes[extensionID] = runtime
		} else {
			runtimes.removeValue(forKey: extensionID)
		}
		if let ctrl = ctx.webExtensionController {
			let pid = profileID(for: ctrl)
			try? ctrl.unload(ctx)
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
		promptAndGrant(permissions.filter { context.permissionStatus(for: $0) != .deniedExplicitly }, for: context, titleSuffix: "permissions", message: { items in
			let note = items.contains(.nativeMessaging) ? "\n\nNative messaging lets this extension communicate with cooperating native applications on your Mac." : ""
			return "Requested: \(items.map(\.rawValue).sorted().joined(separator: ", "))\(note)"
		}, onDeny: { $0.forEach { context.setPermissionStatus(.deniedExplicitly, for: $0) } }, completionHandler: completionHandler)
	}

	func webExtensionController(_: WKWebExtensionController, promptForPermissionToAccess urls: Set<URL>, in _: (any WKWebExtensionTab)?, for context: WKWebExtensionContext, completionHandler: @escaping (Set<URL>, Date?) -> Void) {
		if let extID = UUID(uuidString: context.uniqueIdentifier), siteAccessPolicy(for: extID).mode != .allAllowed {
			completionHandler([], nil); return
		}
		let ext = context.webExtension
		let hasActiveTab = ext.requestedPermissions.contains(.activeTab) || ext.optionalPermissions.contains(.activeTab)
		let eligible = urls.filter { url in
			context.permissionStatus(for: url) != .deniedExplicitly
				&& (hasActiveTab || ext.allRequestedMatchPatterns.contains { $0.matches(url) } || ext.optionalPermissionMatchPatterns.contains { $0.matches(url) })
		}
		promptAndGrant(eligible, for: context, titleSuffix: "website access", message: { items in
			let hosts = Set(items.compactMap { $0.host(percentEncoded: false) }).sorted().prefix(5).joined(separator: ", ")
			return hosts.isEmpty ? "\(items.count) URL(s)" : hosts
		}, onDeny: { denied in
			for url in denied {
				context.setPermissionStatus(.deniedExplicitly, for: url)
				if let scheme = url.scheme, let host = url.host(percentEncoded: false), !host.isEmpty,
				   let pattern = try? WKWebExtension.MatchPattern(scheme: scheme, host: host, path: "/*")
				{
					context.setPermissionStatus(.deniedExplicitly, for: pattern)
				}
			}
		}, completionHandler: completionHandler)
	}

	func webExtensionController(_: WKWebExtensionController, promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>, in _: (any WKWebExtensionTab)?, for context: WKWebExtensionContext, completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void) {
		promptAndGrant(
			matchPatterns.filter { context.permissionStatus(for: $0) != .deniedExplicitly }, for: context, titleSuffix: "host access",
			message: { $0.map(\.string).sorted().prefix(5).joined(separator: ", ") },
			onDeny: { $0.forEach { context.setPermissionStatus(.deniedExplicitly, for: $0) } }, completionHandler: completionHandler
		)
	}

	private func promptAndGrant<T: Hashable>(_ items: Set<T>, for context: WKWebExtensionContext, titleSuffix: String, message: (Set<T>) -> String, onDeny: @escaping @MainActor (Set<T>) -> Void, completionHandler: @escaping (Set<T>, Date?) -> Void) {
		guard !items.isEmpty else { completionHandler([], nil); return }
		let (title, body) = ("Allow \"\(context.webExtension.displayName ?? "Extension")\" \(titleSuffix)?", message(items))
		Task { @MainActor [weak self] in
			let allowed = await self?.confirmPermission(title: title, message: body) ?? false
			if !allowed {
				onDeny(items)
			}
			completionHandler(allowed ? items : [], nil)
		}
	}

	private func confirmPermission(title: String, message: String) async -> Bool {
		if let permissionPromptHandler {
			return await permissionPromptHandler(title, message)
		}
		return await NSAlert.confirm(title: title, message: message, buttons: ["Allow", "Deny"], in: browserHost?.extensionHostWindow())
	}

	func webExtensionController(_: WKWebExtensionController, didUpdate _: WKWebExtension.Action, forExtensionContext context: WKWebExtensionContext) {
		actionRevision &+= 1
		if let extID = UUID(uuidString: context.uniqueIdentifier), installed[id: extID]?.isPinned == true {
			pinnedActionRevision &+= 1
		}
	}

	func webExtensionController(_: WKWebExtensionController, presentActionPopup action: WKWebExtension.Action, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
		if let extID = UUID(uuidString: context.uniqueIdentifier), let anchor = browserHost?.extensionPopupAnchor(for: extID), let popover = action.popupPopover {
			showPopup(popover, action: action, relativeTo: anchor)
		}
		completionHandler(nil)
	}

	func webExtensionController(_: WKWebExtensionController, sendMessage message: Any, toApplicationWithIdentifier applicationIdentifier: String?, for extensionContext: WKWebExtensionContext) async throws -> Any? {
		let (extID, chromeID, hostName) = try validateNativeTarget(applicationIdentifier, for: extensionContext)
		return try await nativeMessaging.sendOneShot(jsonObject: message, extensionID: extID, hostName: hostName, chromeID: chromeID)
	}

	func webExtensionController(_: WKWebExtensionController, connectUsing messagePort: WKWebExtension.MessagePort, for extensionContext: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
		if messagePort.applicationIdentifier == ExtensionCompatScript.internalPortID {
			guard let extID = UUID(uuidString: extensionContext.uniqueIdentifier) else { completionHandler(NativeMessagingError.missingExtensionID); return }
			compatBridge.attach(port: messagePort, extensionID: extID)
			completionHandler(nil); return
		}
		do {
			let (extID, chromeID, hostName) = try validateNativeTarget(messagePort.applicationIdentifier, for: extensionContext)
			nativeMessaging.connect(port: messagePort, extensionID: extID, hostName: hostName, chromeID: chromeID, completionHandler: completionHandler)
		} catch { completionHandler(error) }
	}

	private func validateNativeTarget(_ applicationIdentifier: String?, for context: WKWebExtensionContext) throws -> (UUID, String, String) {
		guard let extID = UUID(uuidString: context.uniqueIdentifier), let record = installed[id: extID], let chromeID = record.chromeID else { throw NativeMessagingError.missingExtensionID }
		guard let hostName = applicationIdentifier, !hostName.isEmpty else { throw NativeMessagingError.invalidHostName(applicationIdentifier ?? "") }
		guard record.manifestMeta.usesNativeMessaging else { throw NativeMessagingError.permissionDenied(hostName) }
		return (extID, chromeID, hostName)
	}
}
