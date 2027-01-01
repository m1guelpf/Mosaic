import os
import AppKit
import WebKit
import WebKitSPI
import Foundation
import SecurityInterface

struct WebTabCrashReloadLimiter: Sendable {
	let maxReloads: Int
	let windowSeconds: TimeInterval
	private var reloadTimestamps: [Date] = []

	init(maxReloads: Int = 2, windowSeconds: TimeInterval = 15) {
		self.maxReloads = maxReloads
		self.windowSeconds = windowSeconds
	}

	mutating func shouldAutoReload(at now: Date = .now) -> Bool {
		let cutoff = now.addingTimeInterval(-windowSeconds)
		reloadTimestamps.removeAll { $0 < cutoff }
		guard reloadTimestamps.count < maxReloads else { return false }
		reloadTimestamps.append(now)
		return true
	}
}

struct ExternalAppOpener: Sendable {
	var resolveAppName: @MainActor @Sendable (URL) -> String?
	var open: @MainActor @Sendable (URL) -> Void

	@MainActor
	static func isExternalAppURL(_ url: URL) -> Bool {
		guard let scheme = url.scheme?.lowercased(), url.isExternalAppScheme else { return false }
		return !WKWebView.handlesURLScheme(scheme)
	}

	static let live = Self(
		resolveAppName: { url in
			guard isExternalAppURL(url), let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) else { return nil }
			let bundle = Bundle(url: appURL)
			if let selfID = Bundle.main.bundleIdentifier, bundle?.bundleIdentifier == selfID {
				return nil
			}
			return (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)?.nonEmptyTrimmed
				?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)?.nonEmptyTrimmed
				?? appURL.deletingPathExtension().lastPathComponent
		},
		open: { NSWorkspace.shared.open($0) }
	)
}

enum PageDialogKind: String, Sendable {
	case alert, confirm, prompt, beforeunload
}

struct PageDialogRequest: Sendable, Equatable {
	let kind: PageDialogKind
	let message: String
	let defaultText: String?

	init(kind: PageDialogKind, message: String, defaultText: String? = nil) {
		self.kind = kind
		self.message = message
		self.defaultText = defaultText
	}
}

struct PageDialogResponse: Sendable, Equatable {
	let accepted: Bool
	let text: String?
}

