import AppKit
import Sharing
import SnapKit
import SwiftUI
import QuartzCore
import Dependencies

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

struct SidebarHoverTracker: Equatable, Sendable {
	static let floatingMargin: CGFloat = 5
	private(set) var armedAt: AnyClock<Duration>.Instant?

	static func isInActivationRegion(_ point: NSPoint, windowSize: NSSize, isArmed: Bool) -> Bool {
		let minX: CGFloat = isArmed ? -20 : 0
		let inLeftEdge = (minX...(isArmed ? 15 : 6)).contains(point.x) && (0...windowSize.height).contains(point.y)
		let inTopLeft = (minX...40).contains(point.x) && (max(0, windowSize.height - 20)...(windowSize.height + 15)).contains(point.y)
		return inLeftEdge || inTopLeft
	}

	static func isInKeepOpenRegion(_ point: NSPoint, windowSize: NSSize, sidebarWidth: CGFloat) -> Bool {
		(-20...(sidebarWidth + floatingMargin + 75)).contains(point.x) && (-10...(windowSize.height + 15)).contains(point.y)
	}

	mutating func reset() { armedAt = nil }

	mutating func openDeadline(
		for point: NSPoint, windowSize: NSSize, isFullScreen: Bool, now: AnyClock<Duration>.Instant
	) -> AnyClock<Duration>.Instant? {
		guard windowSize.width > 0, windowSize.height > 0,
		      Self.isInActivationRegion(point, windowSize: windowSize, isArmed: armedAt != nil) else
		{
			armedAt = nil
			return nil
		}
		let entry = armedAt ?? now
		armedAt = entry
		let stationary = now.advanced(by: .milliseconds(80))
		return isFullScreen ? stationary : min(stationary, entry.advanced(by: .milliseconds(150)))
	}
}

@MainActor
final class FloatingSidebarCardView: NSView {
	private static let cornerRadius: CGFloat = 12
	private let clipView = NSView()
	private let backgroundView = SpaceTintBackgroundView()
	private var palette: SpacePalette?

	var isFloating = false {
		didSet {
			guard isFloating != oldValue else { return }
			layer?.cornerRadius = isFloating ? Self.cornerRadius : 0
			layer?.borderWidth = isFloating ? 1 : 0
			clipView.layer?.masksToBounds = isFloating
			backgroundView.isHidden = !isFloating
			if isFloating {
				applyDropShadow(alpha: 0.20, radius: 10, offset: .zero)
				if let palette { applyPalette(palette) }
				needsLayout = true
			} else {
				clearDropShadow()
			}
		}
	}

	override init(frame: NSRect) {
		super.init(frame: frame)
		styleRounded(radius: 0)
		clipView.styleRounded(radius: Self.cornerRadius)
		backgroundView.isHidden = true
		addSubview(clipView); clipView.pinEdges(to: self)
		clipView.addSubview(backgroundView); backgroundView.pinEdges(to: clipView)
	}

	@available(*, unavailable) required init?(coder _: NSCoder) { fatalError("init(coder:) is unavailable") }

	func installContent(_ view: NSView) {
		clipView.addSubview(view); view.pinEdges(to: clipView)
	}

	override func layout() {
		super.layout()
		if isFloating { updateRoundedShadowPath(radius: Self.cornerRadius) }
	}

	func applyPalette(_ palette: SpacePalette, animatedDuration: CFTimeInterval = 0) {
		self.palette = palette
		guard isFloating else { return }
		backgroundView.applyTheme(palette, animatedDuration: animatedDuration)
		CATransaction.withoutAnimation { layer?.borderColor = palette.overlay(dark: 0.24, light: 0.14).cgColor }
	}
}

@MainActor
final class SidebarContainerController: NSObject {
	static let minSidebarWidth: CGFloat = 164
	static let maxSidebarWidth: CGFloat = 500
	static let defaultSidebarWidth: CGFloat = 228
	static let viewportBezel: CGFloat = 10
	private static let slideDuration: CFTimeInterval = 0.08
	private static let floatingSpring = Spring(response: 0.18, dampingRatio: 0.8)

