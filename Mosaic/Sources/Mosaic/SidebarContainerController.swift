import AppKit
import Sharing
import SnapKit
import QuartzCore

@MainActor
final class SidebarResizeHandleView: NSView {
	var onResize: ((CGFloat) -> Void)?
	var onResizeStateChanged: ((Bool) -> Void)?
	var onDoubleClick: (() -> Void)?
	private var dragOffset: CGFloat?
	private var isDragging = false

	override var mouseDownCanMoveWindow: Bool {
		false
	}

	override func resetCursorRects() {
		addCursorRect(bounds, cursor: .resizeLeftRight)
	}

	override func mouseDown(with event: NSEvent) {
		isDragging = false
		if event.clickCount == 2 {
			dragOffset = nil
			onDoubleClick?()
			return
		}
		dragOffset = convert(event.locationInWindow, from: nil).x - bounds.midX
	}

	override func mouseDragged(with event: NSEvent) {
		guard let superview, let dragOffset else { return }
		if !isDragging {
			isDragging = true
			onResizeStateChanged?(true)
		}
		onResize?(superview.convert(event.locationInWindow, from: nil).x - dragOffset)
	}

	override func mouseUp(with _: NSEvent) {
		dragOffset = nil
		guard isDragging else { return }
		isDragging = false
		onResizeStateChanged?(false)
	}
}

@MainActor
final class SidebarContainerController: NSObject {
	static let minSidebarWidth: CGFloat = 164
	static let maxSidebarWidth: CGFloat = 500
	static let defaultSidebarWidth: CGFloat = 228
	static let viewportBezel: CGFloat = 10
	static let slideDuration: CFTimeInterval = 0.20

	private struct SlideAnimation {
		let displayLink: CADisplayLink
		let fromProgress: CGFloat
		let toProgress: CGFloat
		let startTime: CFTimeInterval
		let duration: CFTimeInterval
		let width: CGFloat
	}

	let sidebarBackground = SpaceTintBackgroundView()
	private let sidebarContainer = HoverTrackView()
	private let hoverEdgeStrip = HoverTrackView()
	let resizeHandle = SidebarResizeHandleView()

	private let isPrivate: Bool
	private weak var window: NSWindow?
	private weak var backgroundView: NSView?
	private weak var contentHost: NSView?
	private weak var liveResizingWebView: MosaicWebView?

	private var contentLeadingConstraint: Constraint?
	private var sidebarWidthConstraint: Constraint?
	private var slideAnimation: SlideAnimation?
	private var isFloatingChrome = false
	private(set) var openProgress: CGFloat = 1
	private(set) var isHoverSidebarVisible = false

	var isAnimatingSidebar: Bool {
		slideAnimation != nil
	}

	var preventsHoverCollapse: () -> Bool = { false }
	var activeWebViewProvider: () -> MosaicWebView? = { nil }
	var onWillHideHoverSidebar: () -> Void = {}
	var onSyncViewportBackground: () -> Void = {}
	var onWillShowSidebarBackground: () -> Void = {}

	@Shared(.sidebarCollapsed) private var persistedSidebarCollapsed
	@Shared(.sidebarWidth) private var persistedSidebarWidth
	private var privateSidebarCollapsed: Bool?
	private var privateSidebarWidth: CGFloat?

	var isSidebarCollapsed: Bool {
		get { isPrivate ? (privateSidebarCollapsed ?? persistedSidebarCollapsed) : persistedSidebarCollapsed }
		set {
			if isPrivate {
				privateSidebarCollapsed = newValue
			} else {
				$persistedSidebarCollapsed.withLock { $0 = newValue }
			}
		}
	}

	var isSidebarVisible: Bool {
		!isSidebarCollapsed || isHoverSidebarVisible
	}

