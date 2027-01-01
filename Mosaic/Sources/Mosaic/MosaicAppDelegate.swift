import AppKit
import WebKit
import Sharing
import Dependencies
import SwiftNavigation
import Carbon.HIToolbox

@MainActor
final class AppSession {
	let runtime: MosaicEngineRuntime
	let store: BrowserStore
	let pool: WebTabPool
	let adblockManager: AdblockManager
	let extensionManager: ExtensionManager
	let webNotificationManager: WebNotificationManager
	let mcpController: MCPBridgeController
	let updater: AppUpdater
	let downloadManager: DownloadManager
	let mainWindowController: MainWindowController
	var privateWindows: [MainWindowController] = []

	private var settingsWindowController: MosaicSettingsWindowController?
	private var importWindowController: BrowserImportWindowController?
	private var importTask: Task<Void, Never>?
	private var updateCheckTask: Task<Void, Never>?
	private var isStarted = false
	@SharedReader(.mcpEnabled) private var mcpEnabled

	var allMainWindows: [MainWindowController] {
		[mainWindowController] + privateWindows
	}

	var isImporting: Bool {
		importTask != nil
	}

	var isCheckingForUpdates: Bool {
		updateCheckTask != nil
	}

	init(downloadManager: DownloadManager = .shared) {
		let runtime = MosaicEngineRuntime(downloadManager: downloadManager)
		let store = BrowserStore()
		let pool = WebTabPool(store: store, runtime: runtime)
		let adblockManager = AdblockManager()
		let extensionManager = ExtensionManager(
			dataStoreProvider: { [runtime] in runtime.dataStore(for: $0, isPrivate: false) },
			downloadManager: downloadManager
		)
		let webNotificationManager = WebNotificationManager(store: store)
		let mcpController = MCPBridgeController(store: store, downloadManager: downloadManager)
		let updater = AppUpdater()

		runtime.extensionManager = extensionManager
		runtime.notificationManager = webNotificationManager

		let mainWindowController = MainWindowController(
			store: store, pool: pool, adblockManager: adblockManager,
			mcpController: mcpController, updater: updater
		)

		self.runtime = runtime
		self.store = store
		self.pool = pool
		self.adblockManager = adblockManager
		self.extensionManager = extensionManager
		self.webNotificationManager = webNotificationManager
		self.mcpController = mcpController
		self.updater = updater
		self.downloadManager = downloadManager
		self.mainWindowController = mainWindowController

		store.onProfileDeleted = { [weak extensionManager, runtime] profileID in
			extensionManager?.removeProfile(profileID)
			runtime.releasePersistentDataStore(for: profileID)
		}
		adblockManager.onRuleListsChanged = { [weak self] lists, generation in
			guard let self else { return }
			self.runtime.updateContentRuleLists(lists, generation: generation)
			self.allMainWindows.forEach { $0.syncContentRuleListsForAllWebViews() }
		}
		runtime.onOpenInMosaicLite = { [weak mainWindowController] url in
			mainWindowController?.openMosaicLite(url: url)
		}
		runtime.onOpenInIncognitoWindow = { [weak self] url in
			let refFrame = (BrowserWindowController.currentKey as? MainWindowController)?.window?.frame
			self?.openPrivateWindow(url: url, referenceFrame: refFrame)
		}
		webNotificationManager.hostWindowProvider = { [weak mainWindowController] in
			BrowserWindowController.currentKey?.window ?? mainWindowController?.window
		}
		webNotificationManager.onFocusWebView = { [weak mainWindowController] target in
			if mainWindowController?.focusWebView(target) == true {
				NSApp.activateSuppressingFullscreenRestore()
			}
		}
		webNotificationManager.onPermissionChanged = { [weak mainWindowController] permission, host, profileID in
			mainWindowController?.syncNotificationPermission(permission, for: host, profileID: profileID)
		}
	}

	func start() {
		guard !isStarted else { return }
		isStarted = true
		runtime.warmInitialProcess()
		adblockManager.start()
		if mcpEnabled {
			mcpController.start()
		}
		updater.start()
		mainWindowController.start()
	}

