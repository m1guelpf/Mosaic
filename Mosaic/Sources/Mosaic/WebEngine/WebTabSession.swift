import os
import AppKit
import WebKit
import WebKitSPI
import Foundation

@MainActor
final class WebTabSession: MosaicWebViewDelegate {
	enum HibernationPhase { case idle, saving(reactivated: Bool) }

	let tabID: UUID
	var persistsSessionState: Bool {
		!isPrivate && store?.tabs[id: tabID]?.kind != .agent
	}

	var runtimeState: TabRuntimeState {
		store?.runtimeState(for: tabID) ?? standaloneRuntimeState
	}

	var warmSince: Date?
	var hibernationPhase: HibernationPhase = .idle
	var isHibernationProtected = false
	var suspendedSessionStorage: Data?
	var activationTask: Task<Void, Never>?

	weak var host: MainWindowController?
	private weak var pool: WebTabPool?
	private var standaloneRuntimeState = TabRuntimeState(sleepState: .active)
	private var loadInterval: OSSignpostIntervalState?
	private var snapshotTask: Task<Void, Never>?
	private var observations: [NSKeyValueObservation] = []

	var isAudioPlaying: Bool {
		runtimeState.isAudioPlaying
	}

	var isPictureInPicture: Bool {
		runtimeState.isPictureInPicture
	}

	init(
		tabID: UUID,
		profileID: UUID,
		isPrivate: Bool,
		webView: MosaicWebView,
		store: BrowserStore? = nil,
		runtime: MosaicEngineRuntime,
		host: MainWindowController?,
		pool: WebTabPool? = nil,
		initialHost: String? = nil,
		initialSleepState: TabSleepState = .active
	) {
		self.tabID = tabID
		self.host = host
		self.pool = pool
		warmSince = initialSleepState == .warm ? Date() : nil
		var initial = TabRuntimeState(sleepState: initialSleepState)
		initial.isAudioPlaying = webView.isAudioPlaying
		initial.isPictureInPicture = webView.isPictureInPictureActive
		initial.hasActiveMediaCapture = webView.hasActiveMediaCapture
		standaloneRuntimeState = initial
		super.init(
			webView: webView, profileID: profileID, isPrivate: isPrivate, ownerTabID: tabID,
			store: store, runtime: runtime, initialHost: initialHost
		)
		onCloseRequested = { [weak self] in
			if let self {
				self.host?.closeTab(self.tabID, forceDelete: true, confirmBeforeUnload: false)
			}
		}
		onOpenURLInNewTab = { [weak self] url, inBackground in
			guard let self else { return }
			self.host?.openTab(url: url, select: !inBackground, source: (self.tabID, 0))
		}
		onCreateChildWebView = { [weak self] sourceFrameID, url, configuration, windowFeatures in
			guard let self else { return nil }
			return self.host?.openChildWebView(from: self.tabID, sourceFrameID: sourceFrameID, url: url, configuration: configuration, windowFeatures: windowFeatures)
		}
		onProcessResponsivenessChanged = { [weak self] responsive in
			self?.mutateRuntime { $0.isProcessResponsive = responsive }
		}
		onInterceptDialog = { [weak self] request in
			guard let self, let mcp = self.host?.mcpController else { return nil }
			return await mcp.interceptPageDialog(tabID: self.tabID, isAgentTab: self.store?.tabs[id: self.tabID]?.kind == .agent, request: request)
		}
		isHandedOffToUser = { [weak self] in
			guard let self else { return false }
			return self.host?.mcpController?.handoffStore.isHandedOff(self.tabID) == true
		}
		store?.setRuntimeState(initial, for: tabID)
		if !isPrivate {
			webView.setIconDataHandler { host, data in
				MainActor.assumeIsolated { _ = FaviconCache.shared.store(data: data, forHost: host) }
			}
		}
		webView.setNowPlayingObserver { [weak self] rawTitle, artist, album in
			let meta = rawTitle?.nonEmptyTrimmed.map { MediaMetadata(title: $0, artist: artist, album: album) }
			MainActor.assumeIsolated { self?.syncMediaState(nowPlaying: .some(meta)) }
		}
		installObservers()
	}

	override func hostWindow() -> NSWindow? {
		webView.window ?? host?.window
	}

	override func prepareForDialog() {
		host?.focusTabForDialog(tabID)
	}

	private func installObservers() {
		let updateCapture: @MainActor (MosaicWebView) -> Void = { [weak self] view in
			self?.mutateRuntime { $0.hasActiveMediaCapture = view.hasActiveMediaCapture }
		}
		observations = [
			webView.observeOnMain(\.url, options: [.old, .new]) { [weak self] view, oldValue, _ in
				guard let self, !view.isLoading, let url = view.url, url != (oldValue ?? nil) else { return }
				self.host?.handleTabNavigation(tabID: self.tabID, url: url, title: view.title, recordHistory: view.overlayState.error == nil)
			},
			webView.observeOnMain(\.title) { [weak self] view, _, _ in
				guard let self, let title = view.title, !title.isEmpty else { return }
				self.host?.handleTabNavigation(tabID: self.tabID, url: nil, title: title, recordHistory: false)
			},
			webView.observeOnMain(\.cameraCaptureState) { view, _, _ in updateCapture(view) },
			webView.observeOnMain(\.microphoneCaptureState) { view, _, _ in updateCapture(view) },
			webView.observeOnMain(\.displayCaptureState) { view, _, _ in updateCapture(view) },
			webView.observeOnMain(\.isAudioPlaying) { [weak self] _, _, _ in self?.syncMediaState() },
		]
	}