	private struct SlideAnimation {
		let displayLink: CADisplayLink
		let fromProgress: CGFloat
		let toProgress: CGFloat
		let startTime: CFTimeInterval
		let duration: CFTimeInterval
		let width: CGFloat
	}

	private let clock: AnyClock<Duration>

	let sidebarContainer = FloatingSidebarCardView()
	let resizeHandle = SidebarResizeHandleView()

	private let isPrivate: Bool
	private weak var window: NSWindow?
	private weak var backgroundView: NSView?
	private weak var contentHost: NSView?
	private weak var liveResizingWebView: MosaicWebView?

	private var contentLeadingConstraint: Constraint?
	private var sidebarLeadingConstraint: Constraint?
	private var sidebarTopConstraint: Constraint?
	private var sidebarBottomConstraint: Constraint?
	private var sidebarWidthConstraint: Constraint?
	private var slideAnimation: SlideAnimation?
	private let floatingAnimation = LayerAnimationSession()
	private var hoverMonitor: Any?
	private var hoverTracker = SidebarHoverTracker()
	private var hoverOpenTask: Task<Void, Never>?
	private var hoverOpenDeadline: AnyClock<Duration>.Instant?
	private(set) var openProgress: CGFloat = 1
	private(set) var isHoverSidebarVisible = false

	var isMonitoringHover: Bool { hoverMonitor != nil }

	var isAnimatingSidebar: Bool {
		slideAnimation != nil
	}