	func ensureSettingsWindowController() -> MosaicSettingsWindowController {
		if let existing = settingsWindowController {
			return existing
		}
		let controller = MosaicSettingsWindowController(
			store: store, adblockManager: adblockManager, extensionManager: extensionManager, mcpController: mcpController
		)
		settingsWindowController = controller
		return controller
	}

	func showImportWindow() {
		if let existing = importWindowController, existing.window?.isVisible == true {
			existing.present()
			return
		}
		let controller = BrowserImportWindowController(
			onClose: { [weak self] in self?.importWindowController = nil },
			onImport: { [weak self] browser in self?.startImport(from: browser) }
		)
		importWindowController = controller
		controller.present()
	}

	func startImport(from browser: ImportableBrowser) {
		guard browser == .arc, importTask == nil else { return }
		mainWindowController.present()
		mainWindowController.showToast("Now importing... Sit tight!", dwell: nil)

		importTask = Task { @MainActor [weak self] in
			guard let self else { return }
			defer { self.importTask = nil }
			do {
				let outcome = try await ArcImporter.importAll(into: self.store) { [runtime = self.runtime] profileID, cookies in
					await runtime.dataStore(for: profileID, isPrivate: false).httpCookieStore.setCookies(cookies)
				}
				guard !Task.isCancelled else {
					self.mainWindowController.dismissToast()
					return
				}
				switch outcome {
					case .noData:
						self.mainWindowController.showToast("No Arc data found to import.")
					case .imported(cookiesSkipped: true):
						self.mainWindowController.showToast("Couldn't import your cookies, but everything else made it in!")
					case .imported(cookiesSkipped: false):
						self.mainWindowController.showToast("Success! We imported all your stuff")
				}
			} catch is CancellationError {
				self.mainWindowController.dismissToast()
			} catch {
				guard !Task.isCancelled else { return }
				self.mainWindowController.showToast("Couldn't import from Arc.")
			}
		}
	}

	func openPrivateWindow(url: URL? = nil, referenceFrame: NSRect? = nil) {
		let privateStore = BrowserStore.makePrivate(searchEngine: store.searchEngine)
		let controller = MainWindowController(
			store: privateStore, pool: WebTabPool(store: privateStore, runtime: runtime), adblockManager: adblockManager,
			extensionProfileID: store.activeProfile?.id,
			initialFrame: referenceFrame ?? mainWindowController.window?.frame,
			cascadeOffset: CGFloat((privateWindows.count + 1) % 6) * 24
		)
		controller.onClosed = { [weak self] closed in
			guard let self else { return }
			self.privateWindows.removeAll { $0 === closed }
			if self.privateWindows.isEmpty {
				self.downloadManager.clearPrivateDownloads()
			}
		}
		privateWindows.append(controller)
		if let url {
			_ = privateStore.openTab(url: url, kind: .today, select: true)
			controller.present()
		} else {
			controller.present()
			controller.presentCommandPalette(mode: .newTab)
		}
	}

	func checkForUpdatesManually() {
		guard updateCheckTask == nil else { return }
		updateCheckTask = Task { @MainActor [weak self] in
			guard let self else { return }
			defer { self.updateCheckTask = nil }
			let result = await self.updater.checkForUpdates()
			guard !Task.isCancelled else { return }
			switch result {
				case .updateAvailable:
					self.mainWindowController.present()
					if self.mainWindowController.sidebarLayout.isSidebarCollapsed {
						self.mainWindowController.handleMainAction(.toggleSidebar)
					}
				case .upToDate:
					NSAlert.make(
						title: "Your browser is up to date",
						message: "Mosaic \(self.updater.currentVersionString) is the latest version."
					).runModal()
				case .failed:
					NSAlert.make(
						title: "Couldn't check for updates",
						message: "Check your internet connection and try again."
					).runModal()
			}
		}
	}

	func makePerformanceAppSnapshot(dnsProvider: String) -> PerformanceAppSnapshot {
		let focusWin = BrowserWindowController.currentKey ?? mainWindowController
		let windows = allMainWindows
		let sessions = windows.flatMap(\.pool.liveSessions)
		return PerformanceAppSnapshot(
			activeHost: Perf.host(focusWin.activePageURL, private: focusWin.isPrivate),
			totalTabs: windows.reduce(0) { $0 + $1.store.tabs.count },
			activeTabs: sessions.count { $0.runtimeState.sleepState == .active },
			warmTabs: sessions.count { $0.runtimeState.sleepState == .warm },
			suspendedTabs: sessions.count { $0.runtimeState.sleepState == .suspended },
			peekCount: windows.reduce(0) { $0 + $1.openPeekCount },
			auxWindowCount: windows.reduce(0) { $0 + $1.auxiliaryWindows.count },
			privateWindowCount: privateWindows.count,
			dnsProvider: dnsProvider
		)
	}

