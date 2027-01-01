import AppKit
import WebKit

@MainActor
struct WebViewHandoff {
	let webView: MosaicWebView?
	let url: URL
	let title: String?
	let sourceProfileID: UUID
	let targetSpaceID: UUID?
}

@MainActor
class BrowserWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
	enum SiteDataScope { case cookies, cache }

	private static let cacheWebsiteDataTypes: Set<String> = [
		WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache,
		WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeServiceWorkerRegistrations,
	]

	let backgroundView = SpaceTintBackgroundView()
	let viewportView = ConcentricViewportView()
	let pageOverlay = PageOverlayView()

	static var currentKey: BrowserWindowController? {
		(NSApp.keyWindow?.windowController ?? NSApp.keyWindow?.parent?.windowController) as? BrowserWindowController
	}
	private var _commandPalette: CommandPaletteController?
	private(set) var toastView: ToastView?
	private var trafficLightAppearance: NSAppearance?
	private(set) var isConfirmingClose = false

	var commandPalette: CommandPaletteController {
		if let existing = _commandPalette {
			return existing
		}
		let palette = CommandPaletteController()
		palette.onSelect = { [weak self] kind, openInNewTab in self?.handlePaletteSelection(kind, openInNewTab: openInNewTab) }
		palette.onPreconnect = { [weak self] origin in
			guard let self, self.activeTargetStore?.isPrivate != true, let profileID = self.activeTargetProfileID else { return }
			self.paletteRuntime?.preconnect(to: origin, using: self.preconnectTargetWebView, profileID: profileID)
		}
		palette.onCancel = { [weak self] in self?.handlePaletteCancel() }
		_commandPalette = palette
		return palette
	}

	override init(window: NSWindow?) {
		super.init(window: window)
		window?.contentView = backgroundView
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	var activeTargetWebView: MosaicWebView? {
		nil
	}

	var isPrivate: Bool {
		activeTargetWebView?.isPrivateDataStore ?? false
	}

	var preconnectTargetWebView: MosaicWebView? {
		activeTargetWebView
	}

	var paletteRuntime: MosaicEngineRuntime? {
		nil
	}

	var activePageOverlay: PageOverlayView {
		pageOverlay
	}

	var activeTargetStore: BrowserStore? {
		nil
	}

	var activeTargetProfileID: UUID? {
		nil
	}

	var persistentProfileID: UUID? {
		activeTargetProfileID
	}

	var activePageURL: URL? {
		activeTargetWebView?.displayedURL
	}

	var closeConfirmationDelegates: [MosaicWebViewDelegate] {
		[]
	}

	func makeCloseConfirmation(for _: NSWindow) -> (@MainActor () async -> Bool)? {
		let delegates = closeConfirmationDelegates.filter { !$0.canSkipBeforeUnloadCheck }
		guard !delegates.isEmpty else { return nil }
		return { await MosaicWebViewDelegate.confirmAllUnload(of: delegates) }
	}

	func windowShouldClose(_ sender: NSWindow) -> Bool {
		guard !isConfirmingClose else { return false }
		guard let confirm = makeCloseConfirmation(for: sender) else { return true }
		isConfirmingClose = true
		Task { @MainActor [weak self, weak sender] in
			defer { self?.isConfirmingClose = false }
			guard let sender, await confirm(), self != nil else { return }
			sender.close()
		}
		return false
	}

	@discardableResult
	func showToast(_ title: String, shareURL: URL? = nil, dwell: Duration? = ToastView.dwellDuration) -> UUID {
		showToast([.text(title)], shareURL: shareURL, dwell: dwell)
	}

	@discardableResult
	func showToast(_ segments: [ToastSegment], shareURL: URL? = nil, dwell: Duration? = ToastView.dwellDuration) -> UUID {
		let view = toastView ?? {
			let toast = ToastView()
			backgroundView.addSubview(toast)
			toast.snp.makeConstraints { $0.top.trailing.equalToSuperview().inset(14) }
			toastView = toast
			return toast
		}()
		return view.show(segments, shareURL: shareURL, dwell: dwell)
	}

	func dismissToast(animated: Bool = false, token: UUID? = nil) {
		toastView?.dismiss(animated: animated, token: token)
	}

	var isCommandPaletteVisible: Bool {
		_commandPalette?.isVisible ?? false
	}

	func dismissCommandPalette(restoreFocus: Bool = true) {
		_commandPalette?.dismiss(restoreFocus: restoreFocus)
	}

	func cancelCommandPalette() {
		_commandPalette?.handleKeyCommand(#selector(NSResponder.cancelOperation(_:)))
	}

	func navigatePaletteURL(_: URL, openInNewTab _: Bool) {}
	func openExternalAppURL(_ url: URL) {
		commandPalette.externalAppOpener.open(url)
	}

	func activatePaletteTab(_ tabID: UUID) {
		activeTargetStore?.selectTab(tabID)
	}

	func handlePaletteCancel() {}
	func didHandlePaletteSelection() {}

	private func handlePaletteSelection(_ kind: PaletteItemKind, openInNewTab: Bool) {
		switch kind {
			case let .openURL(url), let .search(_, url):
				navigatePaletteURL(url, openInNewTab: openInNewTab)
			case let .openExternalApp(url):
				openExternalAppURL(url)
			case let .reloadCurrentTab(url):
				if let webView = activeTargetWebView {
					webView.reload()
				} else {
					navigatePaletteURL(url, openInNewTab: false)
				}
			case let .switchToTab(tabID):
				activatePaletteTab(tabID)
			case let .command(cmd):
				NSApp.sendAction(cmd.selector, to: nil, from: cmd.probeItem())
		}
		didHandlePaletteSelection()
	}

	func applyWindowTheme(_ palette: SpacePalette, animatedDuration: CFTimeInterval = 0) {
		backgroundView.applyTheme(palette, animatedDuration: animatedDuration)
		CATransaction.withoutAnimation {
			viewportView.applyChrome(borderColor: palette.hairline.cgColor, isDark: palette.isDark)
		}
		if activeTargetWebView == nil {
			viewportView.setBackgroundColor(palette.emptyViewportFill.cgColor, animatedDuration: animatedDuration)
		}
		pageOverlay.applyPalette(palette, animatedDuration: animatedDuration)
		trafficLightAppearance = palette.appearance
		syncTrafficLightAppearance()
	}

	private func syncTrafficLightAppearance() {
		guard let window else { return }
		let appearance = window.hostsTrafficLights ? trafficLightAppearance : nil
		window.trafficLightButtons.forEach { $0.appearance = appearance }
	}

	func fullScreenStateDidChange() {
		syncTrafficLightAppearance()
		backgroundView.needsLayout = true
	}

	private func updateFullScreenTransition(entering: Bool) {
		(window as? MosaicWindow)?.isEnteringFullScreen = entering
		fullScreenStateDidChange()
	}

	func windowWillEnterFullScreen(_: Notification) { updateFullScreenTransition(entering: true) }
	func windowDidEnterFullScreen(_: Notification) { (window as? MosaicWindow)?.isEnteringFullScreen = false }
	func windowDidFailToEnterFullScreen(_: NSWindow) { updateFullScreenTransition(entering: false) }
	func windowDidExitFullScreen(_: Notification) { updateFullScreenTransition(entering: false) }

	func copyURL(_ url: URL, toast: String = "Copied Link", sanitize: Bool = true) {
		let output = NSPasteboard.copyURL(url, sanitize: sanitize)
		showToast(toast, shareURL: output.isHTTPOrHTTPS ? output : nil)
	}

	func clearSiteData(_ scope: SiteDataScope, in webView: MosaicWebView?) {
		guard let webView else { return }
		let types: Set<String> = scope == .cookies ? [WKWebsiteDataTypeCookies] : Self.cacheWebsiteDataTypes
		let host = webView.displayedURL?.normalizedHost ?? ""
		let dataStore = webView.configuration.websiteDataStore
		let runtime = paletteRuntime
		Task { @MainActor [weak webView] in
			let matching = await dataStore.dataRecords(ofTypes: types).filter {
				let name = $0.displayName.lowercased()
				return !name.isEmpty && !host.isEmpty && (host == name || host.hasSuffix(".\(name)") || name.hasSuffix(".\(host)"))
			}
			if !matching.isEmpty {
				await dataStore.removeData(ofTypes: types, for: matching)
			}
			if scope == .cache {
				runtime?.clearWebProcessCache()
			}
			webView?.reloadFromOrigin()
		}
	}

	private func savePageAs() {
		activeTargetWebView?.savePageAs(in: window)
	}

	private func printPage() {
		activeTargetWebView?.printPage(in: window)
	}

	private func adjustZoom(delta: Double?) {
		guard let webView = activeTargetWebView else { return }
		webView.pageZoom = delta.map { max(0.5, min(3.0, webView.pageZoom + $0)) } ?? 1.0
		if let host = webView.url?.normalizedHost, let profileID = activeTargetProfileID {
			activeTargetStore?.setPageZoom(webView.pageZoom, for: host, profileID: profileID)
		}
	}

	@objc func performPageAction(_ sender: Any?) {
		guard let action = PageAction(sender: sender) else { return }
		handlePageAction(action, sender: sender)
	}

	override func cancelOperation(_: Any?) {
		activePageOverlay.findBar.dismiss()
	}

	func handlePageAction(_ action: PageAction, sender _: Any?) {
		switch action {
			case .reload: activeTargetWebView?.reload()
			case .hardReload: activeTargetWebView?.reloadFromOrigin()
			case .stopLoading: activeTargetWebView?.stopLoading()
			case .clearCookies: clearSiteData(.cookies, in: activeTargetWebView)
			case .clearCache: clearSiteData(.cache, in: activeTargetWebView)
			case .savePageAs: savePageAs()
			case .printPage: printPage()
			case .goBack: activeTargetWebView?.goBack()
			case .goForward: activeTargetWebView?.goForward()
			case .findInPage:
				dismissCommandPalette(restoreFocus: false)
				activePageOverlay.findBar.present()
			case .findNext: activePageOverlay.findBar.findNext()
			case .findPrevious: activePageOverlay.findBar.findPrevious()
			case .zoomIn: adjustZoom(delta: 0.1)
			case .zoomOut: adjustZoom(delta: -0.1)
			case .resetZoom: adjustZoom(delta: nil)
			case .viewSource: activeTargetWebView?.showPageSource()
			case .toggleInspector: activeTargetWebView?.toggleInspector()
			case .inspectElements: activeTargetWebView?.inspectElements()
			case .showJSConsole: activeTargetWebView?.showJavaScriptConsole()
			case .showNetworkInspector: activeTargetWebView?.showNetworkInspector()
			case .togglePiP: activeTargetWebView?.togglePictureInPicture()
			case .copyURL:
				guard let url = activePageURL else { return }
				copyURL(url, toast: "Copied Current URL")
			case .translatePage:
				activeTargetWebView?.translation.toggleFromMenu()
			case .focusAddress, .expandToTab: break
		}
	}

	func validatePageAction(_ action: PageAction) -> Bool {
		let webView = activeTargetWebView
		return switch action {
			case .reload, .hardReload, .clearCookies, .clearCache, .savePageAs, .printPage,
			     .zoomIn, .zoomOut, .viewSource, .toggleInspector, .inspectElements, .showJSConsole,
			     .showNetworkInspector, .togglePiP:
				webView != nil
			case .stopLoading: webView?.isLoading == true
			case .resetZoom: webView.map { abs($0.pageZoom - 1.0) > 0.001 } ?? false
			case .goBack: webView?.canGoBack == true
			case .goForward: webView?.canGoForward == true
			case .findInPage: activePageOverlay.findBar.canFind
			case .findNext, .findPrevious: activePageOverlay.findBar.hasActiveSearch
			case .copyURL: activePageURL != nil
			case .translatePage: webView?.url?.isHTTPOrHTTPS == true && webView?.pageError == nil
			case .focusAddress, .expandToTab: false
		}
	}

	func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
		if menuItem.action == PageAction.selector, let action = PageAction(sender: menuItem) {
			if action == .translatePage {
				menuItem.title = activeTargetWebView?.translation.state.contextMenuTitle ?? "Translate Page"
			}
			return validatePageAction(action)
		}
		return true
	}
}
