import AppKit
import WebKit
import SnapKit

struct ActivePeekIndicator: Equatable {
	let sourceTabID: UUID
	let host: String
	let favicon: NSImage?
}

@MainActor
final class PeekOverlayController: NSViewController {
	private static let backgroundScale: CGFloat = 0.985
	private static let targetCornerRadius: CGFloat = 12
	private static let easeCurve = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1.0)

	var onExpand: ((WebViewHandoff) -> Void)?
	var onWillDismiss: (() -> Void)?
	var onDidFinishDismiss: (() -> Void)?
	var onIndicatorChanged: ((_ host: String, _ favicon: NSImage?) -> Void)?

	let tabID = UUID()
	let sourceTabID: UUID?
	let profileID: UUID
	let isPrivate: Bool
	let webView: MosaicWebView
	let pageOverlay = PageOverlayView()
	let findBar = FindBarView()
	let webDelegate: MosaicWebViewDelegate
	private let initialURL: URL
	private let palette: SpacePalette

	private let backdropView = PeekBackdropView()
	private let shadowHost = NSView()
	private let cardView = NSView()
	private let loadingIndicator = LoadingIndicatorView()
	private let floatingButtons = NSStackView.make(.vertical, spacing: 10, alignment: .centerX)
	private lazy var backgroundDimView: PassthroughView = {
		let v = PassthroughView()
		v.wantsLayer = true
		let veil = palette.isDark
			? (palette.tint.blended(withFraction: 0.22, of: .white) ?? palette.tint)
			: (palette.tint.blended(withFraction: 0.15, of: .black) ?? palette.tint)
		v.layer?.backgroundColor = veil.withAlphaComponent(0.66).cgColor
		return v
	}()

	private enum Phase { case active, dismissing, cleanedUp }

	private weak var hostContainer: NSView?
	private weak var backgroundViewport: NSView?
	private var sourceRectInContainer: CGRect = .zero
	private var sourceSnapshot: NSImage?
	private var activeMorph: PeekMorphLayer?
	private var morphToken = 0
	private var transitionTask: Task<Void, Never>?
	private var currentHost: String
	private var didStartLoading = false
	private var isWebViewRevealed = false
	private(set) var isParked = false
	private var phase: Phase = .active
	private var observations: [NSKeyValueObservation] = []

	var currentURL: URL {
		webView.displayedURL ?? initialURL
	}

	init(
		url: URL, profileID: UUID, sourceTabID: UUID? = nil, isPrivate: Bool = false,
		extensionProfileID: UUID? = nil, palette: SpacePalette = .default,
		store: BrowserStore? = nil, runtime: MosaicEngineRuntime
	) {
		initialURL = url
		self.sourceTabID = sourceTabID
		self.profileID = profileID
		self.isPrivate = isPrivate
		self.palette = palette
		currentHost = url.host(percentEncoded: false) ?? ""
		let wv = runtime.makeWebView(
			profileID: profileID, isPrivate: isPrivate, extensionProfileID: extensionProfileID,
			processDisplayName: isPrivate ? "Mosaic Incognito Peek" : "Mosaic Peek", url: url
		)
		webView = wv
		webDelegate = MosaicWebViewDelegate(
			webView: wv, profileID: profileID, isPrivate: isPrivate, ownerTabID: tabID,
			store: store, runtime: runtime, initialHost: url.normalizedHost
		)
		super.init(nibName: nil, bundle: nil)
		webDelegate.openBlankInSameView = true
		webDelegate.onCommitOrFail = { [weak self] in self?.scheduleWebViewReveal() }
		webDelegate.onCloseRequested = { [weak self] in self?.dismiss(animated: true) }
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func loadView() {
		backdropView.wantsLayer = true
		backdropView.onDismiss = { [weak self] in
			guard let self else { return }
			if self.findBar.isVisible {
				self.findBar.dismiss()
			} else {
				self.requestDismiss(animated: true)
			}
		}
		backdropView.onAppearanceChanged = { [weak self] in
			guard let self else { return }
			CATransaction.withoutAnimation {
				self.cardView.layer?.backgroundColor = self.cardBackdropCGColor
			}
		}
		view = backdropView
	}

	override func viewDidLayout() {
		super.viewDidLayout()
		shadowHost.updateRoundedShadowPath(radius: Self.targetCornerRadius)
		guard phase == .active, !isParked, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
		      let bgLayer = backgroundViewport?.layer else { return }
		CATransaction.withoutAnimation { bgLayer.transform = Self.centeredScaleTransform(for: bgLayer, scale: Self.backgroundScale) }
	}

	override func viewDidLoad() {
		super.viewDidLoad()
		setupCard()
		webView.setIconDataHandler { [weak self] host, data in
			MainActor.assumeIsolated {
				guard let self, self.phase == .active else { return }
				let image: NSImage? = self.isPrivate
					? NSImage(data: data).map { $0.size = NSSize(width: 16, height: 16); return $0 }
					: FaviconCache.shared.store(data: data, forHost: host)
				guard let image else { return }
				self.currentHost = host
				self.onIndicatorChanged?(host, image)
			}
		}
		loadingIndicator.retarget(webView)
		observations = [
			webView.observeOnMain(\.url) { [weak self] view, _, _ in
				guard let self, self.phase == .active, let host = view.url?.normalizedHost, host != self.currentHost else { return }
				self.currentHost = host
				self.onIndicatorChanged?(host, self.isPrivate ? nil : FaviconCache.shared.cachedImage(for: host))
			},
			webView.observeOnMain(\.isLoading) { [weak self] view, _, _ in
				if !view.isLoading {
					self?.scheduleWebViewReveal()
				}
			},
		]
	}

	func mountAndStartLoading(in container: NSView) {
		hostContainer = container
		if view.superview !== container {
			container.addSubview(view)
			view.pinEdges(to: container)
			container.layoutSubtreeIfNeeded()
			// Keep shadowHost unhidden (opacity 0) so WebKit keeps document.visibilityState == "visible" and doesn't throttle rAF/hydration.
			CATransaction.withoutAnimation {
				shadowHost.layer?.opacity = 0
				floatingButtons.layer?.opacity = 0
			}
		}
		guard !didStartLoading else { return }
		didStartLoading = true
		webView.loadNavigableURL(initialURL)
	}

	func present(
		in container: NSView, backgroundViewport: NSView,
		from sourceWebView: MosaicWebView? = nil, atScreenPoint originScreenPoint: NSPoint? = nil
	) {
		self.backgroundViewport = backgroundViewport
		mountAndStartLoading(in: container)
		cancelTransitionTask()
		if let originScreenPoint, let sourceWebView, sourceWebView.window === container.window {
			transitionTask = Task { @MainActor [weak self, weak container, weak backgroundViewport, weak sourceWebView] in
				guard let self, let container, let backgroundViewport, let sourceWebView else { return }
				let captured = await withTimeout(.milliseconds(50)) {
					await Self.captureClickedElement(in: sourceWebView, atScreenPoint: originScreenPoint, relativeTo: container)
				}
				guard !Task.isCancelled, self.phase == .active else { return }
				self.transitionTask = nil
				self.beginEnterTransition(in: container, backgroundViewport: backgroundViewport, sourceRect: captured?.rect, sourceSnapshot: captured?.snapshot, originScreenPoint: originScreenPoint)
			}
		} else {
			beginEnterTransition(in: container, backgroundViewport: backgroundViewport, sourceRect: nil, sourceSnapshot: nil, originScreenPoint: originScreenPoint)
		}
	}

	private func beginEnterTransition(
		in container: NSView, backgroundViewport: NSView,
		sourceRect: CGRect?, sourceSnapshot: NSImage?, originScreenPoint: NSPoint?
	) {
		self.backgroundViewport = backgroundViewport
		self.sourceSnapshot = sourceSnapshot
		setBackgroundDimmed(true, opacity: 0, applyScale: false)
		container.layoutSubtreeIfNeeded()
		container.window?.focus(webView)
		sourceRectInContainer = resolvedSourceRect(sourceRect, originScreenPoint: originScreenPoint, in: container)

		let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
		guard let buttonsLayer = floatingButtons.layer, let bgLayer = backgroundViewport.layer,
		      let dimLayer = backgroundDimView.layer, let backdropLayer = backdropView.layer else { return }

		let bgTarget = Self.centeredScaleTransform(for: bgLayer, scale: reduceMotion ? 1.0 : Self.backgroundScale)
		if reduceMotion {
			CATransaction.withoutAnimation { bgLayer.transform = bgTarget }
			for layer in [shadowHost.layer, buttonsLayer, dimLayer].compactMap(\.self) {
				layer.animate("opacity", from: Float(0), to: Float(1), duration: 0.14, key: "peekFade")
			}
			return
		}

		let targetRect = shadowHost.frame
		let isSmallLink = sourceRectInContainer.height < 40
		CATransaction.withoutAnimation { shadowHost.layer?.opacity = 0 }
		runMorph(
			in: backdropLayer, below: buttonsLayer,
			from: sourceRectInContainer, to: targetRect,
			fromRadius: isSmallLink ? 4 : 8, toRadius: Self.targetCornerRadius,
			webSize: targetRect.size, webSnapshot: nil, maxDuration: 0.25,
			onComplete: { [weak self] in
				guard let self, self.phase == .active else { return }
				CATransaction.withoutAnimation { self.shadowHost.layer?.opacity = 1; self.clearMorph() }
			}
		) { morph, _ in
			if let snapLayer = morph.snapLayer {
				snapLayer.animate("opacity", from: Float(1), to: Float(0), duration: isSmallLink ? 0.095 : 0.145, timing: Self.easeCurve, key: "peekFade")
			} else {
				morph.host.animate("opacity", from: Float(0), to: Float(1), duration: 0.12, key: "peekFade")
			}
		}

		CATransaction.withoutAnimation { buttonsLayer.opacity = 1 }
		buttonsLayer.animateKeyframes("opacity", values: [Float(0), Float(0), Float(1)], keyTimes: [0, 0.54, 1.0], duration: 0.21, timingFunctions: [.init(name: .linear), .init(name: .easeOut)], key: "peekFade")
		bgLayer.animateSpring("transform", from: NSValue(caTransform3D: CATransform3DIdentity), to: NSValue(caTransform3D: bgTarget), stiffness: 880, damping: 58, key: "peekBgScale")
		dimLayer.animate("opacity", from: Float(0), to: Float(1), duration: 0.18, timing: CAMediaTimingFunction(controlPoints: 0, 0, 0.58, 1), key: "peekFade")
	}

	func expandToTab() {
		guard phase == .active else { return }
		phase = .dismissing
		cancelTransitionTask()
		findBar.dismiss()
		webView.setIconDataHandler(nil)
		webView.alphaValue = 1
		observations.removeAll()
		webDelegate.detach(closing: false)
		webView.removeFromSuperview()
		finishCleanup()
		onExpand?(WebViewHandoff(webView: webView, url: currentURL, title: webView.title, sourceProfileID: profileID, targetSpaceID: nil))
	}

	private func setBackgroundDimmed(_ dimmed: Bool, opacity: Float = 1, applyScale: Bool = true) {
		guard let bg = backgroundViewport else { return }
		if dimmed {
			let dimHost = (bg as? ConcentricViewportView)?.contentView ?? bg
			if backgroundDimView.superview !== dimHost {
				backgroundDimView.layer?.opacity = opacity
				dimHost.addSubview(backgroundDimView)
				backgroundDimView.pinEdges(to: dimHost)
			} else {
				CATransaction.withoutAnimation { backgroundDimView.layer?.opacity = opacity }
			}
			if applyScale, let bgLayer = bg.layer {
				let scale: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1.0 : Self.backgroundScale
				CATransaction.withoutAnimation { bgLayer.transform = Self.centeredScaleTransform(for: bgLayer, scale: scale) }
			}
		} else {
			backgroundDimView.removeFromSuperview()
			if let bgLayer = bg.layer {
				CATransaction.withoutAnimation { bgLayer.removeAnimation(forKey: "peekBgScale"); bgLayer.transform = CATransform3DIdentity }
			}
		}
	}

	func setParked(_ parked: Bool) {
		guard phase == .active, isParked != parked else { return }
		isParked = parked
		if parked {
			cancelTransitionTask()
			clearMorph()
			findBar.dismiss()
			loadingIndicator.retarget(nil)
			CATransaction.withoutAnimation { shadowHost.layer?.opacity = 1; floatingButtons.layer?.opacity = 1 }
			setBackgroundDimmed(false)
			view.removeFromSuperview()
		} else if let container = hostContainer {
			setBackgroundDimmed(true)
			if view.superview !== container {
				container.addSubview(view); view.pinEdges(to: container)
			}
			if isWebViewRevealed || !webView.isLoading {
				isWebViewRevealed = true; webView.alphaValue = 1
			}
			loadingIndicator.retarget(webView)
			container.layoutSubtreeIfNeeded()
			container.window?.focus(webView)
		}
	}

	func requestDismiss(animated: Bool = true) {
		guard phase == .active else { return }
		if webDelegate.canSkipBeforeUnloadCheck {
			dismiss(animated: animated)
			return
		}
		Task { @MainActor [weak self] in
			guard let self, self.phase == .active, await self.webDelegate.confirmBeforeUnload() else { return }
			self.dismiss(animated: animated)
		}
	}

	func dismiss(animated: Bool = true) {
		guard phase == .active else { return }
		phase = .dismissing
		cancelTransitionTask()
		findBar.dismiss()
		backdropView.isDismissing = true
		onWillDismiss?()

		guard animated, !isParked, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
		      let buttonsLayer = floatingButtons.layer, let bgLayer = backgroundViewport?.layer,
		      let dimLayer = backgroundDimView.layer, let backdropLayer = backdropView.layer else
		{
			finishDismissImmediately()
			return
		}

		let startRect = activeMorph?.presentationFrame ?? shadowHost.frame
		loadingIndicator.retarget(nil)
		buttonsLayer.animate("opacity", to: Float(0), duration: 0.035, key: "peekFade")

		let runExit: @MainActor (NSImage?) -> Void = { webSnap in
			guard self.phase != .cleanedUp else { return }
			self.shadowHost.isHidden = true
			self.runMorph(
				in: backdropLayer, from: startRect, to: self.sourceRectInContainer,
				fromRadius: Self.targetCornerRadius, toRadius: self.sourceRectInContainer.height < 40 ? 4 : 8,
				webSize: startRect.size, webSnapshot: webSnap, maxDuration: 0.22,
				onComplete: { self.finishDismissImmediately() }
			) { morph, duration in
				if let snapLayer = morph.snapLayer {
					CATransaction.withoutAnimation { snapLayer.opacity = 1; morph.host.opacity = 0 }
					snapLayer.animateKeyframes("opacity", values: [Float(0), Float(0), Float(1), Float(1)], keyTimes: [0, 0.48, 0.88, 1.0], duration: duration, key: "peekSnapIn")
					morph.host.animateKeyframes("opacity", values: [Float(1), Float(1), Float(0)], keyTimes: [0, 0.84, 1.0], duration: duration, key: "peekFade")
				} else {
					morph.host.animate("opacity", from: Float(1), to: Float(0), duration: 0.15, timing: Self.easeCurve, key: "peekFade")
				}
				bgLayer.animate("transform", to: NSValue(caTransform3D: CATransform3DIdentity), duration: 0.19, timing: Self.easeCurve, key: "peekBgScale")
				dimLayer.animate("opacity", to: Float(0), duration: 0.19, timing: Self.easeCurve, key: "peekFade")
			}
		}

		if isWebViewRevealed, activeMorph == nil {
			let snapWidth = min(startRect.width, 960)
			transitionTask = Task { @MainActor [weak self] in
				guard let self else { return }
				let snap = await withTimeout(.milliseconds(45)) { [weak self] in
					await self?.webView.snapshot(width: snapWidth)
				}
				guard !Task.isCancelled, self.phase != .cleanedUp else { return }
				self.transitionTask = nil
				runExit(snap)
			}
		} else {
			runExit(nil)
		}
	}

	private func runMorph(
		in backdropLayer: CALayer, below sibling: CALayer? = nil,
		from fromRect: CGRect, to toRect: CGRect, fromRadius: CGFloat, toRadius: CGFloat,
		webSize: CGSize, webSnapshot: NSImage?, maxDuration: CFTimeInterval,
		onComplete: @escaping @MainActor () -> Void,
		configureFade: (_ morph: PeekMorphLayer, _ duration: CFTimeInterval) -> Void
	) {
		clearMorph()
		morphToken &+= 1
		let token = morphToken
		let morph = PeekMorphLayer(
			containerBounds: backdropLayer.bounds, sourceSize: sourceRectInContainer.size, webSize: webSize,
			backdropColor: cardBackdropCGColor, sourceSnapshot: sourceSnapshot, webSnapshot: webSnapshot,
			scale: view.window?.backingScaleFactor ?? 2
		)
		if let sibling {
			backdropLayer.insertSublayer(morph.host, below: sibling)
		} else {
			backdropLayer.addSublayer(morph.host)
		}
		activeMorph = morph
		let spring = CASpringAnimation.make(stiffness: 740, damping: 47, maxDuration: maxDuration)

		CATransaction.animate({
			morph.animate(from: fromRect, to: toRect, fromRadius: fromRadius, toRadius: toRadius, spring: spring)
			configureFade(morph, spring.duration)
		}) {
			if self.morphToken == token {
				onComplete()
			}
		}
	}

	func finishDismissImmediately() {
		guard phase != .cleanedUp else { return }
		cancelTransitionTask()
		morphToken &+= 1
		observations.removeAll()
		webDelegate.detach(closing: true)
		finishCleanup()
	}

	private func cancelTransitionTask() {
		transitionTask?.cancel(); transitionTask = nil
	}

	private func clearMorph() {
		activeMorph?.host.removeFromSuperlayer(); activeMorph = nil
	}

	private func finishCleanup() {
		phase = .cleanedUp
		clearMorph()
		loadingIndicator.retarget(nil)
		pageOverlay.retarget(nil)
		setBackgroundDimmed(false)
		view.removeFromSuperview()
		onDidFinishDismiss?()
	}

	private func scheduleWebViewReveal() {
		guard !isWebViewRevealed, phase == .active else { return }
		webView.doAfterNextPresentationUpdate { [weak self] in
			guard let self, self.phase == .active, !self.isWebViewRevealed else { return }
			self.isWebViewRevealed = true
			if self.activeMorph != nil {
				self.webView.alphaValue = 1
			} else {
				NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.06; self.webView.animator().alphaValue = 1 }
			}
		}
	}

	private var cardBackdropCGColor: CGColor {
		let appearance = (isViewLoaded && view.window != nil) ? view.effectiveAppearance : NSApplication.shared.effectiveAppearance
		var resolved = NSColor(white: 0.08, alpha: 1).cgColor
		appearance.performAsCurrentDrawingAppearance {
			resolved = (appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.08, alpha: 1) : .windowBackgroundColor).cgColor
		}
		return resolved
	}

	private func resolvedSourceRect(_ rect: CGRect?, originScreenPoint: NSPoint?, in container: NSView) -> CGRect {
		if let rect, rect.width >= 8, rect.height >= 8 {
			return rect
		}
		let origin = originScreenPoint.flatMap { pt in
			container.window.map { container.convert($0.convertPoint(fromScreen: pt), from: nil) }
		}.flatMap { container.bounds.contains($0) ? $0 : nil } ?? CGPoint(x: container.bounds.midX, y: container.bounds.midY)
		return CGRect(x: origin.x - 40, y: origin.y - 28, width: 80, height: 56)
	}

	static func topPinnedUniformScale(containerWidth: CGFloat, contentWidth: CGFloat) -> CGFloat {
		containerWidth / max(1, contentWidth)
	}

	static func centeredScaleTransform(for layer: CALayer, scale: CGFloat, liftY: CGFloat = 0) -> CATransform3D {
		let tx = (0.5 - layer.anchorPoint.x) * layer.bounds.width * (1 - scale)
		let ty = (0.5 - layer.anchorPoint.y) * layer.bounds.height * (1 - scale) + liftY
		return CATransform3DScale(CATransform3DMakeTranslation(tx, ty, 0), scale, scale, 1)
	}

	private func makeFloatingButton(symbol: String, tooltip: String, action: @escaping @MainActor () -> Void) -> NSButton {
		let btn = HoverIconButton(cornerRadius: 17, continuous: false)
		btn.configureIcon(symbol: symbol, pointSize: 13.5, weight: .semibold, tint: .white.withAlphaComponent(0.95), tooltip: tooltip, size: 34, onAction: action)
		btn.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
		btn.applyDropShadow(alpha: 0.30, radius: 6, offset: NSSize(width: 0, height: -2))
		btn.layer?.shadowPath = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 34, height: 34), transform: nil)
		btn.onHoverChanged = { [weak btn] hovered in
			guard let layer = btn?.layer else { return }
			let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
			let target = hovered && !reduce ? Self.centeredScaleTransform(for: layer, scale: 1.05, liftY: 0.75) : CATransform3DIdentity
			NSAnimationContext.runAnimationGroup { ctx in
				ctx.duration = reduce ? 0 : (hovered ? 0.16 : 0.14)
				ctx.timingFunction = .mosaicEaseOut
				ctx.allowsImplicitAnimation = !reduce
				layer.backgroundColor = NSColor.black.withAlphaComponent(hovered ? 0.92 : 0.78).cgColor
				layer.shadowRadius = hovered ? 10 : 6
				layer.shadowOffset = CGSize(width: 0, height: hovered ? -3.5 : -2)
				layer.shadowColor = NSColor.black.withAlphaComponent(hovered ? 0.44 : 0.30).cgColor
			}
			if reduce {
				CATransaction.withoutAnimation { layer.transform = target }
			} else if hovered {
				layer.animateSpring("transform", to: NSValue(caTransform3D: target), stiffness: 440, damping: 28, key: "hoverLift")
			} else {
				layer.animate("transform", to: NSValue(caTransform3D: target), duration: 0.14, timing: .mosaicEaseOut, key: "hoverLift")
			}
		}
		return btn
	}

	private func setupCard() {
		cardView.styleRounded(radius: Self.targetCornerRadius, clips: true)
		cardView.layer?.backgroundColor = cardBackdropCGColor
		webView.alphaValue = 0
		cardView.mountWebViewport(webView, findBar: findBar, pageOverlay: pageOverlay)
		pageOverlay.applyPalette(palette)
		pageOverlay.retarget(webView)
		loadingIndicator.applyPalette(palette)

		shadowHost.applyDropShadow(alpha: 0.48, radius: 28, offset: NSSize(width: 0, height: -10))
		shadowHost.addSubview(cardView)
		cardView.pinEdges(to: shadowHost)

		floatingButtons.wantsLayer = true
		floatingButtons.addArrangedSubview(makeFloatingButton(symbol: "xmark", tooltip: "Close (⌘W)") { [weak self] in self?.requestDismiss(animated: true) })
		floatingButtons.addArrangedSubview(makeFloatingButton(symbol: "arrow.up.left.and.arrow.down.right", tooltip: "Expand (⌘O)") { [weak self] in self?.expandToTab() })

		backdropView.addSubviews(shadowHost, floatingButtons, loadingIndicator)
		shadowHost.snp.makeConstraints {
			$0.centerX.equalToSuperview()
			$0.top.bottom.equalToSuperview().inset(12)
			$0.width.equalToSuperview().multipliedBy(0.80).priority(750)
			$0.leading.greaterThanOrEqualToSuperview().offset(32)
			$0.trailing.lessThanOrEqualToSuperview().inset(62)
		}
		floatingButtons.snp.makeConstraints {
			$0.leading.equalTo(shadowHost.snp.trailing).offset(12)
			$0.top.equalTo(shadowHost.snp.top).offset(8)
		}
		loadingIndicator.snp.makeConstraints {
			$0.centerX.equalTo(shadowHost)
			$0.centerY.equalTo(backdropView.snp.top).offset(6)
		}
	}

	private static let clickedElementRectScript = """
	let doc = document, ox = 0, oy = 0, el = doc.elementFromPoint(x, y);
	while (el && el.tagName === 'IFRAME') {
		const ir = el.getBoundingClientRect();
		try {
			const idoc = el.contentDocument;
			if (!idoc) break;
			ox += ir.left; oy += ir.top; x -= ir.left; y -= ir.top;
			doc = idoc; el = doc.elementFromPoint(x, y);
		} catch { break; }
	}
	if (!el) return null;
	const link = el.closest('a, [role="link"]');
	let target = link || el;
	if (link && el !== link) {
		const lr = link.getBoundingClientRect(), er = el.getBoundingClientRect();
		if (er.width * er.height > lr.width * lr.height) target = el;
	}
	const rects = target.getClientRects();
	let r = target.getBoundingClientRect();
	if (rects.length > 1 && getComputedStyle(target).display === 'inline') {
		for (const cr of rects) {
			if (x >= cr.left - 4 && x <= cr.right + 4 && y >= cr.top - 4 && y <= cr.bottom + 4) { r = cr; break; }
		}
	}
	return [r.left + ox, r.top + oy, r.width, r.height];
	"""

	private static func captureClickedElement(
		in webView: MosaicWebView, atScreenPoint screenPoint: NSPoint, relativeTo container: NSView
	) async -> (rect: CGRect, snapshot: NSImage?)? {
		guard webView.isInteractivePage, let window = webView.window else { return nil }
		let pt = webView.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
		guard webView.bounds.contains(pt) else { return nil }

		let zoom = max(0.1, webView.pageZoom)
		let topDownY = webView.isFlipped ? pt.y : (webView.bounds.height - pt.y)
		guard let raw = try? await webView.callAsyncJavaScript(
			clickedElementRectScript, arguments: ["x": pt.x / zoom, "y": topDownY / zoom], in: nil, contentWorld: .page
		) as? [Double], raw.count == 4 else { return nil }

		let (vx, topY, vw, vh) = (raw[0] * zoom, raw[1] * zoom, raw[2] * zoom, raw[3] * zoom)
		let webBounds = webView.bounds
		let rawRect = NSRect(x: vx, y: webView.isFlipped ? topY : (webBounds.height - topY - vh), width: vw, height: vh)
		let rectInWebView = (vh < 32 ? rawRect.insetBy(dx: -3, dy: -2) : rawRect).intersection(webBounds)
		guard !rectInWebView.isNull, rectInWebView.width >= 16, rectInWebView.height >= 14 else { return nil }

		let rectInContainer = container.convert(rectInWebView, from: webView)
		guard !(rectInContainer.width > container.bounds.width * 0.85 && rectInContainer.height > container.bounds.height * 0.85) else { return nil }

		let snapTopY = webView.isFlipped ? rectInWebView.minY : (webBounds.height - rectInWebView.maxY)
		let snapRect = CGRect(x: rectInWebView.minX, y: snapTopY, width: rectInWebView.width, height: rectInWebView.height)
		return (rectInContainer, await webView.snapshot(rect: snapRect))
	}
}