	func stop() {
		isStarted = false
		importTask?.cancel()
		importTask = nil
		updateCheckTask?.cancel()
		updateCheckTask = nil
		updater.stop()
		mcpController.stop()
		adblockManager.stop()
		extensionManager.stop()
		downloadManager.cancelActive()
		allMainWindows.forEach { $0.stop() }
		privateWindows.removeAll()
		downloadManager.clearPrivateDownloads()
	}
}

@MainActor
public final class MosaicAppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
	private static var launchStart: SuspendingClock.Instant = .now
	private static var dbBootstrapMs = 0.0

	public static func main() {
		launchStart = .now
		prepareDependencies { try! $0.bootstrapDatabase() }
		dbBootstrapMs = PerformanceMonitor.ms(since: launchStart)
		let app = NSApplication.shared
		let delegate = MosaicAppDelegate()
		app.delegate = delegate
		app.setActivationPolicy(.regular)
		withExtendedLifetime(delegate) { app.run() }
	}

	private var session: AppSession?
	private var menuController: MainMenuController?
	private var pendingExternalURLs: [URL] = []
	private var isConfirmingTermination = false
	private var mosaicLiteHotKey: GlobalMosaicLiteHotKey?
	private var hotKeyObservation: ObserveToken?
	private weak var fullscreenWindowOnDeactivate: NSWindow?

	func suppressFullscreenRestore() {
		fullscreenWindowOnDeactivate = nil
	}

	@SharedReader(.mosaicLiteGlobalShortcut) private var mosaicLiteGlobalShortcut
	@SharedReader(.mosaicLiteExternalLinks) private var mosaicLiteExternalLinks
	@Shared(.warnBeforeQuitting) private var warnBeforeQuitting
	@SharedReader(.encryptedDNSProvider) private var encryptedDNSProvider
	@SharedReader(.customDoHURL) private var customDoHURL

	private var keyMainWindowController: MainWindowController? {
		BrowserWindowController.currentKey as? MainWindowController
	}

	private var activePersistentProfileID: UUID? {
		BrowserWindowController.currentKey?.persistentProfileID ?? session?.store.activeProfile?.id ?? session?.store.profiles.first?.id
	}

	public func applicationDidFinishLaunching(_: Notification) {
		PrivacyNetwork.configureDefaultEncryptedDNS(provider: encryptedDNSProvider, customURLString: customDoHURL)

		let session = AppSession()
		self.session = session

		PerformanceMonitor.shared.start { [weak self, weak session] in
			session?.makePerformanceAppSnapshot(dnsProvider: self?.encryptedDNSProvider.rawValue ?? "system") ?? PerformanceAppSnapshot()
		}

		session.start()

		let menuController = MainMenuController { [weak self] in self?.makeMenuContext(for: $0) ?? MainMenuContext() }
		self.menuController = menuController
		menuController.install()

		let ceremony = session.updater.evaluateLaunchCeremony()
		session.mainWindowController.present(launchCeremony: ceremony)
		installGlobalHotKey(for: session.mainWindowController)

		PerformanceMonitor.shared.log("launch.ready", ms: PerformanceMonitor.ms(since: Self.launchStart)) { [
			"db_bootstrap_ms": Self.dbBootstrapMs,
			"profiles": session.store.profiles.count,
			"spaces": session.store.spaces.count,
			"folders": session.store.folders.count,
			"tabs": session.store.tabs.count,
			"extensions": session.extensionManager.installed.count,
		] }

		pendingExternalURLs.forEach(openExternalURL)
		pendingExternalURLs.removeAll()
	}

	private func installGlobalHotKey(for mainWindow: MainWindowController) {
		let hotKey = GlobalMosaicLiteHotKey { [weak mainWindow] in mainWindow?.openMosaicLite(url: nil) }
		mosaicLiteHotKey = hotKey
		hotKeyObservation = observe { [weak self, weak hotKey] in
			guard let self, let hotKey else { return }
			hotKey.setEnabled(self.mosaicLiteGlobalShortcut)
		}
	}

	private func stopSession(_ session: AppSession) {
		fullscreenWindowOnDeactivate = nil
		hotKeyObservation?.cancel()
		hotKeyObservation = nil
		mosaicLiteHotKey?.unregister()
		mosaicLiteHotKey = nil
		session.stop()
	}

	public func applicationWillResignActive(_: Notification) {
		fullscreenWindowOnDeactivate = Self.activeFullscreenWindow(from: NSApp.keyWindow)
	}

	public func applicationDidBecomeActive(_: Notification) {
		guard let target = fullscreenWindowOnDeactivate else { return }
		fullscreenWindowOnDeactivate = nil
		let hasPendingMouseDown = NSApp.nextEvent(
			matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown],
			until: .distantPast, inMode: .default, dequeue: false
		) != nil
		guard Self.isActiveFullscreenWindow(target),
		      target !== NSApp.keyWindow || !target.isOnActiveSpace,
		      Self.isAppSwitchActivation(
		      	event: NSApp.currentEvent,
		      	pressedMouseButtons: NSEvent.pressedMouseButtons,
		      	hasPendingMouseDown: hasPendingMouseDown,
		      	hasModalWindow: NSApp.modalWindow != nil
		      ) else { return }
		target.makeKeyAndOrderFront(nil)
	}

	static func activeFullscreenWindow(from window: NSWindow?) -> NSWindow? {
		[window, window?.parent].compactMap(\.self).first(where: isActiveFullscreenWindow)
	}

	static func isActiveFullscreenWindow(_ window: NSWindow) -> Bool {
		guard window.isVisible, window.canBecomeKey, window.styleMask.contains(.fullScreen) else { return false }
		// WebKit's WebCoreFullScreenWindow stays visible while animating out; skip if already exiting.
		if !(window is MosaicWindow), let webView = firstWebView(in: window.contentView) {
			return webView.fullscreenState == .inFullscreen || webView.fullscreenState == .enteringFullscreen
		}
		return true
	}

	static func isAppSwitchActivation(
		event: NSEvent?,
		pressedMouseButtons: Int = NSEvent.pressedMouseButtons,
		hasPendingMouseDown: Bool = false,
		hasModalWindow: Bool = false
	) -> Bool {
		guard !hasModalWindow, pressedMouseButtons == 0, !hasPendingMouseDown,
		      let event, event.type == .appKitDefined, event.subtype == .applicationActivated else { return false }
		// windowNumber != 0 means the user clicked a specific window. data2 bits 0x400 (AppleEvent pending:
		// external URL / Dock reopen) and 0x800 (AppKit suppress-recent-window) stay on the desktop Space.
		return event.windowNumber == 0 && (event.data2 & 0xC00) == 0
	}

	private static func firstWebView(in view: NSView?) -> WKWebView? {
		guard let view else { return nil }
		return (view as? WKWebView) ?? view.subviews.lazy.compactMap(firstWebView(in:)).first
	}

	public func application(_: NSApplication, open urls: [URL]) {
		let webURLs = urls.filter { $0.isHTTPOrHTTPS || $0.isFileURL }
		guard session != nil else { pendingExternalURLs.append(contentsOf: webURLs); return }
		webURLs.forEach(openExternalURL)
	}

	private func openExternalURL(_ url: URL) {
		guard let session else { return }
		if mosaicLiteExternalLinks {
			session.mainWindowController.openMosaicLite(url: url)
		} else {
			_ = session.store.openTab(url: url, kind: .today, select: true)
			session.mainWindowController.present()
		}
	}

	public func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
		false
	}

	public func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
		if !flag {
			session?.mainWindowController.showWindow(nil)
		}
		return true
	}

	private func liveDelegatesForTermination(in session: AppSession) -> [MosaicWebViewDelegate] {
		let front = (BrowserWindowController.currentKey as? AuxiliaryBrowserWindowController).map { [$0.webDelegate] }
			?? keyMainWindowController?.liveDelegatesForUnload() ?? []
		return (front + session.allMainWindows.flatMap { $0.liveDelegatesForUnload() })
			.filter { !$0.canSkipBeforeUnloadCheck }
	}

	func confirmTermination(
		activeDownloadCount: Int,
		isRestartingForUpdate: Bool,
		hasVisibleWindows: Bool,
		runAlert: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
	) -> Bool {
		if activeDownloadCount > 0 {
			let alert = NSAlert.downloadInterrupt(count: activeDownloadCount, action: isRestartingForUpdate ? .restart : .quit)
			return runAlert(alert) == .alertFirstButtonReturn
		}
		guard warnBeforeQuitting, !isRestartingForUpdate, hasVisibleWindows else { return true }
		let alert = NSAlert.make(
			title: "Are you sure you want to quit Mosaic?",
			style: .warning,
			buttons: ["Quit", "Quit, and don't ask again", "Cancel"]
		)
		switch runAlert(alert) {
			case .alertFirstButtonReturn:
				return true
			case .alertSecondButtonReturn:
				$warnBeforeQuitting.withLock { $0 = false }
				return true
			default:
				return false
		}
	}

	public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
		guard let session else { return .terminateNow }
		guard !isConfirmingTermination else { return .terminateLater }
		let hasVisibleWindows = session.mainWindowController.hasVisibleWindows || !session.privateWindows.isEmpty
		let isRestartingForUpdate = session.updater.isRestartingForUpdate
		if !confirmTermination(
			activeDownloadCount: session.downloadManager.activeDownloadCount(),
			isRestartingForUpdate: isRestartingForUpdate,
			hasVisibleWindows: hasVisibleWindows
		) {
			session.updater.cancelRestartForUpdate()
			return .terminateCancel
		}
		let delegates = liveDelegatesForTermination(in: session)
		let needsTabFlush = session.pool.liveTabCount > 0
		let needsProcessShutdown = session.extensionManager.nativeMessaging.hasPendingProcesses
		let needsDownloadCancel = session.downloadManager.hasPendingTransfers
		guard !delegates.isEmpty || needsTabFlush || needsProcessShutdown || needsDownloadCancel || isRestartingForUpdate else {
			stopSession(session)
			PerformanceMonitor.shared.stop()
			session.updater.installStagedUpdateOnQuitIfNeeded()
			return .terminateNow
		}
		isConfirmingTermination = true
		Task { @MainActor [weak self] in
			defer { self?.isConfirmingTermination = false }
			if !delegates.isEmpty, !(await MosaicWebViewDelegate.confirmAllUnload(of: delegates)) {
				session.updater.cancelRestartForUpdate()
				sender.reply(toApplicationShouldTerminate: false)
				return
			}
			let teardown: @MainActor () async -> Void = { [weak self] in
				let liveCount = session.allMainWindows.reduce(0) { $0 + $1.pool.liveTabCount }
				defer { PerformanceMonitor.shared.stop() }
				await PerformanceMonitor.shared.measure("quit.teardown") {
					let cancelDownloads = Task.immediate {
						await session.downloadManager.cancelAllActive(timeout: .milliseconds(400))
					}
					self?.stopSession(session)
					async let flushTabs: Void = session.pool.flushAllStates()
					async let reapProcesses: Void = session.extensionManager.nativeMessaging.shutdownAndWait(timeout: .milliseconds(400))
					_ = await (flushTabs, reapProcesses, cancelDownloads.value)
				} fields: { _ in
					["live_tabs": liveCount, "native_procs": needsProcessShutdown]
				}
			}
			if isRestartingForUpdate {
				await session.mainWindowController.performUpdateExit(alongside: teardown)
			} else {
				await teardown()
			}
			session.updater.installStagedUpdateOnQuitIfNeeded()
			sender.reply(toApplicationShouldTerminate: true)
		}
		return .terminateLater
	}

	// MARK: - Responder Actions

	@objc func performAppAction(_ sender: Any?) {
		guard let action = AppAction(sender: sender), let session else { return }
		switch action {
			case .newMosaicLite: session.mainWindowController.openMosaicLite(url: nil)
			case .newPrivateWindow: session.openPrivateWindow(referenceFrame: (keyMainWindowController ?? session.mainWindowController).window?.frame)
			case .showMainWindow: session.mainWindowController.present()
			case .showDownloads: session.downloadManager.showDefaultFolder()
			case .toggleStayOnTop:
				if let win = NSApp.keyWindow {
					win.level = win.level == .floating ? .normal : .floating
				}
			case .newProfile:
				NSAlert.promptText(title: "New Profile", placeholder: "Profile name", confirmTitle: "Create", in: NSApp.keyWindow ?? session.mainWindowController.window) { raw in
					if let name = raw.nonEmptyTrimmed {
						_ = session.store.createProfile(name: name)
					}
				}
			case .showHistory:
				session.mainWindowController.present()
				session.mainWindowController.presentCommandPalette(mode: .history)
			case .clearHistory:
				if let pid = activePersistentProfileID {
					confirmClearHistory(for: pid, in: NSApp.keyWindow ?? session.mainWindowController.window, store: session.store)
				}
			case .openChromeWebStore:
				if let pid = activePersistentProfileID {
					session.store.openChromeWebStore(profileID: pid)
				}
			case .showExtensionsSettings: session.ensureSettingsWindowController().show(tab: .extensions)
			case .showProfilesSettings: session.ensureSettingsWindowController().show(tab: .profiles)
			case .showSettings: session.ensureSettingsWindowController().show()
			case .importBrowserData: session.showImportWindow()
			case .checkForUpdates: session.checkForUpdatesManually()
			case .smartUndo: dispatchSmartUndo(isRedo: false, sender: sender)
			case .smartRedo: dispatchSmartUndo(isRedo: true, sender: sender)
		}
	}

	private func dispatchSmartUndo(isRedo: Bool, sender: Any?) {
		let selector = Selector((isRedo ? "redo:" : "undo:"))
		if let target = NSApp.validatedTarget(forAction: selector) {
			NSApp.sendAction(selector, to: target, from: sender)
		} else {
			keyMainWindowController?.sidebarController.performBrowserUndo(isRedo: isRedo)
		}
	}

	private func validateSmartUndo(isRedo: Bool, menuItem: NSMenuItem) -> Bool {
		let fallback = isRedo ? "Redo" : "Undo"
		if NSApp.validatedTarget(forAction: Selector((isRedo ? "redo:" : "undo:"))) != nil {
			menuItem.title = fallback
			return true
		}
		if let title = keyMainWindowController?.store.undoMenuTitle(isRedo: isRedo) {
			menuItem.title = title
			return true
		}
		menuItem.title = fallback
		return false
	}

	@objc func performMainAction(_ sender: Any?) {
		guard MainAction(sender: sender) == .newTab, let main = session?.mainWindowController else { return }
		main.present()
		main.handleMainAction(.newTab)
	}

	@objc func performPageAction(_ sender: Any?) {
		guard PageAction(sender: sender) == .focusAddress, let main = session?.mainWindowController else { return }
		main.present()
		main.presentCommandPalette(mode: .openLocation)
	}

	@objc func selectSpaceByTag(_ sender: Any?) {
		guard let main = session?.mainWindowController else { return }
		main.present()
		main.selectSpaceByTag(sender)
	}

	@objc func triggerExtensionFromMenu(_ sender: NSMenuItem) {
		guard let extID = sender.representedObject as? UUID,
		      let targetWin = keyMainWindowController ?? session?.mainWindowController,
		      let profileID = targetWin.store.activeProfile?.id else { return }
		if targetWin.window?.isVisible != true {
			targetWin.present()
		}
		targetWin.sidebarController.triggerExtension(extID, profileID: profileID)
	}

	private func confirmClearHistory(for profileID: UUID, in window: NSWindow?, store: BrowserStore) {
		let name = store.profiles[id: profileID]?.name ?? "this profile"
		NSAlert.make(
			title: "Clear Browsing History?",
			message: "This will permanently delete all browsing history for \"\(name)\".",
			style: .warning, buttons: ["Clear History", "Cancel"], destructiveFirst: true
		).present(in: window) { store.clearHistory(for: profileID) }
	}

	private func makeMenuContext(for kind: MainMenuKind) -> MainMenuContext {
		var ctx = MainMenuContext()
		switch kind {
			case .file, .view:
				ctx.hasOpenTab = keyMainWindowController?.hasOpenTab ?? false
				if let browserWin = BrowserWindowController.currentKey {
					ctx.hasOpenPage = browserWin.activeTargetWebView != nil
					ctx.activePageURL = browserWin.activePageURL
				}
			case .spaces:
				if let mainWin = keyMainWindowController {
					ctx.isPrivate = mainWin.isPrivate
					ctx.spaces = mainWin.isPrivate ? [] : mainWin.store.spaces.elements
					ctx.activeSpaceID = mainWin.store.activeSpaceID
				} else if let store = session?.store {
					ctx.spaces = store.spaces.elements
					ctx.activeSpaceID = store.activeSpaceID
				}
			case .extensions:
				ctx.isPrivate = keyMainWindowController?.isPrivate ?? false
				if let extensionManager = session?.extensionManager, let profileID = activePersistentProfileID {
					ctx.extensions = extensionManager.installed
						.filter { $0.profileID == profileID && (!ctx.isPrivate || $0.allowInPrivate) }
						.map { MainMenuExtensionEntry(id: $0.id, name: $0.name, icon: extensionManager.icon(for: $0.id, size: CGSize(width: 16, height: 16))) }
				}
		}
		return ctx
	}

	public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
		switch menuItem.action {
			case MainAction.selector: return MainAction(sender: menuItem) == .newTab
			case PageAction.selector: return PageAction(sender: menuItem) == .focusAddress
			case #selector(selectSpaceByTag(_:)): return session.map { (0..<$0.store.spaces.count).contains(menuItem.tag) } ?? false
			case #selector(triggerExtensionFromMenu(_:)):
				return (menuItem.representedObject as? UUID).flatMap { session?.extensionManager.installed[id: $0]?.isEnabled } ?? false
			case AppAction.selector:
				guard let action = AppAction(sender: menuItem) else { return false }
				switch action {
					case .smartUndo: return validateSmartUndo(isRedo: false, menuItem: menuItem)
					case .smartRedo: return validateSmartUndo(isRedo: true, menuItem: menuItem)
					case .toggleStayOnTop:
						menuItem.state = NSApp.keyWindow?.level == .floating ? .on : .off
						return NSApp.keyWindow != nil
					case .clearHistory, .openChromeWebStore: return activePersistentProfileID != nil
					case .newProfile, .showHistory: return session != nil
					case .importBrowserData: return session != nil && session?.isImporting != true
					case .checkForUpdates: return session != nil && session?.isCheckingForUpdates != true
					default: return true
				}
			default: return true
		}
	}
}