	var preventsHoverCollapse: () -> Bool = { false }
	var activeWebViewProvider: () -> MosaicWebView? = { nil }
	var onWillHideHoverSidebar: () -> Void = {}
	var onSyncViewportBackground: () -> Void = {}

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
		@Dependency(\.continuousClock) var continuousClock
		clock = AnyClock(continuousClock)
		self.isPrivate = isPrivate
		super.init()
	}

	isolated deinit {
		syncHoverMonitoring(active: false)
	}

	static func easedProgress(_ unitProgress: Double) -> CGFloat {
		let t = min(1, max(0, unitProgress))
		return CGFloat(1 - (1 - t) * (1 - t))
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

		sidebarContainer.installContent(sidebarView)
		resizeHandle.onResize = { [weak self] in self?.handleSidebarResize($0) }
		resizeHandle.onDoubleClick = { [weak self] in self?.handleSidebarResize(Self.defaultSidebarWidth) }
		resizeHandle.onResizeStateChanged = { [weak self] resizing in
			guard let self else { return }
			resizing ? self.beginLiveResize(self.activeWebViewProvider()) : self.endLiveResize()
		}

		backgroundView.addSubviews(sidebarContainer, contentHost, resizeHandle)
		contentHost.snp.makeConstraints {
			contentLeadingConstraint = $0.leading.equalToSuperview().offset(Self.defaultSidebarWidth).constraint
			$0.trailing.top.bottom.equalToSuperview()
		}
		sidebarContainer.snp.makeConstraints {
			sidebarLeadingConstraint = $0.leading.equalToSuperview().constraint
			sidebarTopConstraint = $0.top.equalToSuperview().constraint
			sidebarBottomConstraint = $0.bottom.equalToSuperview().constraint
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

	func windowWillClose() {
		syncHoverMonitoring(active: false)
		let wasHoverVisible = isHoverSidebarVisible
		resetFloatingContainer(hidden: isSidebarCollapsed)
		if wasHoverVisible { updateTrafficLightsVisibility(animated: false) }
		cancelAnimationIfNeeded()
	}

	func windowDidBecomeKey() { syncHoverMonitoring() }

	func windowDidResignKey() {
		syncHoverMonitoring(active: false)
		if isHoverSidebarVisible, !preventsHoverCollapse() { hideHoverSidebar() }
	}

	func applyPalette(_ palette: SpacePalette, animatedDuration: CFTimeInterval = 0) {
		sidebarContainer.applyPalette(palette, animatedDuration: animatedDuration)
	}

	func showHoverSidebar(animated: Bool = true) { setHoverSidebarVisible(true, animated: animated) }
	func hideHoverSidebar(animated: Bool = true) { setHoverSidebarVisible(false, animated: animated) }

	private func setHoverSidebarVisible(_ visible: Bool, animated: Bool) {
		cancelHoverOpen()
		guard visible != isHoverSidebarVisible, !visible || (isSidebarCollapsed && !isAnimatingSidebar) else { return }
		isHoverSidebarVisible = visible
		floatingAnimation.invalidate()

		let wasHidden = sidebarContainer.isHidden
		let shouldAnimate = animated && sidebarContainer.canAnimateMotion
		if visible {
			CATransaction.withoutAnimation {
				sidebarWidthConstraint?.update(offset: sidebarWidth)
				setFloatingChrome(true)
				sidebarContainer.isHidden = false
				backgroundView?.layoutSubtreeIfNeeded()
			}
		} else {
			onWillHideHoverSidebar()
		}
		updateTrafficLightsVisibility(animated: shouldAnimate)
		guard shouldAnimate, let layer = sidebarContainer.layer else {
			if visible {
				sidebarContainer.layer?.setImmediate("transform", to: CATransform3DIdentity, key: "floatingSlide")
			} else {
				resetFloatingContainer(hidden: true)
			}
			return
		}
		let hiddenTx = -(sidebarWidth + SidebarHoverTracker.floatingMargin + 10)
		let run = {
			_ = layer.animateSpring(
				"transform.translation.x",
				from: (visible && wasHidden) ? hiddenTx : nil,
				to: visible ? CGFloat(0) : hiddenTx,
				spring: Self.floatingSpring, key: "floatingSlide"
			)
		}
		if visible { CATransaction.animate(run) }
		else { floatingAnimation.run(run) { [weak self] in self?.resetFloatingContainer(hidden: true) } }
	}

	private func resetFloatingContainer(hidden: Bool) {
		isHoverSidebarVisible = false
		floatingAnimation.invalidate()
		CATransaction.withoutAnimation {
			sidebarContainer.layer?.setImmediate("transform", to: CATransform3DIdentity, key: "floatingSlide")
			sidebarContainer.isHidden = hidden
			setFloatingChrome(false)
		}
	}

	func transientUIDidDismiss() {
		guard isHoverSidebarVisible, !preventsHoverCollapse() else { return }
		if let window, let size = backgroundView?.bounds.size,
		   SidebarHoverTracker.isInKeepOpenRegion(window.convertPoint(fromScreen: NSEvent.mouseLocation), windowSize: size, sidebarWidth: sidebarWidth)
		{
			return
		}
		hideHoverSidebar()
	}

	func handlePointerMove(_ point: NSPoint, windowSize: NSSize, isWindowActive: Bool, isFullScreen: Bool) {
		guard isSidebarCollapsed, !isAnimatingSidebar, windowSize.width > 0, windowSize.height > 0 else { return }
		if isHoverSidebarVisible {
			if !SidebarHoverTracker.isInKeepOpenRegion(point, windowSize: windowSize, sidebarWidth: sidebarWidth),
			   !preventsHoverCollapse() { hideHoverSidebar() }
			return
		}
		guard isWindowActive,
		      let deadline = hoverTracker.openDeadline(for: point, windowSize: windowSize, isFullScreen: isFullScreen, now: clock.now) else
		{
			cancelHoverOpen()
			return
		}
		guard deadline > clock.now else { showHoverSidebar(); return }
		hoverOpenDeadline = deadline
		guard hoverOpenTask == nil else { return }
		hoverOpenTask = Task { @MainActor [weak self] in
			while let self, let target = self.hoverOpenDeadline {
				if target <= self.clock.now { self.showHoverSidebar(); return }
				try? await self.clock.sleep(until: target)
				guard !Task.isCancelled else { return }
			}
		}
	}

	private func cancelHoverOpen() {
		hoverOpenTask?.cancel(); hoverOpenTask = nil; hoverOpenDeadline = nil; hoverTracker.reset()
	}

	private func syncHoverMonitoring(active: Bool? = nil) {
		guard isSidebarCollapsed, let window, active ?? window.isKeyWindow else {
			cancelHoverOpen()
			if let monitor = hoverMonitor { NSEvent.removeMonitor(monitor); hoverMonitor = nil }
			return
		}
		window.acceptsMouseMovedEvents = true
		guard hoverMonitor == nil else { return }
		hoverMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) { [weak self] event in
			guard let self, let window = self.window else { return event }
			let point = window.convertPoint(fromScreen: NSEvent.mouseLocation)
			if event.type == .leftMouseDown {
				self.cancelHoverOpen()
				if event.window === window, self.isHoverSidebarVisible,
				   !self.sidebarContainer.bounds.contains(self.sidebarContainer.convert(point, from: nil)),
				   !self.preventsHoverCollapse()
				{
					self.hideHoverSidebar()
				}
			} else {
				self.handlePointerMove(
					point,
					windowSize: self.backgroundView?.bounds.size ?? .zero,
					isWindowActive: window.isKeyWindow,
					isFullScreen: window.styleMask.contains(.fullScreen)
				)
			}
			return event
		}
	}

	// MARK: - Live-Resize Slide Transition & Layout

	private func setFloatingChrome(_ floating: Bool) {
		guard sidebarContainer.isFloating != floating else { return }
		let inset: CGFloat = floating ? SidebarHoverTracker.floatingMargin : 0
		sidebarLeadingConstraint?.update(offset: inset)
		sidebarTopConstraint?.update(offset: inset)
		sidebarBottomConstraint?.update(offset: -inset)
		if let contentHost {
			backgroundView?.addSubview(sidebarContainer, positioned: floating ? .above : .below, relativeTo: contentHost)
		}
		sidebarContainer.isFloating = floating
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
		if window?.hostsTrafficLights == true {
			for button in trafficLightButtons {
				button.isHidden = false
				button.alphaValue = clamped
			}
		}
	}

	private func applySidebarLayoutImmediately(_ collapsed: Bool, width: CGFloat) {
		openProgress = collapsed ? 0 : 1
		CATransaction.withoutAnimation {
			sidebarWidthConstraint?.update(offset: width)
			contentLeadingConstraint?.update(offset: collapsed ? Self.viewportBezel : width)
			resetFloatingContainer(hidden: collapsed)
			resizeHandle.isHidden = collapsed
			backgroundView?.layoutSubtreeIfNeeded()
			onSyncViewportBackground()
		}
		syncHoverMonitoring()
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
		cancelHoverOpen()
		if isHoverSidebarVisible {
			isHoverSidebarVisible = false
			onWillHideHoverSidebar()
		}
		let targetWidth = sidebarWidth
		let fromProgress = openProgress
		let toProgress: CGFloat = collapsed ? 0 : 1
		let delta = abs(toProgress - fromProgress)

		guard animated, delta > 0.001, sidebarContainer.canAnimateMotion,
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
			resetFloatingContainer(hidden: sidebarContainer.isHidden)
			sidebarWidthConstraint?.update(offset: targetWidth)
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
			duration: max(0.04, Self.slideDuration * Double(delta)),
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

	func updateTrafficLightsVisibility(animated: Bool) {
		let buttons = trafficLightButtons
		let visible = window?.hostsTrafficLights != true || isSidebarVisible
		if animated, window?.hostsTrafficLights == true {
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
					guard let self, self.window?.hostsTrafficLights == true, !self.isSidebarVisible else { return }
					self.trafficLightButtons.forEach { $0.isHidden = true; $0.alphaValue = 1 }
				}
			}
		} else {
			NSAnimationContext.runAnimationGroup { ctx in
				ctx.duration = 0
				buttons.forEach {
					$0.animator().alphaValue = 1
					$0.isHidden = !visible
				}
			}
		}
	}
}