@MainActor
private struct PeekMorphLayer {
	let host = CALayer()
	let clip = CALayer()
	let snapLayer: CALayer?
	let webLayer: CALayer?

	var presentationFrame: CGRect? {
		clip.presentation().map { CGRect(x: $0.position.x - $0.bounds.width / 2, y: $0.position.y - $0.bounds.height / 2, width: $0.bounds.width, height: $0.bounds.height) }
	}

	init(containerBounds: CGRect, sourceSize: CGSize, webSize: CGSize, backdropColor: CGColor, sourceSnapshot: NSImage?, webSnapshot: NSImage?, scale: CGFloat) {
		host.frame = containerBounds
		host.shadowColor = NSColor.black.withAlphaComponent(0.48).cgColor
		host.shadowOpacity = 1
		host.shadowRadius = 28
		host.shadowOffset = CGSize(width: 0, height: -10)
		clip.masksToBounds = true
		clip.cornerCurve = .continuous
		clip.backgroundColor = backdropColor
		host.addSublayer(clip)
		webLayer = Self.makeContentLayer(image: webSnapshot, size: webSize, scale: scale, into: clip)
		snapLayer = Self.makeContentLayer(image: sourceSnapshot, size: sourceSize, scale: scale, into: clip)
	}

	private static func makeContentLayer(image: NSImage?, size: CGSize, scale: CGFloat, into parent: CALayer) -> CALayer? {
		guard let cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
		let layer = CALayer()
		layer.contents = cgImage
		layer.contentsScale = scale
		layer.anchorPoint = CGPoint(x: 0.5, y: 1.0)
		layer.bounds = CGRect(origin: .zero, size: size)
		parent.addSublayer(layer)
		return layer
	}