@MainActor
fileprivate final class GlobalMosaicLiteHotKey {
	private static let signature: OSType = 0x4D53_4C54 // 'MSLT'
	private static let identifier: UInt32 = 1

	private var eventHandlerRef: EventHandlerRef?
	private var hotKeyRef: EventHotKeyRef?
	private let onTrigger: @MainActor () -> Void

	init(onTrigger: @escaping @MainActor () -> Void) {
		self.onTrigger = onTrigger
	}

	isolated deinit { unregister() }

	func setEnabled(_ enabled: Bool) {
		enabled ? register() : unregister()
	}

	private func register() {
		guard hotKeyRef == nil else { return }
		if eventHandlerRef == nil {
			var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
			InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
				guard let event, let userData else { return noErr }
				var hotKeyID = EventHotKeyID()
				let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
				guard status == noErr, hotKeyID.signature == GlobalMosaicLiteHotKey.signature, hotKeyID.id == GlobalMosaicLiteHotKey.identifier else { return noErr }
				let holder = Unmanaged<GlobalMosaicLiteHotKey>.fromOpaque(userData).takeUnretainedValue()
				MainActor.assumeIsolated { holder.onTrigger() }
				return noErr
			}, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &eventHandlerRef)
		}
		RegisterEventHotKey(UInt32(kVK_ANSI_N), UInt32(cmdKey | optionKey), EventHotKeyID(signature: Self.signature, id: Self.identifier), GetApplicationEventTarget(), 0, &hotKeyRef)
	}

	func unregister() {
		if let ref = hotKeyRef {
			UnregisterEventHotKey(ref); hotKeyRef = nil
		}
		if let handler = eventHandlerRef {
			RemoveEventHandler(handler); eventHandlerRef = nil
		}
	}
}
