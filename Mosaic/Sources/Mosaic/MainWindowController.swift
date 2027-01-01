import AppKit
import WebKit
import Sharing
import SnapKit
import SwiftUI
import WebKitSPI
import QuickLookUI
import SwiftNavigation
import SecurityInterface

@MainActor
final class MainWindowController: BrowserWindowController, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
	let store: BrowserStore
	let pool: WebTabPool
	let adblockManager: AdblockManager
	let extensionProfileID: UUID?
	let mcpController: MCPBridgeController?
	let updater: AppUpdater?
	let lifecycleManager: TabLifecycleManager?
	let sidebarController: SidebarViewController
	let sidebarLayout: SidebarContainerController
	let extensionSidebarPanel = ExtensionSidebarPanelView()
	let tabSwitcher: TabSwitcherOverlayView

	var downloadManager: DownloadManager {
		pool.runtime.downloadManager
	}

	var extensionManager: ExtensionManager? {
		pool.runtime.extensionManager
	}

	override var isPrivate: Bool {
		store.isPrivate
	}

	var onClosed: ((MainWindowController) -> Void)?
	var extensionSidebarWidthConstraint: Constraint?
	var extensionSidebarLeadingConstraint: Constraint?
	private(set) var auxiliaryWindows: [AuxiliaryBrowserWindowController] = []

	var hasVisibleWindows: Bool {
		window?.isVisible == true || !auxiliaryWindows.isEmpty
	}

	var activeWebView: MosaicWebView? {
		store.activeTabID.flatMap { pool.webView(for: $0) }
	}

	private var activePeek: PeekOverlayController? {
		(store.activeTabID ?? displayedTabID).flatMap { peeksByTab[$0] }
	}

	private var allWebDelegates: [MosaicWebViewDelegate] {
		pool.liveSessions + auxiliaryWindows.map(\.webDelegate) + peeksByTab.values.map(\.webDelegate)
	}

	override var closeConfirmationDelegates: [MosaicWebViewDelegate] {
		isPrivate ? liveDelegatesForUnload() : []
	}

	func hasOpenPeek(for tabID: UUID) -> Bool {
		peeksByTab[tabID] != nil
	}

	var openPeekCount: Int {
		peeksByTab.count
	}

	override var activeTargetWebView: MosaicWebView? {
		activePeek?.webView ?? activeWebView
	}

	override var activePageOverlay: PageOverlayView {
		activePeek?.pageOverlay ?? pageOverlay
	}

	override var activeTargetStore: BrowserStore? {
		store
	}

	override var activeTargetProfileID: UUID? {
		activePeek?.profileID ?? store.activeTab?.profileID ?? store.activeProfile?.id
	}

	override var paletteRuntime: MosaicEngineRuntime? {
		pool.runtime
	}

	override var preconnectTargetWebView: MosaicWebView? {
		activeTargetWebView ?? pool.liveSessions.first(where: { $0.profileID == activeTargetProfileID })?.webView
	}

	override var persistentProfileID: UUID? {
		isPrivate ? extensionProfileID : store.activeProfile?.id
	}

	override var activePageURL: URL? {
		activePeek?.currentURL ?? activeWebView?.displayedURL ?? store.activeTab.flatMap { URL(string: $0.url) }
	}

	var activeTargetSite: (profileID: UUID, url: URL, host: String)? {
		guard let url = activePageURL, url.isHTTPOrHTTPS, let host = url.normalizedHost,
		      let profileID = activeTargetProfileID else { return nil }
		return (profileID, url, host)
	}

	var hasOpenTab: Bool {
		store.activeTab != nil || activePeek != nil
	}

	private let contentHost = NSView()
	let webHost = NSView()
	private let loadingIndicator = LoadingIndicatorView()
	private lazy var mcpHandoffBanner: NSHostingView<MCPHandoffBannerView>? = mcpController.map {
		let hosting = NSHostingView(rootView: MCPHandoffBannerView(store: store, handoffStore: $0.handoffStore))
		hosting.sizingOptions = .intrinsicContentSize
		return hosting
	}

	private var peeksByTab: [UUID: PeekOverlayController] = [:]
	private var dismissingPeeks: [PeekOverlayController] = []
	private var previewItemURL: URL?
	private var previewSourceScreenRect: NSRect = .zero
	private var displayedTabID: UUID?
	private var tabSwitchGeneration = 0
	var performanceMonitor = PerformanceMonitor.shared
	private var appliedThemePalette: SpacePalette?
	private var lastAnimatedDownloadID: Int?
	var confirmActiveDownloadsClose: @MainActor (NSAlert, NSWindow) async -> Bool = { await $0.confirm(in: $1) }
	private var autoPiPTabID: UUID?
	private var autoPiPTimeout: Task<Void, Never>?
	private var appActivationObservers: [NotificationCenter.ObservationToken] = []
	private var observationTokens: [ObserveToken] = []
	private var isStarted = false
	private var lastHandoffKey: (url: URL, title: String)?

	@SharedReader(.mosaicLiteOptionCommandClick) private var mosaicLiteOptionCommandClick
	@SharedReader(.mosaicLiteAutoArchiveHours) private var mosaicLiteAutoArchiveHours
	@SharedReader(.peekOnShiftClick) private var peekOnShiftClick
	@SharedReader(.peekOnExternalLinks) private var peekOnExternalLinks

	init(
		store: BrowserStore, pool: WebTabPool, adblockManager: AdblockManager,
		extensionProfileID: UUID? = nil, mcpController: MCPBridgeController? = nil,
		updater: AppUpdater? = nil,
		initialFrame: NSRect? = nil, cascadeOffset: CGFloat = 0
	) {
		self.store = store
		self.pool = pool
		self.adblockManager = adblockManager
		self.extensionProfileID = extensionProfileID
		self.mcpController = mcpController
		self.updater = store.isPrivate ? nil : updater
		let downloads = pool.runtime.downloadManager
		lastAnimatedDownloadID = downloads.lastStartedEvent?.id
		lifecycleManager = store.isPrivate ? nil : TabLifecycleManager(pool: pool)
		sidebarController = SidebarViewController(
			store: store, adblockManager: adblockManager,
			updater: self.updater, downloadManager: downloads
		)
		sidebarLayout = SidebarContainerController(isPrivate: store.isPrivate)
		tabSwitcher = TabSwitcherOverlayView(store: store, pool: pool)

		let window = NSWindow.makeMosaicWindow(
			contentRect: NSRect(x: 0, y: 0, width: 1340, height: 860),
			minSize: NSSize(width: 720, height: 480),
			toolbarIdentifier: "MosaicMainToolbar",
			autosaveName: store.isPrivate ? nil : "MosaicMainWindow",
			initialFrame: initialFrame,
			cascadeOffset: cascadeOffset
		)
		if store.isPrivate {
			window.sharingType = .none
		}

		super.init(window: window)
		window.delegate = self
		(window as? MosaicWindow)?.onInterceptEvent = { [weak self] event in
			guard let self, !self.isCommandPaletteVisible else { return false }
			if event.type == .flagsChanged {
				self.tabSwitcher.handleFlagsChanged(event); return false
			}
			return self.tabSwitcher.handleKeyEvent(event, in: self.window)
		}
		pool.host = self
		store.confirmUnloadTabs = { [weak self] tabIDs, partial, commit in
			self?.confirmUnloadTabs(tabIDs, partial: partial, commit: commit)
		}
		store.onTabsInvalidated = { [weak self] items in
			guard let self else { return }
			for (id, _) in items {
				self.detachLiveTab(id)
				self.mcpController?.notifyTabClosed(tabID: id)
			}
			if self.isStarted {
				self.syncDisplayedTab(self.store.activeTabID)
			}
		}
		if !store.isPrivate {
			extensionManager?.browserHost = self
			mcpController?.host = self
		}
		sidebarController.host = self
		buildHierarchy()
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	// MARK: - Window & Lifecycle

	func start() {
		guard !isStarted else { return }
		isStarted = true
		if !store.isPrivate {
			configureLifecycle()
		} else if let extProfileID = extensionProfileID, let privateProfileID = store.activeProfile?.id {
			extensionManager?.registerPrivateWindow(host: self, sourceProfileID: extProfileID, privateProfileID: privateProfileID)
		}
		startObserving()
	}

	override func showWindow(_ sender: Any?) {
		start()
		super.showWindow(sender)
	}

	func windowDidBecomeKey(_: Notification) {
		sidebarLayout.windowDidBecomeKey()
		if let profileID = store.activeProfile?.id {
			extensionManager?.notifyWindowFocused(profileID: profileID)
		}
	}

	func windowDidResignKey(_: Notification) {
		tabSwitcher.cancel()
		sidebarLayout.windowDidResignKey()
	}

	override func fullScreenStateDidChange() {
		super.fullScreenStateDidChange()
		sidebarLayout.updateTrafficLightsVisibility(animated: false)
		sidebarController.view.needsLayout = true
	}

	private var activePrivateDownloadCount: Int {
		guard isPrivate, let profileID = store.activeProfile?.id else { return 0 }
		return downloadManager.activeDownloadCount(profileID: profileID)
	}

	override func makeCloseConfirmation(for window: NSWindow) -> (@MainActor () async -> Bool)? {
		let downloads = activePrivateDownloadCount
		let unload = super.makeCloseConfirmation(for: window)
		guard downloads > 0 || unload != nil else { return nil }
		return { [weak self, weak window] in
			guard let self, let window else { return false }
			if downloads > 0 {
				let alert = NSAlert.downloadInterrupt(count: downloads, action: .closeIncognitoWindow)
				guard await self.confirmActiveDownloadsClose(alert, window) else { return false }
			}
			return await unload?() ?? true
		}
	}

	func windowWillClose(_: Notification) {
		tabSwitcher.cancel()
		loadingIndicator.retarget(nil)
		sidebarLayout.windowWillClose()
		dismissCommandPalette(restoreFocus: false)
		dismissToast()
		sidebarController.dismissTransientUI()
		if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.dataSource === self {
			panel.close()
		}
		if isPrivate {
			stop()
			onClosed?(self)
		} else {
			closeExtensionSidebar()
		}
	}

	func stop() {
		isStarted = false
		tabSwitchGeneration &+= 1
		observationTokens.forEach { $0.cancel() }
		observationTokens.removeAll()
		loadingIndicator.retarget(nil)
		pageOverlay.retarget(nil)
		dismissAllPeeksImmediately()
		tabSwitcher.cancel()
		(window as? MosaicWindow)?.onInterceptEvent = nil
		lifecycleManager?.stop()
		clearAutoPiP()
		for observer in appActivationObservers {
			NotificationCenter.default.removeObserver(observer)
		}
		appActivationObservers.removeAll()
		for aux in auxiliaryWindows {
			aux.close()
		}
		auxiliaryWindows.removeAll()
		if isPrivate {
			closeExtensionSidebar()
			for profile in store.profiles {
				downloadManager.cancelActive(profileID: profile.id)
			}
			for session in pool.liveSessions {
				pool.closeTab(session.tabID)
			}
			for profile in store.profiles {
				extensionManager?.unregisterPrivateWindow(privateProfileID: profile.id)
				pool.runtime.releasePrivateDataStore(for: profile.id)
			}
		}
	}

	private func configureLifecycle() {
		let center = NotificationCenter.default
		appActivationObservers = [
			center.addObserver(of: NSApp, for: .didResignActive) { [weak self] _ in
				guard let self, self.window?.isVisible == true || NSApp.isHidden, self.window?.isMiniaturized != true,
				      self.window?.attachedSheet == nil, self.activePeek == nil, let id = self.displayedTabID else { return }
				self.maybeEnterAutoPiP(for: id)
			},
			center.addObserver(of: NSApp, for: .didBecomeActive) { [weak self] _ in
				if let self, let id = self.displayedTabID {
					self.exitAutoPiPIfNeeded(for: id)
				}
			},
		]
		guard let lifecycleManager else { return }
		lifecycleManager.onAutoArchiveTick = { [weak self] in self?.archiveExpiredMosaicLiteWindows() }
		lifecycleManager.start()
	}

	func syncContentRuleListsForAllWebViews(force: Bool = false) {
		allWebDelegates.forEach { $0.syncContentRuleLists(force: force) }
	}

	func syncNotificationPermission(_ permission: SitePermissionState, for host: String, profileID: UUID) {
		for d in allWebDelegates where d.profileID == profileID && d.webView.url.flatMap(WebNotificationManager.eligibleHost) == host {
			WebNotificationManager.syncPermission(permission, for: host, on: d.webView, live: true)
		}
	}

	func present(launchCeremony ceremony: LaunchCeremony) {
		guard !isPrivate, ceremony != .none else {
			present()
			return
		}
		let slideIn = if case .updated(_, true) = ceremony { true } else { false }
		UpdateRelaunchTransition.playLaunch(
			window: window,
			hostView: backgroundView,
			slideIn: slideIn,
			present: { self.present() }
		) { [weak self] in
			guard let self, case let .updated(releaseURL, _) = ceremony else { return }
			try? await Task.sleep(for: .milliseconds(340))
			self.updater?.revealUpdatedHint(releaseURL: releaseURL)
		}
	}

	func performUpdateExit(alongside work: @escaping @MainActor () async -> Void) async {
		guard !isPrivate, let window else {
			await work()
			return
		}
		await UpdateRelaunchTransition.playExit(
			of: window,
			webView: activePageOverlay.isShowingError ? nil : activeTargetWebView,
			alongside: work
		)
	}

	private func buildHierarchy() {
		webHost.wantsLayer = true
		viewportView.contentView.addSubview(webHost)
		webHost.pinEdges(to: viewportView.contentView)
		viewportView.contentView.mountAutoresizing(pageOverlay)
		if let mcpHandoffBanner {
			viewportView.contentView.addSubview(mcpHandoffBanner)
			mcpHandoffBanner.snp.makeConstraints {
				$0.centerX.equalToSuperview()
				$0.bottom.equalToSuperview().inset(18)
				$0.leading.greaterThanOrEqualToSuperview().offset(16)
				$0.trailing.lessThanOrEqualToSuperview().inset(16)
			}
		}

		extensionSidebarPanel.onClose = { [weak self] in self?.closeExtensionSidebar() }
		contentHost.addSubviews(viewportView, extensionSidebarPanel, loadingIndicator)
		viewportView.snp.makeConstraints { $0.leading.equalToSuperview(); $0.top.bottom.equalToSuperview().inset(SidebarContainerController.viewportBezel) }
		extensionSidebarPanel.snp.makeConstraints {
			extensionSidebarWidthConstraint = $0.width.equalTo(0).constraint
			extensionSidebarLeadingConstraint = $0.leading.equalTo(viewportView.snp.trailing).constraint
			$0.trailing.top.bottom.equalToSuperview().inset(SidebarContainerController.viewportBezel)
		}
		loadingIndicator.snp.makeConstraints {
			$0.centerX.equalTo(viewportView)
			$0.centerY.equalTo(contentHost.snp.top).offset(SidebarContainerController.viewportBezel / 2)
		}

		sidebarLayout.preventsHoverCollapse = { [weak self] in self?.sidebarController.preventsHoverSidebarCollapse ?? false }
		sidebarLayout.activeWebViewProvider = { [weak self] in self?.activeWebView }
		sidebarLayout.onWillHideHoverSidebar = { [weak self] in self?.sidebarController.dismissTransientUI() }
		sidebarLayout.onSyncViewportBackground = { [weak self] in self?.syncViewportBackgroundColor() }
		sidebarLayout.install(
			in: backgroundView, window: window, contentHost: contentHost,
			sidebarView: sidebarController.view
		)
		backgroundView.addSubview(tabSwitcher)
		tabSwitcher.snp.makeConstraints {
			$0.centerX.equalTo(viewportView).priority(.medium)
			$0.centerY.equalTo(viewportView)
			$0.leading.greaterThanOrEqualToSuperview().offset(16)
			$0.trailing.lessThanOrEqualToSuperview().inset(16)
		}
	}

	private func startObserving() {
		observationTokens = [
			observe { [weak self] in self?.syncDisplayedTab(self?.store.activeTabID) },
			observe { [weak self] in
				guard let self, !self.isPrivate, let profileID = self.store.activeProfile?.id else { return }
				self.extensionManager?.start(profileID: profileID)
			},
			observe { [weak self] in
				guard let self, let event = self.downloadManager.lastStartedEvent, event.id != self.lastAnimatedDownloadID else { return }
				self.lastAnimatedDownloadID = event.id
				if self.shouldAnimateDownload(event) {
					self.animateDownloadDrop()
				}
			},
		]
	}

	// MARK: - Auxiliary Windows & Peek

	func openMosaicLite(url: URL?) {
		let liteCount = auxiliaryWindows.count { $0 is MosaicLiteWindowController }
		let offset = CGFloat(liteCount % 6) * 24
		let controller = MosaicLiteWindowController(store: store, initialURL: url, cascadeOffset: offset, runtime: pool.runtime)
		controller.onPromote = { [weak self] in self?.promoteWebView($0) }
		attachAuxiliaryWindow(controller, url: url ?? URL(string: "about:blank")!, activate: true)
	}

	func archiveExpiredMosaicLiteWindows() {
		let cutoff = Date.now.addingTimeInterval(-Double(mosaicLiteAutoArchiveHours.rawValue) * 3600)
		let expired = auxiliaryWindows.compactMap { $0 as? MosaicLiteWindowController }
			.filter { $0.window?.isKeyWindow != true && $0.lastActiveAt < cutoff }
		for lite in expired {
			Task { @MainActor [weak lite] in
				guard let lite, lite.window?.isKeyWindow != true, await lite.webDelegate.confirmBeforeUnload(interactive: false) else { return }
				lite.close()
			}
		}
	}

	private func attachAuxiliaryWindow(
		_ controller: AuxiliaryBrowserWindowController, sourceTabID: UUID? = nil, sourceFrameID: Int = 0, url: URL, activate: Bool
	) {
		controller.onCreateChildWebView = { [weak self] aux, frameID, childURL, config, features in
			self?.openChildWebView(from: aux.tabID, sourceFrameID: frameID, url: childURL, configuration: config, windowFeatures: features)
		}
		controller.onClosed = { [weak self] closed in self?.auxiliaryWindows.removeAll { $0 === closed } }
		auxiliaryWindows.append(controller)
		if let auxWin = controller.window {
			extensionManager?.registerPopupWindow(
				tabID: controller.tabID, profileID: controller.profileID, window: auxWin,
				webView: controller.webView, sourceTabID: sourceTabID, sourceFrameID: sourceFrameID, url: url
			)
		}
		controller.present(activate: activate)
	}

	private func dismissAllPeeksImmediately() {
		let toFinish = dismissingPeeks
		dismissingPeeks.removeAll()
		toFinish.forEach { $0.finishDismissImmediately() }
		peeksByTab.values.forEach { $0.dismiss(animated: false) }
	}

	func presentPeek(url: URL, profileID: UUID, sourceTabID: UUID? = nil, originScreenPoint: NSPoint? = nil) {
		guard let sourceTabID = sourceTabID ?? store.activeTabID else { return }
		if sourceTabID == store.activeTabID, displayedTabID != sourceTabID {
			syncDisplayedTab(sourceTabID)
		}
		peeksByTab[sourceTabID]?.dismiss(animated: false)
		let peek = PeekOverlayController(
			url: url, profileID: profileID, sourceTabID: sourceTabID, isPrivate: isPrivate,
			extensionProfileID: extensionProfileID, palette: store.activeSpace.palette,
			store: store, runtime: pool.runtime
		)
		let peekTabID = peek.tabID
		let host = url.host(percentEncoded: false) ?? ""
		sidebarController.peekIndicators[sourceTabID] = ActivePeekIndicator(
			sourceTabID: sourceTabID, host: host, favicon: isPrivate ? nil : FaviconCache.shared.cachedImage(for: host)
		)
		peek.onIndicatorChanged = { [weak self, weak peek] host, favicon in
			guard let self, let peek, self.peeksByTab[sourceTabID] === peek else { return }
			self.sidebarController.peekIndicators[sourceTabID] = ActivePeekIndicator(sourceTabID: sourceTabID, host: host, favicon: favicon)
		}
		peek.webDelegate.onPrepareForDialog = { [weak self] in self?.focusTabForDialog(sourceTabID) }
		peek.webDelegate.onOpenURLInNewTab = { [weak self] targetURL, inBackground in
			self?.openTab(url: targetURL, select: !inBackground, source: (peekTabID, 0))
		}
		let detach: @MainActor (PeekOverlayController?, Bool) -> Void = { [weak self] current, keepDismissing in
			guard let self else { return }
			self.extensionManager?.unregisterPopupWindow(tabID: peekTabID, profileID: profileID)
			guard let current, self.peeksByTab[sourceTabID] === current else { return }
			self.peeksByTab.removeValue(forKey: sourceTabID)
			self.sidebarController.peekIndicators.removeValue(forKey: sourceTabID)
			if keepDismissing {
				self.dismissingPeeks.append(current)
			}
			if sourceTabID == (self.store.activeTabID ?? self.displayedTabID) {
				self.syncActiveToolbarAndLoading()
			}
		}
		peek.onExpand = { [weak self, weak peek] handoff in detach(peek, false); self?.promoteWebView(handoff) }
		peek.onWillDismiss = { [weak self, weak peek] in
			guard let self else { return }
			detach(peek, true)
			if peek?.isParked != true, !self.isCommandPaletteVisible, sourceTabID == self.store.activeTabID, sourceTabID == self.displayedTabID {
				self.window?.focus(self.activeWebView)
			}
		}
		peek.onDidFinishDismiss = { [weak self, weak peek] in
			if let self, let peek {
				self.dismissingPeeks.removeAll { $0 === peek }
			}
		}
		peeksByTab[sourceTabID] = peek
		if sourceTabID == (store.activeTabID ?? displayedTabID) {
			syncActiveToolbarAndLoading()
		}
		peek.present(in: contentHost, backgroundViewport: viewportView, from: pool.webView(for: sourceTabID), atScreenPoint: originScreenPoint)
		if let window {
			extensionManager?.registerPopupWindow(
				tabID: peekTabID, profileID: profileID, window: window, webView: peek.webView, sourceTabID: sourceTabID, url: url
			) { [weak peek] in peek?.dismiss() }
		}
	}

	func promoteWebView(_ handoff: WebViewHandoff) {
		guard let targetSpace = store.resolvedSpace(for: handoff.targetSpaceID ?? store.activeSpaceID),
		      let created = store.openTab(url: handoff.url, title: handoff.title, kind: .today, in: targetSpace.id, select: false) else
		{
			if let live = handoff.webView {
				pool.runtime.closeWebView(live)
			}
			return
		}
		if let live = handoff.webView, targetSpace.profileID == handoff.sourceProfileID {
			pool.adoptWebView(live, tabID: created.id, profileID: targetSpace.profileID, isPrivate: isPrivate)
			if let host = handoff.url.host(percentEncoded: false) {
				live.pageZoom = store.pageZoom(for: host, profileID: targetSpace.profileID)
			}
		} else if let live = handoff.webView {
			pool.runtime.closeWebView(live)
		}
		store.selectTab(created.id)
		present()
	}

	// MARK: - Command Palette

	func presentCommandPalette(mode: CommandBarMode) {
		guard let window else { return }
		sidebarController.dismissTransientUI()
		commandPalette.present(
			mode: mode, relativeTo: window, anchorView: viewportView, swallowView: activePeek?.view, store: store,
			originTabID: activePeek == nil ? store.activeTabID : nil,
			activeURLString: activePageURL?.absoluteString,
			activeTitle: activePeek?.webView.title?.nonEmptyTrimmed ?? store.activeTab?.displayTitle,
			liveTabIDs: Set(pool.liveSessions.map(\.tabID))
		)
	}

	override func navigatePaletteURL(_ url: URL, openInNewTab: Bool) {
		if openInNewTab {
			openTab(url: url)
		} else if let peek = activePeek {
			peek.webView.loadNavigableURL(url)
		} else if let tabID = store.activeTabID {
			loadURL(url, in: tabID)
		} else {
			openTab(url: url)
		}
	}

	override func activatePaletteTab(_ tabID: UUID) {
		store.selectTab(tabID)
	}

	override func didHandlePaletteSelection() {
		sidebarLayout.hideHoverSidebar()
	}

	// MARK: - Tabs, Sessions & Media

	var defaultViewportFrame: CGRect {
		let size = webHost.bounds.size
		return CGRect(origin: .zero, size: size.width > 0 && size.height > 0 ? size : CGSize(width: 1280, height: 800))
	}

	@discardableResult
	func openTab(
		url: URL,
		kind: TabKind = .today,
		in spaceID: Space.ID? = nil,
		select: Bool = true,
		source: (tabID: UUID, frameID: Int)? = nil,
		configuration: WKWebViewConfiguration? = nil
	) -> (tab: TabRecord, session: WebTabSession)? {
		let targetSpace = store.resolvedSpace(for: spaceID)
		let profileID = targetSpace?.profileID ?? source.flatMap { store.tabs[id: $0.tabID]?.profileID } ?? store.activeProfile?.id
		let targetURL = (!isPrivate && configuration == nil ? profileID.flatMap { extensionManager?.resolveExtensionNavigationURL(url, profileID: $0) } : nil) ?? url
		let storedURL = targetURL.isWebExtension ? targetURL.strippingFragment : targetURL
		guard let created = store.openTab(url: storedURL, kind: kind, in: targetSpace?.id, insertAfter: source?.tabID, select: select) else { return nil }
		let isActive = created.id == store.activeTabID
		let session = ensureTabSession(
			for: created, overrideURL: targetURL, activate: isActive,
			existingConfiguration: configuration, restoreFromDisk: false
		)
		if let source {
			extensionManager?.notifyCreatedNavigationTarget(
				sourceTabID: source.tabID, sourceFrameID: source.frameID,
				targetTabID: created.id, url: targetURL, profileID: created.profileID
			)
		}
		if isActive, isStarted {
			syncDisplayedTab(created.id)
		}
		return (created, session)
	}

	func ensureTabSession(
		for tab: TabRecord, overrideURL: URL? = nil, activate: Bool = true,
		existingConfiguration: WKWebViewConfiguration? = nil, restoreFromDisk: Bool = true
	) -> WebTabSession {
		pool.ensureSession(
			tabID: tab.id, profileID: tab.profileID, url: overrideURL ?? URL(string: tab.url),
			isPrivate: isPrivate, extensionProfileID: extensionProfileID,
			isMuted: tab.isMuted, activate: activate,
			existingConfiguration: existingConfiguration, restoreFromDisk: restoreFromDisk
		)
	}

	private func syncDisplayedTab(_ tabID: UUID?) {
		if displayedTabID == tabID, let webView = tabID.flatMap({ pool.webView(for: $0) }) {
			let expectedView: NSView? = webView.isInFullscreenSession ? webView.fullScreenPlaceholderView : webView
			if expectedView == nil || expectedView?.superview === webHost, activePeek?.isParked != true {
				return
			}
		}
		let previousTabID = displayedTabID
		if let oldID = previousTabID, oldID != tabID {
			sidebarLayout.cancelAnimationIfNeeded()
			peeksByTab[oldID]?.setParked(true)
			let oldWebView = pool.webView(for: oldID)
			if let oldWebView {
				if !oldWebView.isInFullscreenSession {
					Task { [weak self] in await self?.pool.captureSnapshot(for: oldID) }
				}
				maybeEnterAutoPiP(for: oldID)
				if oldWebView.isInspectorVisible {
					oldWebView.closeInspector()
				}
			}
			webHost.subviews.forEach { $0.removeFromSuperview() }
			if oldWebView?.isInFullscreenSession != true {
				pool.markWarm(oldID)
			}
		}
		displayedTabID = tabID
		tabSwitchGeneration &+= 1

		guard let tabID, let tab = store.tabs[id: tabID] else {
			syncViewportBackgroundColor()
			syncActiveToolbarAndLoading(forceNilToolbar: true)
			pageOverlay.retarget(nil)
			window?.title = formattedWindowTitle(nil)
			updateHandoff()
			return
		}
		let switchState = store.runtimeState(for: tabID).sleepState
		let isColdSwitch = switchState != .active && switchState != .warm
		let monitor = performanceMonitor
		let switchStart: SuspendingClock.Instant? = monitor.isEnabled ? .now : nil
		let session = monitor.traceMain("tab.switch", minMs: 12, always: isColdSwitch, tally: true) {
			let session = ensureTabSession(for: tab)
			let webView = session.webView
			if webView.isInFullscreenSession {
				if let placeholder = webView.fullScreenPlaceholderView, placeholder.superview !== webHost {
					webHost.mountAutoresizing(placeholder)
				}
			} else {
				webHost.mountAutoresizing(webView)
			}
			if NSApp.isActive {
				exitAutoPiPIfNeeded(for: tabID)
			}
			syncViewportBackgroundColor()
			pageOverlay.retarget(webView)
			window?.title = formattedWindowTitle(tab.title)
			extensionManager?.notifyTabActivated(tab.id, previousTabID: previousTabID == tab.id ? nil : previousTabID, profileID: tab.profileID)
			updateHandoff()
			peeksByTab[tabID]?.setParked(false)
			syncActiveToolbarAndLoading()
			focusActiveWebViewIfIdle()
			return session
		} fields: { session in
			[
				"state": switchState.rawValue,
				"host": Perf.host(session.webView.displayedURL ?? URL(string: tab.url), private: isPrivate),
				"live_tabs": pool.liveTabCount,
			]
		}
		if let switchStart {
			trackTabPresentation(
				for: session, targetURL: session.webView.displayedURL ?? URL(string: tab.url),
				switchState: switchState, isColdSwitch: isColdSwitch, start: switchStart
			)
		}
	}

	private func trackTabPresentation(
		for session: WebTabSession, targetURL: URL?, switchState: TabSleepState, isColdSwitch: Bool, start: SuspendingClock.Instant
	) {
		let generation = tabSwitchGeneration
		let monitor = performanceMonitor
		let webView = session.webView
		let activation = session.activationTask
		let isCurrent = { [weak self, weak webView] () -> Bool in
			guard let self, self.tabSwitchGeneration == generation,
			      let webView, self.activeWebView === webView,
			      monitor.isEnabled, webView.isInteractivePage else { return false }
			return true
		}

		Task.immediate { [weak webView, isPrivate] in
			// The pool marks the tab active before WebKit resumes the page.
			if let activation {
				await activation.value
				guard !activation.isCancelled else { return }
			}
			guard let webView, isCurrent() else { return }
			webView.doAfterNextPresentationUpdate {
				guard isCurrent() else { return }
				let presentMs = PerformanceMonitor.ms(since: start)
				monitor.tally("tab_present", ms: presentMs, slow: presentMs >= 60)
				guard isColdSwitch || presentMs >= 60 else { return }
				monitor.log("tab.switch_present", ms: presentMs) { [
					"state": switchState.rawValue,
					"host": Perf.host(targetURL, private: isPrivate),
				] }
			}
		}
	}

	private func focusActiveWebViewIfIdle() {
		guard let window, !(window.firstResponder is any NSTextInputClient),
		      !isCommandPaletteVisible, window.attachedSheet == nil,
		      previewItemURL == nil, !sidebarController.isCreatingSpace,
		      !activePageOverlay.isShowingError else { return }
		window.focus(activeTargetWebView)
	}

	private func syncActiveToolbarAndLoading(forceNilToolbar: Bool = false) {
		sidebarController.bindToolbar(to: forceNilToolbar ? nil : activeTargetWebView)
		// Peek has its own loading indicator centered above its card; hide the main bezel indicator while Peek is open.
		loadingIndicator.retarget((forceNilToolbar || activePeek != nil) ? nil : activeWebView)
	}

	func loadURL(_ url: URL, in tabID: UUID, ensureLoaded: Bool = false) {
		if let session = pool.session(for: tabID) {
			let webView = session.webView
			let needsSwap = (webView.extensionBaseURL != nil || url.isWebExtension)
				&& webView.extensionBaseURL?.isSameWebExtensionOrigin(as: url) != true
			if !needsSwap {
				session.activationTask?.cancel()
				session.activationTask = nil
				webView.loadNavigableURL(url)
				return
			}
			guard session.canSkipBeforeUnloadCheck else {
				Task { @MainActor [weak self] in
					guard let self, await session.confirmBeforeUnload() else { return }
					self.pool.closeTab(tabID)
					self.commitLoadURL(url, in: tabID, ensureLoaded: ensureLoaded)
				}
				return
			}
			pool.closeTab(tabID)
			commitLoadURL(url, in: tabID, ensureLoaded: ensureLoaded)
			return
		}
		commitLoadURL(url, in: tabID, ensureLoaded: ensureLoaded)
	}

	private func commitLoadURL(_ url: URL, in tabID: UUID, ensureLoaded: Bool) {
		let storedURL = url.isWebExtension ? url.strippingFragment : url
		store.recordNavigation(tabID: tabID, url: storedURL, title: nil, recordHistory: false)
		let isActive = tabID == store.activeTabID
		if let tab = store.tabs[id: tabID], ensureLoaded || (isActive && url != storedURL) {
			_ = ensureTabSession(for: tab, overrideURL: url, activate: isActive, restoreFromDisk: false)
		}
		if isActive {
			syncDisplayedTab(tabID)
		}
	}

	// MARK: - Beforeunload Confirmation & Tab Teardown

	func liveDelegatesForUnload() -> [MosaicWebViewDelegate] {
		let active: [MosaicWebViewDelegate] = [activePeek?.webDelegate, store.activeTabID.flatMap(pool.session(for:))].compactMap(\.self)
		return active + peeksByTab.values.map(\.webDelegate) + pool.liveSessions + auxiliaryWindows.map(\.webDelegate)
	}

	func focusTabForDialog(_ tabID: UUID) {
		if store.activeTabID != tabID {
			store.selectTab(tabID)
		}
		syncDisplayedTab(tabID)
		present(activate: false)
	}

	private func unloadDelegates(for tabID: UUID) -> [MosaicWebViewDelegate] {
		[peeksByTab[tabID]?.webDelegate, pool.session(for: tabID)].compactMap(\.self)
	}

	private func confirmUnloadTabs(_ tabIDs: [UUID], partial: Bool, commit: @escaping @MainActor (Set<UUID>) -> Void) {
		let ordered = store.activeTabID.map { id in tabIDs.contains(id) ? [id] + tabIDs.filter { $0 != id } : tabIDs } ?? tabIDs
		guard ordered.contains(where: { unloadDelegates(for: $0).contains { !$0.canSkipBeforeUnloadCheck } }) else {
			commit(Set(tabIDs))
			return
		}
		Task { @MainActor [weak self] in
			guard let self else { return }
			var allowed: Set<UUID> = []
			for tabID in ordered {
				if await MosaicWebViewDelegate.confirmAllUnload(of: self.unloadDelegates(for: tabID)) {
					allowed.insert(tabID)
				} else if !partial {
					return
				}
			}
			if !allowed.isEmpty {
				commit(allowed)
			}
		}
	}

	func closeTab(_ tabID: UUID, forceDelete: Bool, confirmBeforeUnload: Bool = true) {
		let commit: @MainActor (Set<UUID>) -> Void = { [weak self] _ in
			guard let self else { return }
			let wasDrifted = self.store.tabs[id: tabID]?.isPinnedURLDrifted == true
			if case let .sleepPinned(id, _) = self.store.closeTab(tabID, forceDelete: forceDelete) {
				self.detachLiveTab(id, keepSnapshot: !wasDrifted)
			}
		}
		if confirmBeforeUnload {
			store.guardUnload(of: [tabID], commit: commit)
		} else {
			commit([tabID])
		}
	}

	private func detachLiveTab(_ tabID: UUID, keepSnapshot: Bool = false) {
		peeksByTab[tabID]?.dismiss(animated: false)
		clearAutoPiP(ifMatching: tabID)
		pool.closeTab(tabID, keepSnapshot: keepSnapshot)
	}

	func setMuted(_ tabID: UUID, isMuted: Bool) {
		store.setMuted(tabID, isMuted: isMuted)
		pool.webView(for: tabID)?.isAudioMuted = isMuted
	}

	func toggleMute(_ tabID: UUID) {
		if let tab = store.tabs[id: tabID] {
			setMuted(tabID, isMuted: !tab.isMuted)
		}
	}

	func resetPinnedURL(_ tabID: UUID, activate: Bool = false) {
		guard let pinned = store.tabs[id: tabID]?.pinnedURL, let url = URL(string: pinned) else { return }
		if pool.webView(for: tabID) != nil {
			pool.invalidateSnapshot(for: tabID)
			loadURL(url, in: tabID)
		} else {
			pool.closeTab(tabID)
			store.recordNavigation(tabID: tabID, url: url, title: nil, recordHistory: false)
		}
		if activate, store.activeTabID != tabID {
			store.selectTab(tabID)
		}
	}

	func togglePlayPause(_ tabID: UUID, isCurrentlyPlaying: Bool) {
		guard let session = pool.session(for: tabID) else { return }
		Task {
			_ = isCurrentlyPlaying ? await session.webView.pauseNowPlaying() : await session.webView.playNowPlaying()
			session.syncMediaState()
		}
	}

	func togglePiP(_ tabID: UUID) {
		clearAutoPiP(ifMatching: tabID)
		guard let session = pool.session(for: tabID) else { return }
		session.webView.togglePictureInPicture()
		session.syncMediaState()
	}

	private func maybeEnterAutoPiP(for tabID: UUID) {
		guard store.autoPictureInPicture, let tab = store.tabs[id: tabID], !tab.isMuted,
		      store.runtimeState(for: tabID).sleepState == .active, let session = pool.session(for: tabID) else { return }
		let wv = session.webView
		if let host = (wv.url ?? URL(string: tab.url))?.host(percentEncoded: false), !host.isEmpty,
		   !store.isAutoPictureInPictureEnabled(for: host, profileID: tab.profileID)
		{
			return
		}
		guard wv.isAudioPlaying, !wv.isAudioMuted, !wv.isInFullscreenSession, wv.canTogglePictureInPicture, !session.isPictureInPicture,
		      !store.runtimeStates.contains(where: { $0.key != tabID && $0.value.isPictureInPicture }) else { return }
		clearAutoPiP()
		wv.togglePictureInPicture()
		session.syncMediaState()
		autoPiPTabID = tabID
		autoPiPTimeout = Task { @MainActor [weak self] in
			try? await Task.sleep(for: .milliseconds(1200))
			guard let self, !Task.isCancelled, self.autoPiPTabID == tabID, self.autoPiPTimeout != nil else { return }
			self.pool.session(for: tabID)?.syncMediaState()
			if self.autoPiPTimeout != nil {
				self.clearAutoPiP()
			}
		}
	}

	private func exitAutoPiPIfNeeded(for tabID: UUID) {
		guard autoPiPTabID == tabID, let session = pool.session(for: tabID) else { return }
		if session.isPictureInPicture {
			clearAutoPiP()
			session.webView.togglePictureInPicture()
			session.syncMediaState()
		} else if autoPiPTimeout == nil {
			clearAutoPiP()
		}
	}

	private func clearAutoPiP(ifMatching tabID: UUID? = nil) {
		if let tabID, autoPiPTabID != tabID {
			return
		}
		autoPiPTimeout?.cancel(); autoPiPTimeout = nil; autoPiPTabID = nil
	}

	private func formattedWindowTitle(_ title: String?) -> String {
		let trimmed = title?.trimmed ?? ""
		return isPrivate ? (trimmed.isEmpty ? "Incognito Window" : "\(trimmed) — Incognito") : (trimmed.isEmpty ? "Mosaic" : trimmed)
	}

	private func syncViewportBackgroundColor() {
		let color = activeWebView?.underPageBackgroundColor ?? sidebarController.effectivePalette.emptyViewportFill
		viewportView.setBackgroundColor(color.cgColor)
	}

	private func updateHandoff() {
		guard !isPrivate, let tab = store.activeTab, let url = URL(string: tab.url), url.isHTTPOrHTTPS else {
			window?.userActivity = nil; lastHandoffKey = nil; return
		}
		if let last = lastHandoffKey, last.url == url, last.title == tab.title {
			return
		}
		lastHandoffKey = (url, tab.title)
		let activity = window?.userActivity ?? NSUserActivity(activityType: NSUserActivityTypeBrowsingWeb)
		activity.isEligibleForHandoff = true
		activity.isEligibleForSearch = false
		activity.isEligibleForPublicIndexing = false
		activity.title = tab.title
		activity.webpageURL = url
		window?.userActivity = activity
	}

	// MARK: - Sidebar Hover & Theme Preview

	func showHoverSidebar() {
		sidebarLayout.showHoverSidebar()
	}

	func transientSidebarUIDidDismiss() {
		sidebarLayout.transientUIDidDismiss()
		focusActiveWebViewIfIdle()
	}

	func applyThemePalette(_ palette: SpacePalette, animatedDuration: CFTimeInterval = 0) {
		guard appliedThemePalette != palette else { return }
		appliedThemePalette = palette
		loadingIndicator.applyPalette(palette)
		applyWindowTheme(palette, animatedDuration: animatedDuration)
		sidebarLayout.applyPalette(palette, animatedDuration: animatedDuration)
	}

	func previewSpaceTheme(from source: SpacePalette, to target: SpacePalette, fraction: CGFloat) {
		appliedThemePalette = nil
		let blended = source.blended(toward: target, fraction: fraction)
		applyWindowTheme(blended)
		sidebarLayout.applyPalette(blended)
	}

	func endSpaceThemePreview(animatedDuration: CFTimeInterval = 0) {
		applyThemePalette(sidebarController.effectivePalette, animatedDuration: animatedDuration)
	}

	// MARK: - Site Controls, Quick Look & Downloads Drop

	func showConnectionDetails() {
		guard let window, let url = activePageURL ?? store.activeTab.flatMap({ URL(string: $0.url) }) else { return }
		let host = url.host(percentEncoded: false) ?? url.absoluteString
		let trust = activeTargetWebView?.pageError?.certificateTrust ?? activeTargetWebView?.serverTrust
		if let trust, SFCertificatePanel.presentCertificate(trust: trust, host: host, in: window) {
			return
		}
		NSAlert.make(
			title: url.isHTTPS ? "Certificate Unavailable" : "Connection Not Secure",
			message: url.isHTTPS ? "No TLS certificate is currently available for \(host)." : "Your connection to \(host) uses unencrypted HTTP and has no TLS certificate.",
			style: url.isHTTPS ? .informational : .warning
		).beginSheetModal(for: window)
	}

	func previewDownloadedFile(_ url: URL, sourceScreenRect: NSRect) {
		previewItemURL = url
		previewSourceScreenRect = sourceScreenRect
		guard let panel = QLPreviewPanel.shared() else { return }
		window?.makeFirstResponder(window)
		panel.isVisible ? panel.orderFront(nil) : panel.makeKeyAndOrderFront(nil)
		panel.updateController()
		panel.reloadData()
	}

	override nonisolated func acceptsPreviewPanelControl(_: QLPreviewPanel!) -> Bool {
		MainActor.assumeIsolated { previewItemURL != nil }
	}

	override nonisolated func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
		MainActor.assumeIsolated { panel.dataSource = self; panel.delegate = self; panel.reloadData() }
	}

	override nonisolated func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
		MainActor.assumeIsolated {
			if panel.dataSource === self {
				panel.dataSource = nil; panel.delegate = nil
			}
			previewItemURL = nil
		}
	}

	nonisolated func numberOfPreviewItems(in _: QLPreviewPanel!) -> Int {
		MainActor.assumeIsolated { previewItemURL == nil ? 0 : 1 }
	}

	nonisolated func previewPanel(_: QLPreviewPanel!, previewItemAt _: Int) -> (any QLPreviewItem)! {
		MainActor.assumeIsolated { previewItemURL as NSURL? }
	}

	nonisolated func previewPanel(_: QLPreviewPanel!, sourceFrameOnScreenFor _: (any QLPreviewItem)!) -> NSRect {
		MainActor.assumeIsolated { previewSourceScreenRect }
	}

	private func shouldAnimateDownload(_ event: DownloadManager.StartedDownloadEvent) -> Bool {
		guard let window, window.isVisible, event.isPrivate == isPrivate else { return false }
		guard let targetNumber = event.windowNumber else { return !isPrivate }
		if targetNumber == window.windowNumber {
			return true
		}
		return !isPrivate && !NSApp.windows.contains { $0.windowNumber == targetNumber && $0.windowController is MainWindowController }
	}

	private func animateDownloadDrop() {
		SidebarDownloadsTrayView.animateDrop(
			in: backgroundView, fromScreenPoint: NSEvent.mouseLocation,
			toAnchor: sidebarLayout.isSidebarVisible ? sidebarController.downloadsTray.anchorView : nil,
			accentColor: store.activeSpace.palette.accent
		) { [weak self] in
			if let self, self.sidebarLayout.isSidebarVisible {
				self.sidebarController.downloadsTray.bounceAnchor()
			}
		}
	}

	func toggleSitePermission(_ kind: SitePermissionKind) {
		guard let site = activeTargetSite else { return }
		let next: SitePermissionState = store.sitePermission(kind, for: site.host, profileID: site.profileID) == .granted ? .denied : .granted
		if kind == .notifications {
			guard !isPrivate, let host = WebNotificationManager.eligibleHost(for: site.url) else { return }
			store.setSitePermission(.notifications, to: next, for: host, profileID: site.profileID)
			syncNotificationPermission(next, for: host, profileID: site.profileID)
			return
		}
		store.setSitePermission(kind, to: next, for: site.host, profileID: site.profileID)
		if next == .denied, let wv = activeTargetWebView {
			if kind == .camera, wv.cameraCaptureState != .none {
				Task { await wv.setCameraCaptureState(.none) }
			} else if kind == .microphone, wv.microphoneCaptureState != .none {
				Task { await wv.setMicrophoneCaptureState(.none) }
			}
		}
	}

	func toggleAutoPiPForSite() {
		guard let site = activeTargetSite else { return }
		if !store.toggleAutoPictureInPicture(for: site.host, profileID: site.profileID),
		   activePeek == nil, let tabID = store.activeTabID, autoPiPTabID == tabID
		{
			exitAutoPiPIfNeeded(for: tabID)
		}
	}

	func focusWebView(_ targetWebView: WKWebView) -> Bool {
		if let (tabID, _) = peeksByTab.first(where: { $0.value.webView === targetWebView }) {
			focusTabForDialog(tabID); return true
		}
		if let session = pool.liveSessions.first(where: { $0.webView === targetWebView }) {
			store.selectTab(session.tabID); present(activate: false); return true
		}
		if let aux = auxiliaryWindows.first(where: { $0.webView === targetWebView }) {
			aux.present(activate: false); return true
		}
		return false
	}

	// MARK: - WebTabSession Callbacks

	func handleTabNavigation(tabID: UUID, url: URL?, title: String?, recordHistory: Bool) {
		var didUpdateActiveTab = false
		if let url {
			let storedURL = url.isWebExtension ? url.strippingFragment : url
			store.recordNavigation(tabID: tabID, url: storedURL, title: title, recordHistory: recordHistory)
			mcpController?.notifyTabNavigated(tabID: tabID, url: url)
			if let pid = store.tabs[id: tabID]?.profileID {
				extensionManager?.notifyTabChanged(tabID, profileID: pid, properties: [.URL, .title])
			}
			didUpdateActiveTab = tabID == store.activeTabID
			if didUpdateActiveTab {
				syncViewportBackgroundColor()
			}
		} else if let title = title?.nonEmptyTrimmed, let tab = store.tabs[id: tabID] {
			let titleChanged = tab.title != title
			store.updateTabTitle(tabID, title: title)
			if titleChanged {
				extensionManager?.notifyTabChanged(tabID, profileID: tab.profileID, properties: .title)
				didUpdateActiveTab = tabID == store.activeTabID
			}
		}
		if didUpdateActiveTab {
			window?.title = formattedWindowTitle(store.tabs[id: tabID]?.title)
			updateHandoff()
		}
	}

	func handleTabPictureInPictureChanged(tabID: UUID, isPictureInPicture: Bool) {
		guard autoPiPTabID == tabID else { return }
		if isPictureInPicture {
			autoPiPTimeout?.cancel(); autoPiPTimeout = nil
			if displayedTabID == tabID, NSApp.isActive {
				exitAutoPiPIfNeeded(for: tabID)
			}
		} else if autoPiPTimeout == nil {
			clearAutoPiP()
		}
	}

	func openChildWebView(
		from sourceTabID: UUID, sourceFrameID: Int, url: URL,
		configuration: WKWebViewConfiguration, windowFeatures: WKWindowFeatures
	) -> MosaicWebView? {
		let sourceTab = store.tabs[id: sourceTabID]
		let profileID = sourceTab?.profileID
			?? auxiliaryWindows.first(where: { $0.tabID == sourceTabID })?.profileID
			?? store.activeProfile?.id ?? UUID()
		if sourceTab?.kind == .agent {
			return openTab(
				url: url, kind: .agent, in: sourceTab?.spaceID, select: false,
				source: (sourceTabID, sourceFrameID), configuration: configuration
			)?.session.webView
		}
		if !isPrivate, let resolved = extensionManager?.resolveExtensionNavigationURL(url, profileID: profileID) {
			openTab(url: resolved, select: true, source: (sourceTabID, sourceFrameID))
			return nil
		}
		if PopupWindowController.isPopupRequest(windowFeatures) {
			let popup = PopupWindowController(
				profileID: profileID, isPrivate: isPrivate, initialURL: url, configuration: configuration, features: windowFeatures,
				palette: store.activeSpace.palette, parentWindow: window, store: store, runtime: pool.runtime
			)
			popup.webDelegate.onOpenURLInNewTab = { [weak self, weak popup] targetURL, inBackground in
				guard let self, let popup else { return }
				self.openTab(url: targetURL, select: !inBackground, source: (popup.tabID, 0))
			}
			attachAuxiliaryWindow(popup, sourceTabID: sourceTabID, sourceFrameID: sourceFrameID, url: url, activate: false)
			return popup.webView
		}
		return openTab(url: url, select: true, source: (sourceTabID, sourceFrameID), configuration: configuration)?.session.webView
	}

	func handleActivatedLink(from tabID: UUID, fromURL: URL?, toURL: URL, modifiers: NSEvent.ModifierFlags, isMainTarget: Bool) -> Bool {
		if modifiers == [.command, .option], !isPrivate, mosaicLiteOptionCommandClick {
			openMosaicLite(url: toURL); return true
		}
		if modifiers.contains(.command) {
			openTab(url: toURL, select: modifiers.contains(.shift), source: (tabID, 0))
			return true
		}
		let shouldPeek = isMainTarget && (
			(modifiers == .shift && peekOnShiftClick)
				|| (modifiers.isEmpty && peekOnExternalLinks && fromURL != nil
					&& store.tabs[id: tabID].map { $0.kind == .favorite || $0.kind == .pinned } == true
					&& DomainClassifier.shouldPeekExternalNavigation(from: fromURL!, to: toURL))
		)
		if shouldPeek {
			presentPeek(url: toURL, profileID: store.tabs[id: tabID]?.profileID ?? store.activeProfile?.id ?? UUID(), sourceTabID: tabID, originScreenPoint: NSEvent.mouseLocation)
			return true
		}
		return false
	}

	// MARK: - Actions & Menu Validation

	override func cancelOperation(_: Any?) {
		if isCommandPaletteVisible {
			cancelCommandPalette()
		} else if tabSwitcher.isSessionActive {
			tabSwitcher.cancel()
		} else if let peek = activePeek {
			if !peek.pageOverlay.findBar.dismiss() {
				peek.requestDismiss()
			}
		} else if !sidebarController.handleEscape() {
			pageOverlay.findBar.dismiss()
		}
	}

	@objc func selectSpaceByTag(_ sender: Any?) {
		if let item = sender as? NSMenuItem {
			sidebarController.transitionToSpace(at: item.tag)
		}
	}

	@objc func performMainAction(_ sender: Any?) {
		if let action = MainAction(sender: sender) {
			handleMainAction(action)
		}
	}

	func handleMainAction(_ action: MainAction) {
		switch action {
			case .newTab: presentCommandPalette(mode: .newTab)
			case .closeTab:
				if let peek = activePeek {
					peek.requestDismiss()
				} else if let id = store.activeTab?.id {
					closeTab(id, forceDelete: false)
				} else {
					window?.performClose(nil)
				}
			case .commandPalette: presentCommandPalette(mode: .command)
			case .reopenClosedTab: sidebarController.undoLastClose()
			case .toggleSidebar:
				sidebarController.dismissTransientUI()
				let canAnimate = activePeek == nil && activeWebView?.isInFullscreenSession != true
				sidebarLayout.toggle(canAnimate: canAnimate)
			case .togglePinnedCollapsed: sidebarController.togglePinnedTabsCollapsed()
			case .newSpace where !isPrivate: sidebarController.presentNewSpace()
			case .nextSpace where !isPrivate: sidebarController.transitionToAdjacentSpace(delta: 1)
			case .previousSpace where !isPrivate: sidebarController.transitionToAdjacentSpace(delta: -1)
			case .newFolder: sidebarController.promptNewFolder()
			case .togglePin where !isPrivate:
				if let tab = store.activeTab {
					store.setTabKind(tab.id, kind: tab.kind == .pinned ? .today : .pinned)
				}
			case .toggleFavorite where !isPrivate:
				if let tab = store.activeTab {
					store.setTabKind(tab.id, kind: tab.kind == .favorite ? .today : .favorite)
				}
			case .toggleMute:
				if let peek = activePeek {
					peek.webView.isAudioMuted.toggle()
				} else if let id = store.activeTabID {
					toggleMute(id)
				}
			case .nextTab: store.selectAdjacentTab(delta: 1)
			case .previousTab: store.selectAdjacentTab(delta: -1)
			case .revealTab:
				guard let id = store.activeTabID else { return }
				if sidebarLayout.isSidebarCollapsed {
					handleMainAction(.toggleSidebar)
				}
				sidebarController.revealTabInSidebar(id)
			case .clearToday:
				sidebarController.clearTodayTabs()
			case .resetSpaceTabs where !isPrivate:
				guard let spaceID = store.activeSpaceID else { return }
				let pinned = store.tabs.elements.filter { $0.spaceID == spaceID && $0.kind == .pinned }
				if let active = pinned.first(where: { $0.id == store.activeTabID }) {
					resetPinnedURL(active.id)
				}
				let backgroundIDs = pinned.filter { $0.id != store.activeTabID }.map(\.id)
				store.guardUnload(of: backgroundIDs, partial: true) { [weak self] allowed in
					guard let self else { return }
					for id in backgroundIDs where allowed.contains(id) {
						if let tab = self.store.tabs[id: id], let pinnedStr = tab.pinnedURL, pinnedStr != tab.url, let url = URL(string: pinnedStr) {
							self.store.recordNavigation(tabID: id, url: url, title: nil, recordHistory: false)
						}
						self.detachLiveTab(id)
						self.store.setSleepState(.hibernated, for: id)
					}
				}
			case .sleepTab:
				guard let id = store.activeTabID else { return }
				store.guardUnload(of: [id]) { [weak self] _ in
					guard let self else { return }
					self.clearAutoPiP(ifMatching: id)
					self.store.setSleepState(.hibernated, for: id, deactivateIfActive: true)
					Task { [weak self] in
						await self?.pool.captureSnapshot(for: id)
						await self?.pool.hibernateTab(id)
					}
				}
			case .toggleAdblock:
				guard let host = activePageURL?.normalizedHost, let profileID = activeTargetProfileID else { return }
				_ = store.toggleAdblock(for: host, profileID: profileID)
				for d in allWebDelegates where d.profileID == profileID && d.webView.url?.normalizedHost == host {
					d.syncContentRuleLists(for: host, force: true)
				}
				activeTargetWebView?.reload()
			case .updateAdblock:
				Task { [weak self] in await self?.adblockManager.refreshAllEnabled(force: true) }
			default: break
		}
	}

	override func handlePageAction(_ action: PageAction, sender: Any?) {
		switch action {
			case .focusAddress: presentCommandPalette(mode: .openLocation)
			case .expandToTab: activePeek?.expandToTab()
			case .togglePiP:
				if let peek = activePeek {
					peek.webView.togglePictureInPicture()
				} else if let id = store.activeTabID {
					togglePiP(id)
				}
			default: super.handlePageAction(action, sender: sender)
		}
	}

	override func validatePageAction(_ action: PageAction) -> Bool {
		switch action {
			case .focusAddress: true
			case .expandToTab: activePeek != nil
			default: super.validatePageAction(action)
		}
	}

	override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
		if menuItem.action == #selector(selectSpaceByTag(_:)) {
			return !isPrivate && (0..<store.spaces.count).contains(menuItem.tag)
		}
		guard menuItem.action == MainAction.selector, let action = MainAction(sender: menuItem) else {
			return super.validateMenuItem(menuItem)
		}
		switch action {
			case .reopenClosedTab: return store.hasClosedTabsToUndo
			case .sleepTab: return !isPrivate && store.activeTab != nil
			case .toggleMute: return activeTargetWebView != nil
			case .toggleSidebar:
				menuItem.title = sidebarLayout.isSidebarCollapsed ? "Show Sidebar" : "Hide Sidebar"
				return true
			case .togglePinnedCollapsed:
				menuItem.title = store.activeSpace?.isPinnedExpanded == false ? "Expand Pinned Tabs" : "Collapse Pinned Tabs"
				return !isPrivate && store.activeSpace != nil
			case .newSpace, .newFolder: return !isPrivate
			case .resetSpaceTabs: return !isPrivate && !sidebarController.isCreatingSpace && store.activeSpace != nil
			case .nextSpace: return !isPrivate && (sidebarController.isCreatingSpace ? sidebarController.canStepFromNewSpace(delta: 1) : store.adjacentSpace(delta: 1) != nil)
			case .previousSpace: return !isPrivate && (sidebarController.isCreatingSpace || store.adjacentSpace(delta: -1) != nil)
			case .togglePin:
				menuItem.title = store.activeTab?.kind == .pinned ? "Unpin Tab" : "Pin Tab"
				return !isPrivate && store.activeTab != nil
			case .nextTab, .previousTab: return store.activeSpaceID.map { store.orderedNavigableTabs(in: $0).count > 1 } ?? false
			case .revealTab: return store.activeTab != nil
			case .clearToday: return store.activeSpaceID.map { !store.todayTabs(in: $0).isEmpty } ?? false
			case .toggleFavorite: return !isPrivate && store.activeTab != nil
			case .toggleAdblock: return adblockManager.hasEnabledFilters && activePageURL?.normalizedHost != nil
			case .updateAdblock: return !isPrivate
			case .closeTab: return hasOpenTab
			case .newTab, .commandPalette: return true
		}
	}
}