	private var sidebarWidth: CGFloat {
		get {
			let saved = privateSidebarWidth ?? CGFloat(persistedSidebarWidth)
			return (Self.minSidebarWidth...Self.maxSidebarWidth).contains(saved) ? saved : Self.defaultSidebarWidth
		}
		set {
			let clamped = min(Self.maxSidebarWidth, max(Self.minSidebarWidth, round(newValue)))
			if isPrivate {
				privateSidebarWidth = clamped
			} else {
				$persistedSidebarWidth.withLock { $0 = Double(clamped) }
			}
		}
	}

	private var trafficLightButtons: [NSButton] {
		window?.trafficLightButtons ?? []
	}

	init(isPrivate: Bool) {
		self.isPrivate = isPrivate
		super.init()
	}

	static func easedProgress(_ unitProgress: Double) -> CGFloat {
		let t = min(1, max(0, unitProgress))
		return CGFloat(1 - pow(1 - t, 3))
	}

	static func layoutOffsets(progress: CGFloat, width: CGFloat) -> (sidebarTx: CGFloat, contentLeading: CGFloat) {
		let p = min(1, max(0, progress))
		return (
			sidebarTx: round((p - 1) * width),
			contentLeading: round(viewportBezel + p * (width - viewportBezel))
		)
	}

	func install(in backgroundView: NSView, window: NSWindow?, contentHost: NSView, sidebarView: NSView) {
		self.window = window
		self.backgroundView = backgroundView
		self.contentHost = contentHost

		hoverEdgeStrip.isHidden = true
		hoverEdgeStrip.onHoverChanged = { [weak self] inside in
			if inside {
				self?.showHoverSidebar()
			}
		}
		sidebarContainer.wantsLayer = true
		sidebarContainer.onHoverChanged = { [weak self] inside in
			guard let self, !inside, self.isHoverSidebarVisible, !self.preventsHoverCollapse() else { return }
			self.hideHoverSidebar()
		}
		sidebarBackground.styleRounded(radius: 12, borderWidth: 0.5, clips: true)
		sidebarBackground.layer?.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
		sidebarBackground.isHidden = true
		sidebarContainer.addSubviews(sidebarBackground, sidebarView)
		sidebarBackground.pinEdges(to: sidebarContainer)
		sidebarView.pinEdges(to: sidebarContainer)
		resizeHandle.onResize = { [weak self] in self?.handleSidebarResize($0) }
		resizeHandle.onDoubleClick = { [weak self] in self?.handleSidebarResize(Self.defaultSidebarWidth) }
		resizeHandle.onResizeStateChanged = { [weak self] resizing in
			guard let self else { return }
			if resizing {
				self.beginLiveResize(self.activeWebViewProvider())
			} else {
				self.endLiveResize()
			}
		}

		backgroundView.addSubviews(sidebarContainer, contentHost, hoverEdgeStrip, resizeHandle)
		contentHost.snp.makeConstraints {
			contentLeadingConstraint = $0.leading.equalToSuperview().offset(Self.defaultSidebarWidth).constraint
			$0.trailing.top.bottom.equalToSuperview()
		}
		hoverEdgeStrip.snp.makeConstraints { $0.leading.top.bottom.equalToSuperview(); $0.width.equalTo(Self.viewportBezel) }
		sidebarContainer.snp.makeConstraints {
			$0.leading.top.bottom.equalToSuperview()
			sidebarWidthConstraint = $0.width.equalTo(Self.defaultSidebarWidth).constraint
		}
		resizeHandle.snp.makeConstraints {
			$0.leading.equalTo(sidebarContainer.snp.trailing).offset(-2)
			$0.top.bottom.equalToSuperview(); $0.width.equalTo(6)
		}
		applyCollapsed(isSidebarCollapsed, animated: false)
	}

	func toggle(canAnimate: Bool) {
		let shouldAnimate = canAnimate && !isHoverSidebarVisible
		isSidebarCollapsed.toggle()
		applyCollapsed(isSidebarCollapsed, animated: shouldAnimate)
	}

	func cancelAnimationIfNeeded() {
		guard isAnimatingSidebar || liveResizingWebView != nil else { return }
		let width = slideAnimation?.width ?? sidebarWidth
		let wasAnimating = isAnimatingSidebar
		stopSlideDisplayLink()
		if wasAnimating {
			applySidebarLayoutImmediately(isSidebarCollapsed, width: width)
		}
		endLiveResize()
	}