	func animate(from fromRect: CGRect, to toRect: CGRect, fromRadius: CGFloat, toRadius: CGFloat, spring: CASpringAnimation) {
		let (fromBounds, toBounds) = (CGRect(origin: .zero, size: fromRect.size), CGRect(origin: .zero, size: toRect.size))
		let (fromTop, toTop) = (CGPoint(x: fromRect.width / 2, y: fromRect.height), CGPoint(x: toRect.width / 2, y: toRect.height))
		let contentLayers = [webLayer, snapLayer].compactMap(\.self)
		let fromR = max(1, min(fromRadius, min(fromRect.width, fromRect.height) / 2))
		let toR = max(1, min(toRadius, min(toRect.width, toRect.height) / 2))
		let fromShadowPath = CGPath(roundedRect: fromRect, cornerWidth: fromR, cornerHeight: fromR, transform: nil)
		let toShadowPath = CGPath(roundedRect: toRect, cornerWidth: toR, cornerHeight: toR, transform: nil)

		CATransaction.withoutAnimation {
			host.shadowPath = toShadowPath
			clip.bounds = toBounds
			clip.position = CGPoint(x: toRect.midX, y: toRect.midY)
			clip.cornerRadius = toRadius
			for layer in contentLayers {
				let s = PeekOverlayController.topPinnedUniformScale(containerWidth: toRect.width, contentWidth: layer.bounds.width)
				layer.position = toTop
				layer.transform = CATransform3DMakeScale(s, s, 1)
			}
		}

		func add(_ layer: CALayer, _ keyPath: String, from: Any, to: Any) {
			let anim = spring.copy() as! CASpringAnimation
			anim.keyPath = keyPath; anim.fromValue = from; anim.toValue = to
			layer.add(anim, forKey: "morph.\(keyPath)")
		}
		add(host, "shadowPath", from: fromShadowPath, to: toShadowPath)
		add(clip, "bounds", from: NSValue(rect: fromBounds), to: NSValue(rect: toBounds))
		add(clip, "position", from: NSValue(point: CGPoint(x: fromRect.midX, y: fromRect.midY)), to: NSValue(point: CGPoint(x: toRect.midX, y: toRect.midY)))
		add(clip, "cornerRadius", from: fromRadius, to: toRadius)
		for layer in contentLayers {
			let fromS = PeekOverlayController.topPinnedUniformScale(containerWidth: fromRect.width, contentWidth: layer.bounds.width)
			let toS = PeekOverlayController.topPinnedUniformScale(containerWidth: toRect.width, contentWidth: layer.bounds.width)
			add(layer, "position", from: NSValue(point: fromTop), to: NSValue(point: toTop))
			add(layer, "transform.scale", from: fromS, to: toS)
		}
	}
}

@MainActor
private final class PeekBackdropView: NSView {
	var isDismissing = false
	var onDismiss: (() -> Void)?
	var onAppearanceChanged: (() -> Void)?

	override func viewDidChangeEffectiveAppearance() {
		super.viewDidChangeEffectiveAppearance(); onAppearanceChanged?()
	}

	override func hitTest(_ point: NSPoint) -> NSView? {
		isDismissing ? nil : super.hitTest(point)
	}

	override func cancelOperation(_: Any?) {
		onDismiss?()
	}

	override func mouseDown(with event: NSEvent) {
		let pt = convert(event.locationInWindow, from: nil)
		if subviews.contains(where: { $0.frame.contains(pt) }) {
			super.mouseDown(with: event)
		} else {
			onDismiss?()
		}
	}
}