/// Shared `WKNavigationDelegate` + `WKUIDelegate` base for Tabs, Peek, Mosaic Lite, and Popups.
/// Provides downloads, per-site adblock sync, saved page zoom, link-hover preconnect, crash recovery,
/// JS dialogs, file pickers, site permissions, pointer lock, and `window.close()`/`window.open()`.
@MainActor
class MosaicWebViewDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
	private static let logger = Logger(subsystem: "build.miguel.Mosaic", category: "WebEngine")
	private static var nextAuthRequestID = 1
	private static let authSchemes: [String: String] = [
		NSURLAuthenticationMethodHTTPBasic: "basic",
		NSURLAuthenticationMethodHTTPDigest: "digest",
		NSURLAuthenticationMethodNTLM: "ntlm",
		NSURLAuthenticationMethodNegotiate: "negotiate",
	]

	let profileID: UUID
	let isPrivate: Bool
	let ownerTabID: UUID?
	let webView: MosaicWebView
	let runtime: MosaicEngineRuntime
	weak var store: BrowserStore?

	var openBlankInSameView = false
	var forceDownloadOnNavigationCount = 0
	var onOpenURLInNewTab: (@MainActor (URL, Bool) -> Void)?
	var onCommitOrFail: (@MainActor @Sendable () -> Void)?
	var onCloseRequested: (@MainActor () -> Void)?
	var onCreateChildWebView: ((Int, URL, WKWebViewConfiguration, WKWindowFeatures) -> MosaicWebView?)?
	var onPrepareForDialog: (@MainActor () -> Void)?
	var onInterceptDialog: (@MainActor (PageDialogRequest) async -> PageDialogResponse?)?
	var onInterceptOpenPanel: (@MainActor (WKOpenPanelParameters) -> [URL]?)?
	var isHandedOffToUser: (@MainActor () -> Bool)?
	var beforeUnloadPrompter: (@MainActor (String?) async -> Bool)?
	var permissionPrompter: (@MainActor (String, String, [String]) async -> NSApplication.ModalResponse)?
	var externalAppOpener: ExternalAppOpener = .live
	var contextMenuWillPresent: (@MainActor (NSMenu) -> Bool)?
	var pendingContextMenuSaveAsUntil: ContinuousClock.Instant?
	var onProcessResponsivenessChanged: (@MainActor (Bool) -> Void)?

	private static let emptyDocumentCheckScript = """
	(() => {
		const b = document.body;
		if (!b) return true;
		if ((b.innerText || b.textContent || '').trim().length > 0) return false;
		return b.querySelector('img,svg,canvas,iframe,video,object,embed') == null;
	})()
	"""

	private struct PendingClose {
		let interactive: Bool
		var continuation: CheckedContinuation<Bool, Never>?
		var receivedClose = false
		var declined = false
		var timeout: Task<Void, Never>?

		var canPrompt: Bool {
			interactive && continuation != nil && !declined
		}

		mutating func answer(_ allowed: Bool) {
			continuation?.resume(returning: allowed && !declined)
			continuation = nil
		}
	}

	private var crashReloadLimiter = WebTabCrashReloadLimiter()
	private var hoverPreconnectTask: Task<Void, Never>?
	private var pendingPreconnectOrigin: URL?
	private var pendingClose: PendingClose?
	private var isShowingBeforeUnloadPrompt = false
	private var isShowingExternalAppPrompt = false
	private(set) var isProcessResponsive = true
	private var activeNavigation: WKNavigation?
	private var pendingHTTPExpectedLength: Int64?
	private var pendingServerTrust: (host: String, trust: SecTrust)?
	private var committedEmptyErrors: [ObjectIdentifier: Int] = [:]
	private var contentBlockersBypassedHost: String?
	private var isAutoReloadingAfterTermination = false
	private(set) var pendingRevealReload: PageBanner.ReloadReason?
	private var unresponsiveTask: Task<Void, Never>?
	private var unresponsiveSince: SuspendingClock.Instant?
	private var trustEvaluationTask: Task<Void, Never>?
	private let navPerf: NavigationPerfTracker

	var hasPendingRevealReload: Bool {
		pendingRevealReload != nil
	}

	private var isAgentTab: Bool {
		ownerTabID.flatMap { store?.tabs[id: $0]?.kind } == .agent
	}

	var suppressesBeforeUnload: Bool {
		isAgentTab
	}

	var canClosePage: Bool {
		onCloseRequested != nil
	}

	var shouldRecordHistoryForCurrentCommit: Bool {
		(webView.lastMainFrameHTTPStatus ?? 200) < 400 && webView.pageError == nil
	}

	var canSkipBeforeUnloadCheck: Bool {
		suppressesBeforeUnload || webView.isClosedPage || !webView.hasCommittedNavigation || !isProcessResponsive
	}

	init(
		webView: MosaicWebView,
		profileID: UUID,
		isPrivate: Bool,
		ownerTabID: UUID? = nil,
		store: BrowserStore? = nil,
		runtime: MosaicEngineRuntime,
		initialHost: String? = nil,
		surface: WebSurface = .tab
	) {
		self.webView = webView
		self.profileID = profileID
		self.isPrivate = isPrivate
		self.ownerTabID = ownerTabID
		self.store = store
		self.runtime = runtime
		navPerf = NavigationPerfTracker(surface: surface, isPrivate: isPrivate)
		super.init()
		webView.navigationDelegate = self
		webView.uiDelegate = self
		syncContentRuleLists(for: initialHost)
	}

	func hostWindow() -> NSWindow? {
		webView.window
	}

	func prepareForDialog() {
		onPrepareForDialog?()
	}

	func confirmBeforeUnload(interactive: Bool = true) async -> Bool {
		guard !canSkipBeforeUnloadCheck else { return true }
		guard pendingClose == nil, !isShowingBeforeUnloadPrompt else { return false }

		var result = webView.tryClosePage()
		if result == .suspended {
			guard await webView.resumePage(), !canSkipBeforeUnloadCheck else { return true }
			guard pendingClose == nil, !isShowingBeforeUnloadPrompt else { return false }
			result = webView.tryClosePage()
		}
		guard result == .pending else { return true }

		return await withCheckedContinuation { continuation in
			pendingClose = PendingClose(interactive: interactive, continuation: continuation)
			waitForCloseReply()
		}
	}

	static func confirmAllUnload(of delegates: [MosaicWebViewDelegate]) async -> Bool {
		var seen: Set<ObjectIdentifier> = []
		for delegate in delegates where seen.insert(ObjectIdentifier(delegate)).inserted {
			guard await delegate.confirmBeforeUnload() else { return false }
		}
		return true
	}

	// WebKit can request closure before it asks for confirmation.
	// Wait for the page to process the request and any reply to the prompt.
	private func waitForCloseReply() {
		let timeout = Task { @MainActor [weak self] in
			try? await Task.sleep(for: .milliseconds(1500))
			guard !Task.isCancelled else { return }
			// Keep the request until the page replies. A late prompt must stay silent.
			self?.pendingClose?.answer(false)
		}
		pendingClose?.timeout = timeout
		webView.evaluateJavaScript("0", in: nil, in: .defaultClient) { [weak self] result in
			guard let self, let close = self.pendingClose, close.timeout == timeout else { return }
			let pageReplied = (try? result.get()) != nil
			self.finishClose(allowed: close.receivedClose && pageReplied)
		}
	}

	private func finishClose(allowed: Bool) {
		pendingClose?.timeout?.cancel()
		pendingClose?.answer(allowed)
		pendingClose = nil
	}

	private func presentBeforeUnloadPrompt(host: String?) async -> Bool {
		if pendingClose?.canPrompt == false { return false }
		let request = PageDialogRequest(kind: .beforeunload, message: "Leave site? Changes you made may not be saved.")
		if let intercepted = await onInterceptDialog?(request) {
			return intercepted.accepted
		}
		prepareForDialog()
		if let beforeUnloadPrompter {
			return await beforeUnloadPrompter(host)
		}
		return await NSAlert.confirm(
			title: host.map { "Leave “\($0)”?" } ?? "Leave this page?",
			message: "Changes you made may not be saved.",
			style: .warning,
			buttons: ["Leave", "Stay"],
			in: hostWindow()
		)
	}

	func openURLInNewTab(_ url: URL, inBackground: Bool = true) {
		if let onOpenURLInNewTab {
			onOpenURLInNewTab(url, inBackground); return
		}
		webView.loadNavigableURL(url)
	}

	func syncContentRuleLists(for host: String? = nil, force: Bool = false) {
		if webView.extensionBaseURL != nil || webView.url?.isWebExtension == true {
			return
		}
		let resolvedHost = host ?? webView.url?.host(percentEncoded: false) ?? ""
		let shouldBlock: Bool =
			if runtime.contentRuleLists.isEmpty {
				false
			} else if let bypassed = contentBlockersBypassedHost, !bypassed.isEmpty, resolvedHost.caseInsensitiveCompare(bypassed) == .orderedSame {
				false
			} else if resolvedHost.isEmpty {
				true
			} else {
				store?.isAdblockEnabled(for: resolvedHost, profileID: profileID) ?? true
			}
		let generation = runtime.contentRuleGeneration
		if !force, let prev = webView.appliedContentRuleState, prev.enabled == shouldBlock, prev.generation == generation {
			return
		}
		webView.appliedContentRuleState = (shouldBlock, generation)
		webView.applyContentRuleLists(runtime.contentRuleLists, enabled: shouldBlock)
	}

	func detach(closing: Bool) {
		finishClose(allowed: true)
		hoverPreconnectTask?.cancel()
		hoverPreconnectTask = nil
		navPerf.reset()
		cancelTrustEvaluation()
		pendingPreconnectOrigin = nil
		clearUnresponsiveState()
		webView.overlayState.clearBanner(.pointerLocked)
		pendingRevealReload = nil
		runtime.unwatchNetworkRecovery(for: webView)
		pendingServerTrust = nil
		if webView.navigationDelegate === self {
			webView.navigationDelegate = nil
		}
		if webView.uiDelegate === self {
			webView.uiDelegate = nil
		}
		if closing {
			if !webView.isInFullscreenSession {
				webView.removeFromSuperview()
			}
			runtime.closeWebView(webView)
		}
	}

	// MARK: - Overlay Actions

	func performErrorAction(_ action: PageError.Action) {
		switch action {
			case .reload:
				webView.reload()
			case .reloadWithoutContentBlockers:
				if let host = webView.displayedURL?.host(percentEncoded: false), !host.isEmpty {
					contentBlockersBypassedHost = host.lowercased()
					syncContentRuleLists(for: host, force: true)
				}
				webView.reload()
			case .goBack:
				webView.goBack()
			case .closePage:
				onCloseRequested?()
			case .openDateAndTime:
				if let url = URL(string: "x-apple.systempreferences:com.apple.Date-Time-Settings.extension") {
					NSWorkspace.shared.open(url)
				}
			case .viewCertificate:
				guard let trust = webView.pageError?.certificateTrust,
				      let url = webView.displayedURL,
				      let window = hostWindow() else { return }
				SFCertificatePanel.presentCertificate(trust: trust, host: url.host(percentEncoded: false) ?? url.absoluteString, in: window)
			case .visitUnsafeWebsite:
				guard let cert = webView.pageError?.certificate,
				      cert.canBypass,
				      let leafSHA256 = cert.trust?.leafSHA256,
				      let host = webView.displayedURL?.host(percentEncoded: false), !host.isEmpty else { return }
				Task { @MainActor [weak self] in
					guard let self else { return }
					let confirmed = await NSAlert.confirm(
						title: "Are you sure you want to visit this website on a connection that is not private?",
						style: .warning,
						buttons: ["Visit Website", "Cancel"],
						in: self.hostWindow()
					)
					guard confirmed else { return }
					self.runtime.allowCertificateException(profileID: self.profileID, host: host, leafSHA256: leafSHA256)
					self.webView.reload()
				}
		}
	}

	func snoozeUnresponsiveBanner() {
		webView.overlayState.banner = nil
		scheduleUnresponsiveBanner(after: .seconds(15))
	}

	func exitUnresponsivePage() {
		clearUnresponsiveState()
		if !webView.terminateWebProcess() {
			let failedURL = webView.displayedURL ?? webView.pendingMainFrameURL ?? URL(string: "about:blank")!
			setError(.repeatedCrash(url: failedURL))
		}
	}

	func handleRevealedInWindow() {
		guard let reason = pendingRevealReload else { return }
		pendingRevealReload = nil
		reloadAfterTermination(reason: reason)
	}

	func preserveTerminationBannerOnNextNavigation(reason: PageBanner.ReloadReason) {
		isAutoReloadingAfterTermination = true
		webView.overlayState.banner = .reloaded(reason)
	}

	func resumeOrReload() async {
		var span = PerformanceMonitor.shared.begin("tab.resume")
		let resumed = await webView.resumePage()
		guard webView.navigationDelegate === self, !webView.isClosedPage else { return }
		var didReload = false
		if let reason = pendingRevealReload {
			pendingRevealReload = nil
			if webView.webProcessPID > 0 { reloadAfterTermination(reason: reason); didReload = true }
		} else if !resumed, webView.webProcessPID > 0 {
			webView.reload(); didReload = true
		} else if resumed {
			webView.allowMediaIfReady()
			webView.find.resumePendingSearch()
			if !isPrivate, let host = webView.url.flatMap(WebNotificationManager.eligibleHost(for:)) {
				runtime.notificationManager?.syncPermission(for: host, profileID: profileID, on: webView, live: true)
			}
		}
		span.finish { [
			"host": Perf.host(webView.displayedURL ?? webView.url, private: isPrivate),
			"ok": resumed,
			"reloaded": didReload,
		] }
	}

	private func reloadAfterTermination(reason: PageBanner.ReloadReason) {
		preserveTerminationBannerOnNextNavigation(reason: reason)
		if webView.reload() == nil {
			isAutoReloadingAfterTermination = false
			webView.overlayState.banner = nil
		}
	}

	private func cancelTrustEvaluation() {
		trustEvaluationTask?.cancel()
		trustEvaluationTask = nil
	}

	private func clearUnresponsiveState() {
		unresponsiveTask?.cancel()
		unresponsiveTask = nil
		unresponsiveSince = nil
		webView.overlayState.clearBanner(.unresponsive)
	}

	private func scheduleUnresponsiveBanner(after delay: Duration) {
		unresponsiveTask?.cancel()
		unresponsiveTask = Task { @MainActor [weak self] in
			try? await Task.sleep(for: delay)
			guard let self, !Task.isCancelled, self.webView.pageError == nil else { return }
			self.webView.overlayState.banner = .unresponsive
		}
	}

	private func showCommittedEmptyHTTP(status: Int) {
		let url = webView.url ?? webView.pendingMainFrameURL ?? URL(string: "about:blank")!
		setError(.http(status, url: url, isProvisional: false))
		if let item = webView.backForwardList.currentItem {
			if committedEmptyErrors.count >= 32 {
				committedEmptyErrors.removeAll(keepingCapacity: true)
			}
			committedEmptyErrors[ObjectIdentifier(item)] = status
		}
	}

	private func setError(_ error: PageError) {
		webView.translation.reset()
		webView.pageError = error
		webView.overlayState.clearBanner(.unresponsive)
		if error.isRetryableOnNetworkRestore {
			runtime.watchNetworkRecovery(for: webView)
		} else {
			runtime.unwatchNetworkRecovery(for: webView)
		}
	}

	private func isCurrentNavigation(_ navigation: WKNavigation?) -> Bool {
		activeNavigation == nil || navigation == nil || navigation === activeNavigation
	}

	private func handleNavigationFailure(_ navigation: WKNavigation?, error: any Error, isProvisional: Bool) {
		guard isCurrentNavigation(navigation) else { return }
		cancelTrustEvaluation()
		let info = MosaicNavigationErrorInfo(error: error)
		let failedURL = info.failingURL ?? webView.pendingMainFrameURL ?? webView.url
		navPerf.fail(url: failedURL, provisional: isProvisional, domain: info.domain, code: info.code)
		let matchedTrust: SecTrust? = info.copyPeerTrust() ?? {
			guard let pending = pendingServerTrust,
			      failedURL?.host(percentEncoded: false)?.lowercased() == pending.host else { return nil }
			return pending.trust
		}()
		pendingServerTrust = nil
		guard let failedURL else {
			if isProvisional {
				onCommitOrFail?()
			}
			return
		}

		let finish: @MainActor (CertTrust?) -> Void = { [weak self] evaluatedTrust in
			guard let self else { return }
			if let classified = PageError.classify(
				domain: info.domain,
				code: info.code,
				url: failedURL,
				isProvisional: isProvisional,
				streamErrorDomain: info.streamErrorDomain,
				streamErrorCode: info.streamErrorCode,
				trust: evaluatedTrust
			) {
				self.setError(classified)
			}
			if isProvisional {
				self.onCommitOrFail?()
			}
		}

		if let matchedTrust, PageError.isTLSError(domain: info.domain, code: info.code) {
			nonisolated(unsafe) let rawTrust = matchedTrust
			trustEvaluationTask = Task { @MainActor [weak self] in
				let evaluated = await CertTrust.evaluate(rawTrust)
				guard let self, !Task.isCancelled, self.isCurrentNavigation(navigation), !self.webView.isClosedPage else { return }
				self.trustEvaluationTask = nil
				finish(evaluated)
			}
			return
		}
		finish(nil)
	}

	// MARK: - WKNavigationDelegate

	func webView(_: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
		isProcessResponsive = true
		activeNavigation = navigation
		navPerf.startNavigation(pid: webView.webProcessPID)
		cancelTrustEvaluation()
		pendingHTTPExpectedLength = nil
		pendingServerTrust = nil
		pendingRevealReload = nil
		webView.lastMainFrameHTTPStatus = nil
		if webView.pageError?.isRetryableOnNetworkRestore == true {
			runtime.unwatchNetworkRecovery(for: webView)
		}
		webView.pageError = nil
		clearUnresponsiveState()
		if isAutoReloadingAfterTermination {
			isAutoReloadingAfterTermination = false
		} else {
			webView.overlayState.banner = nil
		}
	}

	func webView(_ webView: WKWebView, didCommit _: WKNavigation!) {
		navPerf.didCommit()
		self.webView.find.invalidateSearch()
		cancelTrustEvaluation()
		pendingServerTrust = nil
		self.webView.hasCommittedNavigation = true
		if let host = webView.url?.host(percentEncoded: false),
		   let zoom = store?.pageZoom(for: host, profileID: profileID)
		{
			webView.pageZoom = zoom
		}
		if let expectedLength = pendingHTTPExpectedLength, let status = self.webView.lastMainFrameHTTPStatus {
			if expectedLength == 0 {
				showCommittedEmptyHTTP(status: status)
			}
		} else if self.webView.lastMainFrameHTTPStatus == nil,
		          let item = webView.backForwardList.currentItem,
		          let cachedStatus = committedEmptyErrors[ObjectIdentifier(item)]
		{
			self.webView.lastMainFrameHTTPStatus = cachedStatus
			setError(.http(cachedStatus, url: webView.url ?? item.url, isProvisional: false))
		} else if let item = webView.backForwardList.currentItem {
			committedEmptyErrors.removeValue(forKey: ObjectIdentifier(item))
		}
		self.webView.translation.handleDidCommit(url: webView.url)
		onCommitOrFail?()
	}

	func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
		if isCurrentNavigation(navigation) {
			self.webView.find.resumePendingSearch()
			self.webView.translation.handleDidFinish()
			navPerf.finish(webView: webView, status: self.webView.lastMainFrameHTTPStatus)
		}
		guard isCurrentNavigation(navigation),
		      let expectedLength = pendingHTTPExpectedLength, expectedLength != 0,
		      let status = self.webView.lastMainFrameHTTPStatus else { return }
		Task { @MainActor [weak self, weak webView] in
			guard let self, let webView, self.isCurrentNavigation(navigation), webView.isInteractivePage else { return }
			let isEmpty = (try? await webView.evaluateJavaScript(Self.emptyDocumentCheckScript, in: nil, contentWorld: .defaultClient)) as? Bool ?? false
			guard isEmpty, self.isCurrentNavigation(navigation) else { return }
			self.showCommittedEmptyHTTP(status: status)
		}
	}

	func webView(_: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
		handleNavigationFailure(navigation, error: error, isProvisional: false)
	}

	func webView(_: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
		handleNavigationFailure(navigation, error: error, isProvisional: true)
	}

	func interceptExternalAppURL(_ action: WKNavigationAction) -> Bool {
		guard let url = action.request.url, ExternalAppOpener.isExternalAppURL(url) else { return false }
		guard !isAgentTab, !isShowingExternalAppPrompt, webView.window != nil,
		      let appName = externalAppOpener.resolveAppName(url) else { return true }
		let originHost = action.sourceFrame.securityOrigin.host.nonEmptyTrimmed
			?? webView.url?.host(percentEncoded: false)?.nonEmptyTrimmed
			?? webView.pendingMainFrameURL?.host(percentEncoded: false)?.nonEmptyTrimmed
		isShowingExternalAppPrompt = true
		Task { @MainActor [weak self] in
			guard let self else { return }
			defer { self.isShowingExternalAppPrompt = false }
			let title = originHost.map { "Allow “\($0)” to open “\(appName)”?" } ?? "Allow this page to open “\(appName)”?"
			let response = await self.promptPermission(title: title, buttons: ["Allow", "Cancel"])
			guard !self.webView.isClosedPage, response == .alertFirstButtonReturn else { return }
			self.externalAppOpener.open(url)
		}
		return true
	}

	func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
		if interceptExternalAppURL(navigationAction) {
			return .cancel
		}
		if navigationAction.shouldPerformDownload {
			return .download
		}
		if let onOpenURLInNewTab,
		   navigationAction.navigationType == .linkActivated,
		   navigationAction.modifierFlags.contains(.command),
		   let url = navigationAction.request.url
		{
			onOpenURLInNewTab(url, !navigationAction.modifierFlags.contains(.shift))
			return .cancel
		}
		if openBlankInSameView, navigationAction.targetFrame == nil, let url = navigationAction.request.url {
			webView.loadNavigableURL(url)
			return .cancel
		}
		let isMainFrame = navigationAction.targetFrame?.isMainFrame != false
		let url = navigationAction.request.url
		return await PerformanceMonitor.shared.measure("nav.policy", minMs: 15) {
			if isMainFrame {
				if let url {
					self.webView.pendingMainFrameURL = url
				}
				if let host = url?.host(percentEncoded: false) {
					if let bypassed = contentBlockersBypassedHost, host.caseInsensitiveCompare(bypassed) != .orderedSame {
						contentBlockersBypassedHost = nil
					}
					syncContentRuleLists(for: host)
				}
				if !isPrivate, let eligibleHost = url.flatMap(WebNotificationManager.eligibleHost(for:)) {
					runtime.notificationManager?.syncPermission(for: eligibleHost, profileID: profileID, on: self.webView)
				}
			}
			if let url, url.isHTTPOrHTTPS {
				await runtime.extensionManager?.ensureExtensionsLoaded(for: url, profileID: profileID, isPrivate: isPrivate)
			}
			return .allow
		} fields: { _ in
			["host": Perf.host(url, private: isPrivate), "main_frame": isMainFrame]
		}
	}

	func webView(_: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
		if navigationResponse.isForMainFrame { navPerf.didReceiveResponse() }
		if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse {
			webView.lastMainFrameHTTPStatus = http.statusCode
			if http.statusCode >= 400 {
				if !navigationResponse.canShowMIMEType {
					let failedURL = http.url ?? webView.pendingMainFrameURL ?? webView.url ?? URL(string: "about:blank")!
					setError(.http(http.statusCode, url: failedURL, isProvisional: true))
					onCommitOrFail?()
					return .cancel
				}
				pendingHTTPExpectedLength = http.expectedContentLength
				return .allow
			}
			pendingHTTPExpectedLength = nil
		}
		if !navigationResponse.canShowMIMEType {
			return .download
		}
		if forceDownloadOnNavigationCount > 0, navigationResponse.isForMainFrame,
		   let mime = navigationResponse.response.mimeType?.lowercased(),
		   mime != "text/html", mime != "application/xhtml+xml"
		{
			return .download
		}
		return .allow
	}

	func attachDownload(_ download: WKDownload, promptForDestination: Bool = false, silent: Bool = false) {
		runtime.downloadManager.attach(
			download, fromTabID: ownerTabID, fromProfileID: profileID, isPrivate: isPrivate,
			promptForDestination: promptForDestination, hostWindow: hostWindow(), silent: silent
		)
	}

	func webView(_: WKWebView, navigationAction _: WKNavigationAction, didBecome download: WKDownload) {
		attachDownload(download, silent: isAgentTab || forceDownloadOnNavigationCount > 0)
	}

	func webView(_: WKWebView, navigationResponse _: WKNavigationResponse, didBecome download: WKDownload) {
		attachDownload(download, silent: isAgentTab || forceDownloadOnNavigationCount > 0)
	}

	func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
		let space = challenge.protectionSpace
		if space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust {
			if runtime.isCertificateExceptionAllowed(profileID: profileID, host: space.host, leafSHA256: { CertTrust.leafSHA256(of: trust) }) {
				return (.useCredential, URLCredential(trust: trust))
			}
			let targetHost = self.webView.pendingMainFrameURL?.host(percentEncoded: false) ?? webView.url?.host(percentEncoded: false)
			if targetHost?.caseInsensitiveCompare(space.host) == .orderedSame {
				pendingServerTrust = (space.host.lowercased(), trust)
			}
			return (.performDefaultHandling, nil)
		}
		guard let scheme = Self.authSchemes[space.authenticationMethod],
		      !isPrivate, let tabID = ownerTabID, let extensionManager = runtime.extensionManager else
		{
			return (.performDefaultHandling, nil)
		}
		let currentURL = webView.url
		let sameHost = currentURL?.host(percentEncoded: false)?.caseInsensitiveCompare(space.host) == .orderedSame
		let challengeURL: URL?
		if sameHost, let currentURL {
			challengeURL = currentURL
		} else {
			var comps = URLComponents()
			let isHTTPS = space.protocol == NSURLProtectionSpaceHTTPS || space.protocol == NSURLProtectionSpaceHTTPSProxy
			comps.scheme = isHTTPS ? "https" : "http"
			comps.host = space.host
			comps.port = (space.port <= 0 || space.port == (isHTTPS ? 443 : 80)) ? nil : space.port
			comps.path = "/"
			challengeURL = comps.url
		}
		guard let challengeURL else { return (.performDefaultHandling, nil) }
		let reqID = String(Self.nextAuthRequestID)
		Self.nextAuthRequestID += 1
		let info = WebAuthChallengeInfo(
			requestID: reqID, url: challengeURL, scheme: scheme, realm: space.realm ?? "",
			host: space.host, port: space.port, isProxy: space.isProxy(), isMainFrame: sameHost
		)
		switch await extensionManager.handleAuthChallenge(info, tabID: tabID, profileID: profileID) {
			case .defaultHandling: return (.performDefaultHandling, nil)
			case .cancel: return (.cancelAuthenticationChallenge, nil)
			case let .credential(user, pass): return (.useCredential, URLCredential(user: user, password: pass, persistence: .forSession))
		}
	}

	@objc(_webViewWebProcessDidBecomeUnresponsive:)
	func _webViewWebProcessDidBecomeUnresponsive(_ webView: WKWebView) {
		isProcessResponsive = false
		if PerformanceMonitor.shared.isEnabled {
			unresponsiveSince = .now
			PerformanceMonitor.shared.log("webproc.unresponsive") { [
				"host": Perf.host(webView.url ?? self.webView.pendingMainFrameURL, private: isPrivate),
				"pid": webView.webProcessPID,
				"in_window": webView.window != nil,
			] }
		}
		onProcessResponsivenessChanged?(false)
		finishClose(allowed: true)
		scheduleUnresponsiveBanner(after: .milliseconds(2500))
	}

	@objc(_webViewWebProcessDidBecomeResponsive:)
	func _webViewWebProcessDidBecomeResponsive(_ webView: WKWebView) {
		isProcessResponsive = true
		if let since = unresponsiveSince {
			PerformanceMonitor.shared.log("webproc.responsive", ms: PerformanceMonitor.ms(since: since)) { [
				"host": Perf.host(webView.url ?? self.webView.pendingMainFrameURL, private: isPrivate),
				"pid": webView.webProcessPID,
			] }
		}
		onProcessResponsivenessChanged?(true)
		clearUnresponsiveState()
	}

	@objc(_webView:webContentProcessDidTerminateWithReason:)
	func _webView(_ webView: WKWebView, webContentProcessDidTerminateWithReason reason: MosaicProcessTerminationReason) {
		handleWebContentProcessDidTerminate(webView, reason: reason)
	}

	func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
		handleWebContentProcessDidTerminate(webView, reason: .crash)
	}

	func handleWebContentProcessDidTerminate(_ webView: WKWebView, reason: MosaicProcessTerminationReason) {
		navPerf.reset()
		self.webView.find.invalidateSearch()
		self.webView.translation.reset()
		isProcessResponsive = true
		self.webView.hasCommittedNavigation = false
		cancelTrustEvaluation()
		pendingServerTrust = nil
		finishClose(allowed: true)
		clearUnresponsiveState()
		self.webView.overlayState.clearBanner(.pointerLocked)
		let origin = webView.url?.originKey ?? "none"
		let failedURL = self.webView.displayedURL ?? self.webView.pendingMainFrameURL ?? URL(string: "about:blank")!
		let reloadReason = PageBanner.ReloadReason(terminationReason: reason)
		guard webView.window != nil else {
			pendingRevealReload = reloadReason
			Self.logger.error("WebContent process terminated (\(reason.logName, privacy: .public)) for background view \(origin, privacy: .public)")
			return
		}
		if reason == .requestedByClient {
			self.webView.overlayState.banner = nil
			setError(.repeatedCrash(url: failedURL))
			return
		}
		if crashReloadLimiter.shouldAutoReload() {
			Self.logger.error("WebContent process terminated (\(reason.logName, privacy: .public)) for \(origin, privacy: .public); auto-reloading")
			reloadAfterTermination(reason: reloadReason)
		} else {
			Self.logger.error("WebContent process terminated repeatedly (\(reason.logName, privacy: .public)) for \(origin, privacy: .public); auto-reload paused")
			self.webView.overlayState.banner = nil
			setError(.repeatedCrash(url: failedURL))
		}
	}

	// MARK: - WKUIDelegate & Hover Preconnect

	@objc(_webView:mouseDidMoveOverElement:withFlags:userInfo:)
	func _webView(
		_ webView: WKWebView,
		mouseDidMoveOverElement hitTestResult: _WKHitTestResult,
		withFlags _: UInt,
		userInfo _: Any?
	) {
		guard !isPrivate else { return }
		guard let origin = hitTestResult.absoluteLinkURL?.httpOriginURL,
		      origin != webView.url?.httpOriginURL else
		{
			hoverPreconnectTask?.cancel()
			hoverPreconnectTask = nil
			pendingPreconnectOrigin = nil
			return
		}
		guard origin != pendingPreconnectOrigin else { return }
		hoverPreconnectTask?.cancel()
		pendingPreconnectOrigin = origin
		hoverPreconnectTask = Task { [weak self, weak webView] in
			try? await Task.sleep(for: .milliseconds(50))
			guard !Task.isCancelled, let self, let webView else { return }
			self.pendingPreconnectOrigin = nil
			self.runtime.preconnect(to: origin, using: webView, profileID: self.profileID)
		}
	}

	func webViewDidClose(_: WKWebView) {
		if pendingClose != nil {
			pendingClose?.receivedClose = true
		} else {
			onCloseRequested?()
		}
	}

	@objc(_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
	func _webView(
		_ webView: WKWebView,
		runBeforeUnloadConfirmPanelWithMessage _: String,
		initiatedByFrame frame: WKFrameInfo,
		completionHandler: @escaping (Bool) -> Void
	) {
		if suppressesBeforeUnload {
			completionHandler(true)
			return
		}
		pendingClose?.timeout?.cancel()
		pendingClose?.timeout = nil
		isShowingBeforeUnloadPrompt = true
		let host = frame.securityOrigin.host.nonEmptyTrimmed ?? webView.url?.host(percentEncoded: false)?.nonEmptyTrimmed
		Task { @MainActor [weak self] in
			guard let self else { completionHandler(true); return }
			let leave = await presentBeforeUnloadPrompt(host: host)
			isShowingBeforeUnloadPrompt = false
			pendingClose?.declined = !leave
			completionHandler(leave)
			if pendingClose != nil {
				waitForCloseReply()
			} else if !leave, self.webView.isLoading, self.webView.isInteractivePage {
				// WebKit can leave the loading state active after a cancelled navigation.
				self.webView.evaluateJavaScript("try { history.replaceState(history.state, '', location.href); } catch (_) {}", in: nil, in: .defaultClient)
			}
		}
	}

	func webView(
		_: WKWebView,
		createWebViewWith configuration: WKWebViewConfiguration,
		for navigationAction: WKNavigationAction,
		windowFeatures: WKWindowFeatures
	) -> WKWebView? {
		if interceptExternalAppURL(navigationAction) {
			return nil
		}
		configuration.writingToolsBehavior = .none
		let url = navigationAction.request.url ?? URL(string: "about:blank")!
		if openBlankInSameView || forceDownloadOnNavigationCount > 0, !PopupWindowController.isPopupRequest(windowFeatures),
		   url.isHTTPOrHTTPS || url.scheme?.lowercased() == "blob"
		{
			webView.load(navigationAction.request)
			return nil
		}
		let sourceFrameID = navigationAction.sourceFrame.isMainFrame ? 0 : 1
		return onCreateChildWebView?(sourceFrameID, url, configuration, windowFeatures)
	}

	private func permissionTitle(forHost host: String, _ action: String) -> String {
		"Allow \(host.nonEmptyTrimmed ?? "this website") to \(action)?"
	}

	private func promptPermission(
		title: String,
		message: String = "",
		buttons: [String] = ["Allow", "Don't Allow"]
	) async -> NSApplication.ModalResponse {
		prepareForDialog()
		if let permissionPrompter {
			return await permissionPrompter(title, message, buttons)
		}
		return await NSAlert.make(title: title, message: message, buttons: buttons).run(in: hostWindow())
	}

	func decidePermissions(_ kinds: [SitePermissionKind], forHost host: String, action: String) async -> WKPermissionDecision {
		let store = (!host.isEmpty && !kinds.isEmpty) ? self.store : nil
		if let store {
			let states = kinds.map { store.sitePermission($0, for: host, profileID: profileID) }
			if states.contains(.denied) {
				return .deny
			}
			if states.allSatisfy({ $0 == .granted }) {
				return .grant
			}
		}
		let granted = await promptPermission(title: permissionTitle(forHost: host, action)) == .alertFirstButtonReturn
		if let store {
			let decision: SitePermissionState = granted ? .granted : .denied
			for kind in kinds {
				store.setSitePermission(kind, to: decision, for: host, profileID: profileID)
			}
		}
		return granted ? .grant : .deny
	}

	func permissionDecision(forWebKitName name: String, host: String) -> WKPermissionDecision {
		let kind: SitePermissionKind? = switch name {
			case "geolocation": .location
			case "camera": .camera
			case "microphone": .microphone
			default: nil
		}
		return kind.flatMap { host.isEmpty ? nil : store?.sitePermission($0, for: host, profileID: profileID) }?.wkDecision ?? .prompt
	}

	func webView(_: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
		if await onInterceptDialog?(PageDialogRequest(kind: .alert, message: message)) != nil {
			return
		}
		_ = await NSAlert.confirm(title: frame.securityOrigin.host.nonEmptyTrimmed ?? "Page Alert", message: message, in: hostWindow())
	}

	func webView(_: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
		if let intercepted = await onInterceptDialog?(PageDialogRequest(kind: .confirm, message: message)) {
			return intercepted.accepted
		}
		return await NSAlert.confirm(title: frame.securityOrigin.host.nonEmptyTrimmed ?? "Confirm", message: message, buttons: ["OK", "Cancel"], in: hostWindow())
	}

	func webView(
		_: WKWebView,
		runJavaScriptTextInputPanelWithPrompt prompt: String,
		defaultText: String?,
		initiatedByFrame frame: WKFrameInfo
	) async -> String? {
		if let intercepted = await onInterceptDialog?(PageDialogRequest(kind: .prompt, message: prompt, defaultText: defaultText)) {
			return intercepted.accepted ? (intercepted.text ?? defaultText ?? "") : nil
		}
		let field = NSTextField(string: defaultText ?? "")
		field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
		let ok = await NSAlert.confirm(
			title: frame.securityOrigin.host.nonEmptyTrimmed ?? "Prompt",
			message: prompt,
			buttons: ["OK", "Cancel"],
			accessoryView: field,
			in: hostWindow()
		)
		return ok ? field.stringValue : nil
	}

	func webView(_: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame _: WKFrameInfo) async -> [URL]? {
		if let onInterceptOpenPanel, let urls = onInterceptOpenPanel(parameters) {
			return urls
		}
		if isAgentTab, !(isHandedOffToUser?() ?? false) {
			return nil
		}
		let panel = NSOpenPanel()
		panel.allowsMultipleSelection = parameters.allowsMultipleSelection
		panel.canChooseDirectories = parameters.allowsDirectories
		panel.canChooseFiles = true
		return await panel.presentModal(in: hostWindow()) == .OK ? panel.urls : nil
	}

	func webView(
		_: WKWebView,
		decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
		initiatedBy _: WKFrameInfo,
		type: WKMediaCaptureType
	) async -> WKPermissionDecision {
		let (kinds, label): ([SitePermissionKind], String) =
			switch type {
				case .camera: ([.camera], "camera")
				case .microphone: ([.microphone], "microphone")
				case .cameraAndMicrophone: ([.camera, .microphone], "camera and microphone")
				@unknown default: ([], "media devices")
			}
		return await decidePermissions(kinds, forHost: origin.host, action: "use your \(label)")
	}

	func webView(_: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin, initiatedBy _: WKFrameInfo) async -> WKPermissionDecision {
		await decidePermissions([.location], forHost: origin.host, action: "access your location")
	}

	@objc(_webView:queryPermission:forOrigin:completionHandler:)
	func _webView(
		_: WKWebView,
		queryPermission name: String,
		forOrigin origin: WKSecurityOrigin,
		completionHandler: @escaping (WKPermissionDecision) -> Void
	) {
		completionHandler(permissionDecision(forWebKitName: name, host: origin.host))
	}

	@objc(_webView:requestSpeechRecognitionPermissionForOrigin:decisionHandler:)
	func _webView(
		_: WKWebView,
		requestSpeechRecognitionPermissionForOrigin origin: WKSecurityOrigin,
		decisionHandler: @escaping (Bool) -> Void
	) {
		Task { @MainActor [weak self] in
			guard let self else { decisionHandler(false); return }
			decisionHandler(await self.decidePermissions([.speechRecognition], forHost: origin.host, action: "use speech recognition") == .grant)
		}
	}

	@objc(_webView:requestDisplayCapturePermissionForOrigin:initiatedByFrame:withSystemAudio:decisionHandler:)
	func _webView(
		_: WKWebView,
		requestDisplayCapturePermissionForOrigin origin: WKSecurityOrigin,
		initiatedByFrame _: WKFrameInfo,
		withSystemAudio: Bool,
		decisionHandler: @escaping (MosaicDisplayCaptureDecision) -> Void
	) {
		Task { @MainActor [weak self] in
			guard let self else { decisionHandler(.deny); return }
			let response = await self.promptPermission(
				title: self.permissionTitle(forHost: origin.host, withSystemAudio ? "share your screen and system audio" : "share your screen"),
				buttons: ["Share Screen", "Share Window", "Don't Allow"]
			)
			let decision: MosaicDisplayCaptureDecision = switch response {
				case .alertFirstButtonReturn: .screen
				case .alertSecondButtonReturn: .window
				default: .deny
			}
			decisionHandler(decision)
		}
	}

	@objc(_webView:requestStorageAccessPanelForDomain:underCurrentDomain:completionHandler:)
	func _webView(
		_: WKWebView,
		requestStorageAccessPanelForDomain domain: String,
		underCurrentDomain currentDomain: String,
		completionHandler: @escaping (Bool) -> Void
	) {
		Task { @MainActor [weak self] in
			guard let self else { completionHandler(false); return }
			let response = await self.promptPermission(
				title: "Allow “\(domain)” to use cookies and website data while browsing “\(currentDomain)”?",
				message: "This will allow “\(domain)” to track your activity."
			)
			completionHandler(response == .alertFirstButtonReturn)
		}
	}

	@objc(_webViewDidRequestPointerLock:completionHandler:)
	func _webViewDidRequestPointerLock(_: WKWebView, completionHandler: @escaping (Bool) -> Void) {
		guard webView.window != nil else { completionHandler(false); return }
		webView.overlayState.banner = .pointerLocked
		completionHandler(true)
	}

	@objc(_webViewDidLosePointerLock:)
	func _webViewDidLosePointerLock(_: WKWebView) {
		webView.overlayState.clearBanner(.pointerLocked)
	}

	@objc(_webView:didNotHandleWheelEvent:)
	func _webView(_: WKWebView, didNotHandleWheelEvent event: NSEvent) {
		webView.didNotHandleWheelEvent(event)
	}
}

private extension SitePermissionState {
	var wkDecision: WKPermissionDecision {
		switch self {
			case .granted: .grant
			case .denied: .deny
			case .default: .prompt
		}
	}
}

private extension PageBanner.ReloadReason {
	init(terminationReason: MosaicProcessTerminationReason) {
		switch terminationReason {
			case .exceededMemoryLimit: self = .significantMemory
			case .exceededCPULimit: self = .significantEnergy
			case .requestedByClient, .crash, .exceededSharedProcessCrashLimit: self = .problem
			@unknown default: self = .problem
		}
	}
}

private extension MosaicProcessTerminationReason {
	var logName: String {
		switch self {
			case .exceededMemoryLimit: "memory-limit"
			case .exceededCPULimit: "cpu-limit"
			case .requestedByClient: "requested-by-client"
			case .crash: "crash"
			case .exceededSharedProcessCrashLimit: "shared-process-crash-limit"
			@unknown default: "unknown(\(rawValue))"
		}
	}
}