	func showHoverSidebar() {
		guard isSidebarCollapsed, !isHoverSidebarVisible, !isAnimatingSidebar else { return }
		isHoverSidebarVisible = true
		sidebarWidthConstraint?.update(offset: sidebarWidth)
		sidebarContainer.layer?.transform = CATransform3DIdentity
		setFloatingChrome(true)
		sidebarContainer.alphaValue = 0
		sidebarContainer.isHidden = false
		backgroundView?.layoutSubtreeIfNeeded()
		sidebarContainer.updateRoundedShadowPath(radius: 12)
		updateTrafficLightsVisibility(animated: true)
		NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.15; sidebarContainer.animator().alphaValue = 1 }
	}

	func hideHoverSidebar() {
		guard isHoverSidebarVisible else { return }
		isHoverSidebarVisible = false
		onWillHideHoverSidebar()
		sidebarContainer.isHidden = true
		setFloatingChrome(false)
		updateTrafficLightsVisibility(animated: false)
	}

	func transientUIDidDismiss() {
		if isHoverSidebarVisible, !preventsHoverCollapse(), !sidebarContainer.isMouseInside {
			hideHoverSidebar()
		}
	}

	// MARK: - Live-Resize Slide Transition & Layout

	private func setFloatingChrome(_ floating: Bool) {
		guard isFloatingChrome != floating else { return }
		isFloatingChrome = floating
		if floating {
			backgroundView?.addSubview(sidebarContainer, positioned: .above, relativeTo: hoverEdgeStrip)
			sidebarContainer.applyDropShadow(alpha: 0.42, radius: 18, offset: NSSize(width: 4, height: 0))
		} else {
			if let contentHost {
				backgroundView?.addSubview(sidebarContainer, positioned: .below, relativeTo: contentHost)
			}
			sidebarContainer.clearDropShadow()
		}
		sidebarBackground.isHidden = !floating
		if floating {
			onWillShowSidebarBackground()
		}
	}

	private func beginLiveResize(_ webView: MosaicWebView?) {
		if liveResizingWebView === webView {
			return
		}
		endLiveResize()
		guard let webView else { return }
		liveResizingWebView = webView
		webView.viewWillStartLiveResize()
	}

	private func endLiveResize() {
		guard let webView = liveResizingWebView else { return }
		liveResizingWebView = nil
		webView.viewDidEndLiveResize()
	}

	private func stopSlideDisplayLink() {
		slideAnimation?.displayLink.invalidate()
		slideAnimation = nil
	}

	private func applySlideProgress(_ progress: CGFloat, width: CGFloat) {
		let clamped = min(1, max(0, progress))
		openProgress = clamped
		let offsets = Self.layoutOffsets(progress: clamped, width: width)
		contentLeadingConstraint?.update(offset: offsets.contentLeading)
		backgroundView?.layoutSubtreeIfNeeded()
		sidebarContainer.layer?.transform = CATransform3DMakeTranslation(offsets.sidebarTx, 0, 0)
		for button in trafficLightButtons {
			button.isHidden = false
			button.alphaValue = clamped
		}
	}

	private func applySidebarLayoutImmediately(_ collapsed: Bool, width: CGFloat) {
		openProgress = collapsed ? 0 : 1
		CATransaction.withoutAnimation {
			sidebarWidthConstraint?.update(offset: width)
			contentLeadingConstraint?.update(offset: collapsed ? Self.viewportBezel : width)
			sidebarContainer.layer?.transform = CATransform3DIdentity
			sidebarContainer.alphaValue = 1
			sidebarContainer.isHidden = collapsed
			setFloatingChrome(false)
			hoverEdgeStrip.isHidden = !collapsed
			resizeHandle.isHidden = collapsed
			backgroundView?.layoutSubtreeIfNeeded()
			onSyncViewportBackground()
		}
		updateTrafficLightsVisibility(animated: false)
	}

	private func handleSidebarResize(_ rawWidth: CGFloat) {
		guard !isSidebarCollapsed, !isAnimatingSidebar, let backgroundView else { return }
		let maxAllowed = min(Self.maxSidebarWidth, max(Self.minSidebarWidth, backgroundView.bounds.width - 240))
		let clamped = min(maxAllowed, max(Self.minSidebarWidth, round(rawWidth)))
		sidebarWidth = clamped
		sidebarWidthConstraint?.update(offset: clamped)
		contentLeadingConstraint?.update(offset: clamped)
	}

	private func applyCollapsed(_ collapsed: Bool, animated: Bool) {
		if isHoverSidebarVisible {
			isHoverSidebarVisible = false
			onWillHideHoverSidebar()
		}
		let targetWidth = sidebarWidth
		let fromProgress = openProgress
		let toProgress: CGFloat = collapsed ? 0 : 1
		let delta = abs(toProgress - fromProgress)

		guard animated, delta > 0.001, window?.isVisible == true,
		      !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
		      let backgroundView, targetWidth > Self.viewportBezel,
		      backgroundView.bounds.width > targetWidth + 80 else
		{
			stopSlideDisplayLink()
			applySidebarLayoutImmediately(collapsed, width: targetWidth)
			endLiveResize()
			return
		}

		stopSlideDisplayLink()
		beginLiveResize(activeWebViewProvider())
		CATransaction.withoutAnimation {
			sidebarWidthConstraint?.update(offset: targetWidth)
			sidebarContainer.alphaValue = 1
			setFloatingChrome(false)
			hoverEdgeStrip.isHidden = true
			resizeHandle.isHidden = true
			// Position and transform before unhiding so Show never flashes at tx = 0 and Hide never blanks out.
			applySlideProgress(fromProgress, width: targetWidth)
			sidebarContainer.isHidden = false
			onSyncViewportBackground()
		}

		let link = backgroundView.displayLink(target: self, selector: #selector(handleSlideTick(_:)))
		slideAnimation = SlideAnimation(
			displayLink: link,
			fromProgress: fromProgress,
			toProgress: toProgress,
			startTime: CACurrentMediaTime(),
			duration: max(0.06, Self.slideDuration * Double(delta)),
			width: targetWidth
		)
		link.add(to: .main, forMode: .common)
	}

	@objc private func handleSlideTick(_ link: CADisplayLink) {
		guard let anim = slideAnimation else { link.invalidate(); return }
		guard window?.isVisible == true else { finishSlideAnimation(width: anim.width); return }
		let raw = (link.targetTimestamp - anim.startTime) / anim.duration
		if raw >= 1 {
			finishSlideAnimation(width: anim.width)
			return
		}
		let progress = anim.fromProgress + (anim.toProgress - anim.fromProgress) * Self.easedProgress(raw)
		CATransaction.withoutAnimation { applySlideProgress(progress, width: anim.width) }
	}

	private func finishSlideAnimation(width: CGFloat) {
		stopSlideDisplayLink()
		applySidebarLayoutImmediately(isSidebarCollapsed, width: width)
		endLiveResize()
	}

	private func updateTrafficLightsVisibility(animated: Bool) {
		let visible = isSidebarVisible
		let buttons = trafficLightButtons
		if animated {
			buttons.forEach {
				if visible, $0.isHidden {
					$0.alphaValue = 0
				}
				$0.isHidden = false
			}
			NSAnimationContext.runAnimationGroup { ctx in
				ctx.duration = 0.15
				buttons.forEach { $0.animator().alphaValue = visible ? 1 : 0 }
			} completionHandler: { [weak self] in
				MainActor.assumeIsolated {
					guard let self, !self.isSidebarVisible else { return }
					self.trafficLightButtons.forEach { $0.isHidden = true; $0.alphaValue = 1 }
				}
			}
		} else {
			buttons.forEach { $0.isHidden = !visible; $0.alphaValue = 1 }
		}
	}
}