	func syncMediaState(nowPlaying: MediaMetadata?? = nil, isPictureInPicture: Bool? = nil) {
		let (playing, canPiP) = (webView.isAudioPlaying, webView.canTogglePictureInPicture)
		mutateRuntime {
			$0.isAudioPlaying = playing
			if let isPictureInPicture {
				$0.isPictureInPicture = isPictureInPicture
			}
			$0.canTogglePictureInPicture = canPiP
			if let nowPlaying {
				$0.nowPlaying = nowPlaying
			}
		}
	}

	func setSleepState(_ state: TabSleepState) {
		mutateRuntime { $0.sleepState = state }
	}

	func probeBeforeUnloadForLifecycle() async -> Bool {
		guard !isHibernationProtected else { return false }
		let wasSuspended = runtimeState.sleepState == .suspended
		let canClose = await confirmBeforeUnload(interactive: false)
		if !canClose {
			isHibernationProtected = true
			if wasSuspended, runtimeState.sleepState == .suspended {
				_ = await webView.suspendPage()
			}
		}
		return canClose
	}

	private func mutateRuntime(_ mutate: (inout TabRuntimeState) -> Void) {
		let previous = runtimeState
		var next = previous
		mutate(&next)
		guard next != previous else { return }
		if let store {
			store.setRuntimeState(next, for: tabID)
		} else {
			standaloneRuntimeState = next
		}
		if previous.isPictureInPicture != next.isPictureInPicture {
			host?.handleTabPictureInPictureChanged(tabID: tabID, isPictureInPicture: next.isPictureInPicture)
		}
	}

	private func endLoadInterval() {
		if let interval = loadInterval {
			runtime.signposter.endInterval("PageLoad", interval)
			loadInterval = nil
		}
	}

	func waitUntilReady(timeout: Duration = .seconds(12)) async {
		await activationTask?.value
		guard !webView.isClosedPage else { return }
		await webView.waitUntilLoaded(timeout: timeout)
	}

	func tearDown() {
		activationTask?.cancel(); activationTask = nil
		snapshotTask?.cancel(); snapshotTask = nil
		endLoadInterval()
		observations.removeAll()
		host?.mcpController?.notifyTabReset(tabID: tabID)
		webView.setIconDataHandler(nil)
		webView.setNowPlayingObserver(nil)
		detach(closing: true)
	}

	override func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
		super.webView(webView, didStartProvisionalNavigation: navigation)
		snapshotTask?.cancel(); snapshotTask = nil
		endLoadInterval()
		loadInterval = runtime.signposter.beginInterval("PageLoad")
		mutateRuntime { $0.isProcessResponsive = true }
	}

	override func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
		isHibernationProtected = false
		super.webView(webView, didCommit: navigation)
		guard let url = webView.url else { return }
		host?.handleTabNavigation(tabID: tabID, url: url, title: webView.title, recordHistory: shouldRecordHistoryForCurrentCommit)
	}

	override func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
		super.webView(webView, didFinish: navigation)
		endLoadInterval()
		if let title = webView.title, !title.isEmpty {
			host?.handleTabNavigation(tabID: tabID, url: nil, title: title, recordHistory: false)
		}
		snapshotTask?.cancel()
		snapshotTask = Task { @MainActor [weak self] in
			try? await Task.sleep(for: .milliseconds(400))
			guard let self, !Task.isCancelled, self.webView.window != nil, !self.webView.isLoading, self.webView.overlayState.error == nil else { return }
			await self.pool?.captureSnapshot(for: self.tabID)
		}
	}

	override func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
		super.webView(webView, didFail: navigation, withError: error)
		endLoadInterval()
	}

	override func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
		super.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
		endLoadInterval()
	}

	override func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
		if interceptExternalAppURL(navigationAction) {
			return .cancel
		}
		if !navigationAction.shouldPerformDownload, navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
			let mods = navigationAction.modifierFlags.intersection([.command, .shift, .option, .control])
			if host?.handleActivatedLink(
				from: tabID, fromURL: webView.url, toURL: url, modifiers: mods,
				isMainTarget: navigationAction.targetFrame?.isMainFrame ?? true
			) == true {
				return .cancel
			}
		}
		if navigationAction.targetFrame?.isMainFrame != false, let url = navigationAction.request.url {
			if !isPrivate,
			   let resolved = await runtime.extensionManager?.resolveExtensionNavigationURLAsync(url, profileID: profileID),
			   self.webView.extensionBaseURL?.isSameWebExtensionOrigin(as: resolved) != true
			{
				let tabID = self.tabID
				Task { @MainActor [weak self] in self?.host?.loadURL(resolved, in: tabID, ensureLoaded: true) }
				return .cancel
			}
			if let currentURL = self.webView.extensionBaseURL ?? webView.url, currentURL.isWebExtension, !currentURL.isSameWebExtensionOrigin(as: url) {
				host?.openTab(url: url, select: true, source: (tabID, 0))
				return .cancel
			}
		}
		return await super.webView(webView, decidePolicyFor: navigationAction)
	}

	@objc(_webView:hasVideoInPictureInPictureDidChange:)
	func _webView(_: WKWebView, hasVideoInPictureInPictureDidChange hasVideoInPictureInPicture: Bool) {
		syncMediaState(isPictureInPicture: hasVideoInPictureInPicture)
	}

	override func handleWebContentProcessDidTerminate(_ webView: WKWebView, reason: MosaicProcessTerminationReason) {
		endLoadInterval()
		host?.mcpController?.notifyTabReset(tabID: tabID)
		mutateRuntime {
			$0.clearMediaState()
			$0.hasActiveMediaCapture = false
			$0.isProcessResponsive = true
		}
		super.handleWebContentProcessDidTerminate(webView, reason: reason)
	}
}
