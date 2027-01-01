import AppKit
import WebKit
import WebKitSPI
import Symbols
import SnapKit
import SwiftUI
import ObjectiveC
import Dependencies
import SecurityInterface

@MainActor
extension CATransaction {
	static func withoutAnimation(_ body: () -> Void) {
		begin(); setDisableActions(true); body(); commit()
	}

	static func animate(_ body: () -> Void, onComplete: (@MainActor () -> Void)? = nil) {
		begin()
		if let onComplete {
			setCompletionBlock { MainActor.assumeIsolated(onComplete) }
		}
		body()
		commit()
	}

	static func animateAsync(timeout: Duration, _ body: () -> Void) async {
		await CallbackRace<Void>().run(timeout: timeout, fallback: ()) { finish in
			animate(body) { finish(()) }
			return nil
		}
	}
}

@MainActor
final class LayerAnimationSession {
	private var generation = 0
	private var pendingCleanup: (() -> Void)?

	func invalidate() {
		generation &+= 1
		pendingCleanup = nil
	}

	func finishPending() {
		generation &+= 1
		let cleanup = pendingCleanup
		pendingCleanup = nil
		cleanup?()
	}

	func run(_ animations: () -> Void, onComplete: @escaping @MainActor () -> Void) {
		generation &+= 1
		let gen = generation
		pendingCleanup = onComplete
		CATransaction.animate(animations) { [weak self] in
			guard let self, self.generation == gen else { return }
			self.pendingCleanup = nil
			onComplete()
		}
	}
}

@MainActor
extension CALayer {
	var isEffectivelyFlipped: Bool {
		superlayer?.isGeometryFlipped ?? isGeometryFlipped
	}

	var verticalDirection: CGFloat {
		isEffectivelyFlipped ? 1 : -1
	}

	private func commitAnimation(_ anim: CABasicAnimation, _ keyPath: String, from: Any?, to: Any, key: String?) {
		let start = from ?? presentation()?.value(forKeyPath: keyPath) ?? value(forKeyPath: keyPath)
		CATransaction.withoutAnimation { setValue(to, forKeyPath: keyPath) }
		anim.fromValue = start; anim.toValue = to
		add(anim, forKey: key ?? keyPath)
	}

	func liveScalar(_ keyPath: String, default fallback: CGFloat = 0) -> CGFloat {
		let raw = presentation()?.value(forKeyPath: keyPath) ?? value(forKeyPath: keyPath)
		return (raw as? NSNumber).map { CGFloat($0.doubleValue) } ?? fallback
	}

	var liveTranslation: CGPoint {
		let t = (presentation() ?? self).transform
		return CGPoint(x: t.m41, y: t.m42)
	}

	func animateSlide(
		from delta: CGPoint, duration: CFTimeInterval,
		timing: CAMediaTimingFunction = CAMediaTimingFunction(name: .default),
		key: String
	) {
		guard abs(delta.x) > 0.5 || abs(delta.y) > 0.5 else { return }
		animate("transform", from: CATransform3DMakeTranslation(delta.x, delta.y, 0), to: CATransform3DIdentity, duration: duration, timing: timing, key: key)
	}

	func setImmediate(_ keyPath: String, to value: Any, key: String? = nil) {
		CATransaction.withoutAnimation {
			removeAnimation(forKey: key ?? keyPath)
			setValue(value, forKeyPath: keyPath)
		}
	}

	func setAnimated(
		_ keyPath: String, from: CGFloat? = nil, to: CGFloat,
		duration: CFTimeInterval, animated: Bool,
		timing: CAMediaTimingFunction = .mosaicEaseOut, key: String? = nil
	) {
		let animKey = key ?? keyPath
		if animated, from == nil, animation(forKey: animKey) != nil,
		   let model = (value(forKeyPath: keyPath) as? NSNumber).map({ CGFloat($0.doubleValue) }),
		   abs(model - to) < 0.002 {
			return
		}
		let current = from ?? liveScalar(keyPath)
		if !animated || abs(current - to) < 0.002 {
			setImmediate(keyPath, to: to, key: animKey)
		} else {
			animate(keyPath, from: current, to: to, duration: duration, timing: timing, key: animKey)
		}
	}

	func animate(
		_ keyPath: String, from: Any? = nil, to: Any, duration: CFTimeInterval,
		delay: CFTimeInterval = 0, timing: CAMediaTimingFunction = .init(name: .easeOut), key: String? = nil
	) {
		let anim = CABasicAnimation(keyPath: keyPath)
		anim.duration = duration; anim.timingFunction = timing
		if delay > 0 {
			anim.beginTime = CACurrentMediaTime() + delay
			anim.fillMode = .backwards
		}
		commitAnimation(anim, keyPath, from: from, to: to, key: key)
	}

	func animateSpaceSlide(
		from: CGFloat, to: CGFloat,
		keyPath: String = "sublayerTransform.translation.x",
		initialVelocity: CGFloat = 0,
		key: String = "spaceSlide"
	) {
		animateSpring(keyPath, from: from, to: to, stiffness: 620, damping: 49, initialVelocity: initialVelocity, maxDuration: 0.22, key: key)
	}

	@discardableResult
	func animateSpring(
		_ keyPath: String, from: Any? = nil, to: Any, stiffness: CGFloat, damping: CGFloat,
		initialVelocity: CGFloat = 0, maxDuration: CFTimeInterval? = nil, key: String? = nil
	) -> CFTimeInterval {
		let anim = CASpringAnimation.make(keyPath: keyPath, stiffness: stiffness, damping: damping, initialVelocity: initialVelocity, maxDuration: maxDuration)
		commitAnimation(anim, keyPath, from: from, to: to, key: key)
		return anim.duration
	}

	@discardableResult
	func animateSpring(
		_ keyPath: String, from: Any? = nil, to: Any, spring: Spring,
		initialVelocity: CGFloat = 0, maxDuration: CFTimeInterval? = nil, key: String? = nil
	) -> CFTimeInterval {
		let anim = CASpringAnimation.make(
			keyPath: keyPath, mass: spring.mass, stiffness: spring.stiffness, damping: spring.damping,
			initialVelocity: initialVelocity, maxDuration: maxDuration
		)
		commitAnimation(anim, keyPath, from: from, to: to, key: key)
		return anim.duration
	}

	func animateKeyframes(
		_ keyPath: String, values: [Any], keyTimes: [NSNumber], duration: CFTimeInterval,
		timingFunctions: [CAMediaTimingFunction]? = nil, key: String
	) {
		let anim = CAKeyframeAnimation(keyPath: keyPath)
		anim.values = values; anim.keyTimes = keyTimes; anim.duration = duration; anim.timingFunctions = timingFunctions
		add(anim, forKey: key)
	}

	func animateFadeTransition(duration: CFTimeInterval, timing: CAMediaTimingFunction = .mosaicEaseOut) {
		let transition = CATransition()
		transition.type = .fade
		transition.duration = duration
		transition.timingFunction = timing
		add(transition, forKey: kCATransition)
	}

	func setSymbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor, scale: CGFloat) {
		let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight).applying(.init(paletteColors: [color]))
		guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return }
		CATransaction.withoutAnimation { contentsScale = scale; contents = symbol.layerContents(forContentsScale: scale) }
	}
}

@MainActor
extension CAMediaTimingFunction {
	static let mosaicEaseOut = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
}

extension Animation {
	static func mosaicEaseOut(duration: Double) -> Animation {
		.timingCurve(0.22, 1.0, 0.36, 1.0, duration: duration)
	}
}

extension CASpringAnimation {
	static func make(
		keyPath: String? = nil, mass: CGFloat = 1.0, stiffness: CGFloat, damping: CGFloat,
		initialVelocity: CGFloat = 0, maxDuration: CFTimeInterval? = nil
	) -> CASpringAnimation {
		let spring = CASpringAnimation(keyPath: keyPath)
		spring.mass = mass; spring.stiffness = stiffness; spring.damping = damping; spring.initialVelocity = initialVelocity
		spring.duration = maxDuration.map { min($0, spring.settlingDuration) } ?? spring.settlingDuration
		return spring
	}
}

@MainActor
final class PassthroughView: NSView {
	override func hitTest(_: NSPoint) -> NSView? {
		nil
	}
}

@MainActor
final class HoverTrackView: NSView {
	var onHoverChanged: ((Bool) -> Void)?

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect); installHoverTracking()
	}

	@available(*, unavailable) required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func mouseEntered(with _: NSEvent) {
		onHoverChanged?(true)
	}

	override func mouseExited(with _: NSEvent) {
		onHoverChanged?(false)
	}
}

@MainActor
extension NSView {
	func addSubviews(_ views: NSView...) {
		views.forEach(addSubview)
	}

	func styleRounded(
		radius: CGFloat, continuous: Bool = true, fill: NSColor? = nil,
		border: NSColor? = nil, borderWidth: CGFloat = 0, clips: Bool = false
	) {
		wantsLayer = true
		layer?.cornerRadius = radius
		if continuous {
			layer?.cornerCurve = .continuous
		}
		if let fill {
			layer?.backgroundColor = fill.cgColor
		}
		if let border {
			layer?.borderColor = border.cgColor
		}
		if borderWidth > 0 {
			layer?.borderWidth = borderWidth
		}
		if clips {
			clipsToBounds = true
		}
	}

	func mountWebViewport(_ webView: MosaicWebView, pageOverlay: PageOverlayView) {
		mountAutoresizing(webView)
		mountAutoresizing(pageOverlay)
		pageOverlay.retarget(webView)
	}

	static func makeSeparator() -> NSView {
		SeparatorView()
	}

	func pinEdges(to container: NSView, horizontal: CGFloat = 0, vertical: CGFloat = 0) {
		snp.makeConstraints {
			$0.leading.trailing.equalTo(container).inset(horizontal)
			$0.top.bottom.equalTo(container).inset(vertical)
		}
	}

	func applyDropShadow(alpha: CGFloat, radius: CGFloat, offset: NSSize) {
		wantsLayer = true
		let color = NSColor.black.withAlphaComponent(alpha)
		let s = NSShadow()
		s.shadowColor = color
		s.shadowBlurRadius = radius
		s.shadowOffset = offset
		shadow = s
		layer?.shadowColor = color.cgColor
		layer?.shadowOpacity = 1; layer?.shadowRadius = radius; layer?.shadowOffset = offset
	}

	func clearDropShadow() {
		shadow = nil
		layer?.shadowOpacity = 0
		layer?.shadowPath = nil
	}

	func updateRoundedShadowPath(radius: CGFloat) {
		guard let layer, bounds.width > 0, bounds.height > 0 else { return }
		let r = min(radius, min(bounds.width, bounds.height) / 2)
		layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil)
	}

	func mountAutoresizing(_ subview: NSView) {
		subview.removeFromSuperview()
		subview.translatesAutoresizingMaskIntoConstraints = true
		subview.autoresizingMask = [.width, .height]
		subview.frame = bounds
		addSubview(subview)
	}

	var isMouseInside: Bool {
		window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
	}

	var canAnimateMotion: Bool {
		window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
	}

	func snapshotImage() -> NSImage? {
		guard bounds.width > 0, bounds.height > 0,
		      let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
		cacheDisplay(in: bounds, to: rep)
		let image = NSImage(size: bounds.size)
		image.addRepresentation(rep)
		return image
	}

	@discardableResult
	func syncCenteredLayer(in containerBounds: NSRect) -> Bool {
		let resized = bounds.size != containerBounds.size
		if resized {
			frame = containerBounds
		}
		let center = CGPoint(x: containerBounds.midX, y: containerBounds.midY)
		if let layer, layer.anchorPoint != CGPoint(x: 0.5, y: 0.5) || layer.position != center {
			CATransaction.withoutAnimation {
				layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
				layer.position = center
			}
		}
		return resized
	}

	func installHoverTracking(owner: Any? = nil) {
		addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: owner ?? self))
	}

	func requireHorizontalSize() {
		if let stack = self as? NSStackView {
			stack.setHuggingPriority(.required, for: .horizontal)
		}
		setContentHuggingPriority(.required, for: .horizontal)
		setContentCompressionResistancePriority(.required, for: .horizontal)
	}

	func animateSlideFade(
		visible: Bool,
		offsetY: (showFrom: CGFloat, hideTo: CGFloat),
		durations: (showOpacity: CFTimeInterval, showMove: CFTimeInterval, hide: CFTimeInterval) = (0.13, 0.16, 0.10),
		animated: Bool = true,
		session: LayerAnimationSession,
		keyPrefix: String,
		onHidden: (@MainActor () -> Void)? = nil
	) {
		let wasHidden = isHidden
		session.invalidate()
		if visible { isHidden = false; superview?.layoutSubtreeIfNeeded() }
		let reset: @MainActor (Bool) -> Void = { [weak self] hidden in
			guard let self else { return }
			self.isHidden = hidden
			CATransaction.withoutAnimation {
				self.layer?.removeAnimation(forKey: "\(keyPrefix).opacity")
				self.layer?.removeAnimation(forKey: "\(keyPrefix).y")
				self.layer?.opacity = 1; self.layer?.transform = CATransform3DIdentity
			}
			if hidden { onHidden?() }
		}
		guard animated, let layer, canAnimateMotion else { reset(!visible); return }
		let timing: CAMediaTimingFunction = visible ? .mosaicEaseOut : CAMediaTimingFunction(name: .easeIn)
		let run = {
			layer.animate("opacity", from: visible && wasHidden ? Float(0) : nil, to: Float(visible ? 1 : 0), duration: visible ? durations.showOpacity : durations.hide, timing: timing, key: "\(keyPrefix).opacity")
			layer.animate("transform.translation.y", from: visible && wasHidden ? offsetY.showFrom : nil, to: visible ? CGFloat(0) : offsetY.hideTo, duration: visible ? durations.showMove : durations.hide, timing: timing, key: "\(keyPrefix).y")
		}
		if visible { CATransaction.animate(run) } else { session.run(run) { reset(true) } }
	}
}

struct HoverFillModifier<S: Shape>: ViewModifier {
	let shape: S
	let base: Double
	let hover: Double
	@State private var isHovered = false

	func body(content: Content) -> some View {
		content
			.background(shape.fill(Color.primary.opacity(isHovered ? hover : base)))
			.onHover { isHovered = $0 }
	}
}

struct PressScaleButtonStyle: ButtonStyle {
	var pressedScale: CGFloat = 0.974
	@Environment(\.accessibilityReduceMotion) private var reduceMotion

	func makeBody(configuration: Configuration) -> some View {
		configuration.label
			.scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1.0)
			.animation(reduceMotion ? nil : .spring(duration: 0.16, bounce: 0.2), value: configuration.isPressed)
	}
}

extension View {
	func hoverFill<S: Shape>(in shape: S, base: Double = 0, hover: Double) -> some View {
		modifier(HoverFillModifier(shape: shape, base: base, hover: hover))
	}
}

struct NSViewAnchor: NSViewRepresentable {
	private final class PassthroughView: NSView {
		override func hitTest(_: NSPoint) -> NSView? { nil }
	}

	let onAttach: @MainActor (NSView) -> Void

	func makeNSView(context _: Context) -> NSView {
		let view = PassthroughView()
		onAttach(view)
		return view
	}

	func updateNSView(_ view: NSView, context _: Context) {
		onAttach(view)
	}
}

@MainActor
extension NSStackView {
	static func make(
		_ orientation: NSUserInterfaceLayoutOrientation, spacing: CGFloat,
		alignment: NSLayoutConstraint.Attribute = .centerY,
		distribution: NSStackView.Distribution = .gravityAreas, views: [NSView] = []
	) -> NSStackView {
		let stack = NSStackView(views: views)
		stack.orientation = orientation; stack.spacing = spacing; stack.alignment = alignment; stack.distribution = distribution
		return stack
	}

	func clearArrangedSubviews() {
		for subview in arrangedSubviews {
			removeArrangedSubview(subview); subview.removeFromSuperview()
		}
	}
}

@MainActor
extension NSTextField {
	func configureLabel(
		size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor? = nil,
		lineBreak: NSLineBreakMode? = nil, compressible: Bool = false
	) {
		font = .systemFont(ofSize: size, weight: weight)
		if let color {
			textColor = color
		}
		if let lineBreak {
			lineBreakMode = lineBreak
		}
		if compressible {
			setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		}
	}

	func updateTrailingFade(mask: CAGradientLayer, fadeWidth: CGFloat = 18, clearTrailing: CGFloat = 0) {
		let (width, visible) = (bounds.width, max(0, bounds.width - clearTrailing))
		guard width > 0, intrinsicContentSize.width > visible + 1 else { layer?.mask = nil; return }
		CATransaction.withoutAnimation {
			mask.frame = bounds
			mask.locations = [0, NSNumber(value: Double(max(0, (visible - fadeWidth) / width))), NSNumber(value: Double(visible / width)), 1]
			layer?.mask = mask
		}
	}
}

extension CAGradientLayer {
	static func makeTrailingFadeMask() -> CAGradientLayer {
		let layer = CAGradientLayer()
		layer.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor, NSColor.clear.cgColor]
		layer.startPoint = CGPoint(x: 0, y: 0.5); layer.endPoint = CGPoint(x: 1, y: 0.5)
		return layer
	}
}

@MainActor
extension WKWebView {
	func reloadOrStop() {
		if isLoading {
			stopLoading()
		} else {
			reload()
		}
	}

	@discardableResult
	func loadNavigableURL(_ url: URL) -> WKNavigation? {
		url.isFileURL ? loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent()) : load(URLRequest(url: url))
	}
}

@MainActor
extension MosaicWebView {
	func observeOnMain<V: Sendable>(
		_ keyPath: KeyPath<MosaicWebView, V>, options: NSKeyValueObservingOptions = [.new],
		_ handler: @escaping @MainActor (MosaicWebView, V?, V?) -> Void
	) -> NSKeyValueObservation {
		observe(keyPath, options: options) { view, change in
			let (oldValue, newValue) = (change.oldValue, change.newValue)
			MainActor.assumeIsolated { handler(view, oldValue, newValue) }
		}
	}

	func snapshot(rect: CGRect? = nil, width: CGFloat? = nil, afterScreenUpdates: Bool = false) async -> NSImage? {
		guard isInteractivePage, bounds.width > 0, bounds.height > 0 else { return nil }
		let config = WKSnapshotConfiguration()
		if let rect {
			config.rect = rect
		}
		if let width, width > 0 {
			config.snapshotWidth = NSNumber(value: Double(width))
		}
		config.afterScreenUpdates = afterScreenUpdates
		return try? await takeSnapshot(configuration: config)
	}
}

@MainActor
func withTimeout<T>(_ duration: Duration, operation: @escaping @MainActor () async -> T?) async -> T? {
	await CallbackRace<T?>().run(timeout: duration, fallback: nil) { finish in
		let task = Task { @MainActor in
			finish(await operation())
		}
		return { task.cancel() }
	}
}

@MainActor
private final class SeparatorView: NSView {
	override init(frame: NSRect) {
		super.init(frame: frame); wantsLayer = true
	}

	@available(*, unavailable) required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override var wantsUpdateLayer: Bool {
		true
	}

	override func updateLayer() {
		layer?.backgroundColor = NSColor.separatorColor.cgColor
	}
}

@MainActor
class ClickableView: NSView {
	var isEnabled = true {
		didSet {
			if !isEnabled {
				isPressed = false; mouseDownPoint = nil; setHovered(false)
			}
		}
	}

	var onClick: (() -> Void)?
	var onHoverChanged: ((Bool) -> Void)?
	var onPressChanged: ((Bool) -> Void)?
	var onBeginDrag: ((NSEvent) -> Bool)?
	var dragThreshold: CGFloat = 4
	var baseFill: NSColor? {
		didSet { updateHoverFill() }
	}

	var hoverFill: NSColor? {
		didSet { updateHoverFill() }
	}

	var absorbsChildClicks = false
	var contextMenuProvider: (() -> NSMenu?)?
	private(set) var isHovered = false
	private(set) var isPressed = false
	private var mouseDownPoint: NSPoint?

	init(frame frameRect: NSRect = .zero, installsHover: Bool = true) {
		super.init(frame: frameRect)
		if installsHover {
			installHoverTracking()
		}
	}

	@available(*, unavailable) required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override var mouseDownCanMoveWindow: Bool {
		false
	}

	func configureAsAccessibleButton(label: String) {
		absorbsChildClicks = true
		setAccessibilityElement(true)
		setAccessibilityRole(.button)
		setAccessibilityLabel(label)
	}

	override func accessibilityPerformPress() -> Bool {
		guard isEnabled else { return false }
		onClick?()
		return true
	}

	override func hitTest(_ point: NSPoint) -> NSView? {
		guard isEnabled, !isHidden else { return nil }
		if absorbsChildClicks {
			return bounds.contains(convert(point, from: superview)) ? self : nil
		}
		return super.hitTest(point)
	}

	override func menu(for _: NSEvent) -> NSMenu? {
		isEnabled ? contextMenuProvider?() : nil
	}

	func hoverDidChange() {}

	private func updateHoverFill() {
		guard hoverFill != nil || baseFill != nil else { return }
		layer?.backgroundColor = ((isHovered ? hoverFill : baseFill) ?? baseFill ?? .clear).cgColor
	}

	func setHovered(_ hovered: Bool) {
		guard isHovered != hovered else { return }
		isHovered = hovered
		if !hovered, isPressed {
			isPressed = false; onPressChanged?(false)
		}
		updateHoverFill()
		hoverDidChange()
		onHoverChanged?(hovered)
	}

	func syncHover() {
		setHovered(isMouseInside)
	}

	override func mouseDown(with event: NSEvent) {
		guard isEnabled else { return }
		if event.modifierFlags.contains(.control) {
			super.mouseDown(with: event); return
		}
		mouseDownPoint = convert(event.locationInWindow, from: nil)
		isPressed = true; onPressChanged?(true)
	}

	override func mouseDragged(with event: NSEvent) {
		guard isEnabled, let start = mouseDownPoint else { return }
		let cur = convert(event.locationInWindow, from: nil)
		guard let onBeginDrag else {
			let inside = bounds.contains(cur)
			if isPressed != inside {
				isPressed = inside; onPressChanged?(inside)
			}
			return
		}
		guard hypot(cur.x - start.x, cur.y - start.y) >= dragThreshold else { return }
		mouseDownPoint = nil
		if isPressed {
			isPressed = false; onPressChanged?(false)
		}
		if onBeginDrag(event) {
			setHovered(false)
		}
	}

	override func mouseUp(with event: NSEvent) {
		let shouldClick = isEnabled && mouseDownPoint != nil
		mouseDownPoint = nil
		if isPressed {
			isPressed = false; onPressChanged?(false)
		}
		if shouldClick, bounds.contains(convert(event.locationInWindow, from: nil)) {
			onClick?()
		}
	}

	override func mouseEntered(with _: NSEvent) {
		setHovered(true)
	}

	override func mouseExited(with _: NSEvent) {
		setHovered(false)
	}
}

@MainActor
private final class PassthroughImageView: NSImageView {
	override func hitTest(_: NSPoint) -> NSView? {
		nil
	}
}

@MainActor
final class EmojiPickerAnchorView: NSView, @MainActor NSTextInputClient {
	weak var anchorView: NSView?
	var onInsert: ((String) -> Void)?
	var onDelete: (() -> Void)?
	var onSubmit: (() -> Void)?
	var onCancel: (() -> Void)?
	var onActiveChanged: ((Bool) -> Void)?

	private(set) var isActive = false {
		didSet {
			guard isActive != oldValue else { return }
			onActiveChanged?(isActive)
		}
	}

	override var acceptsFirstResponder: Bool {
		isActive
	}

	override func hitTest(_: NSPoint) -> NSView? {
		nil
	}

	func presentCharacterPalette(relativeTo anchor: NSView? = nil, deferOrderFront: Bool = false) {
		if let anchor {
			anchorView = anchor
		}
		isActive = true
		window?.makeFirstResponder(self)
		if deferOrderFront {
			Task { @MainActor [weak self] in
				guard let self, self.isActive, self.window?.firstResponder === self else { return }
				NSApp.orderFrontCharacterPalette(self)
			}
		} else {
			NSApp.orderFrontCharacterPalette(self)
		}
	}

	func dismiss() {
		guard isActive else { return }
		isActive = false
		if window?.firstResponder === self {
			window?.makeFirstResponder(nil)
		}
	}

	override func resignFirstResponder() -> Bool {
		let resigned = super.resignFirstResponder()
		if resigned {
			isActive = false
		}
		return resigned
	}

	override func keyDown(with event: NSEvent) {
		interpretKeyEvents([event])
	}

	func insertText(_ string: Any, replacementRange _: NSRange) {
		let raw = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
		if let first = raw.trimmed.first {
			onInsert?(String(first))
		}
	}

	override func doCommand(by selector: Selector) {
		if selector == #selector(NSResponder.deleteBackward(_:)) || selector == #selector(NSResponder.deleteForward(_:)) {
			onDelete?(); return
		}
		if selector == #selector(NSResponder.cancelOperation(_:)) {
			dismiss(); onCancel?(); return
		}
		if selector == #selector(NSResponder.insertNewline(_:)) {
			onSubmit?(); return
		}
		super.doCommand(by: selector)
	}

	func setMarkedText(_: Any, selectedRange _: NSRange, replacementRange _: NSRange) {}
	func unmarkText() {}
	func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
	func markedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
	func hasMarkedText() -> Bool { false }
	func attributedSubstring(forProposedRange _: NSRange, actualRange _: NSRangePointer?) -> NSAttributedString? { nil }
	func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
	func characterIndex(for _: NSPoint) -> Int { 0 }
	func firstRect(forCharacterRange _: NSRange, actualRange _: NSRangePointer?) -> NSRect {
		let target = anchorView ?? self
		return target.window?.convertToScreen(target.convert(target.bounds, to: nil)) ?? .zero
	}
}

@MainActor
final class HoverIconButton: NSButton {
	enum PressEffect: Equatable {
		case none, scaleDown, nudgeLeft, nudgeRight, rotateClockwise
	}

	struct PressSpec: Equatable {
		let keyPath: String?
		let value: CGFloat
		let scale: CGFloat
	}

	var baseFill: NSColor? {
		didSet { updateHoverFill() }
	}

	var hoverFill: NSColor? {
		didSet { updateHoverFill() }
	}

	var onLongPress: (() -> Void)?
	var onHoverChanged: ((Bool) -> Void)?
	var contextMenuProvider: (() -> NSMenu?)?
	var pressEffect: PressEffect = .none {
		didSet {
			guard pressEffect != oldValue else { return }
			setIconPressed(false)
			if pressEffect != .none {
				ensureIconView()
			}
		}
	}

	var isPressEffectSuppressed = false {
		didSet {
			if isPressEffectSuppressed {
				setIconPressed(false)
			}
		}
	}

	var enablesCheckmarkFeedback = false {
		didSet {
			if enablesCheckmarkFeedback {
				ensureCheckmarkView()
			}
		}
	}

	private var isHovered = false
	private var isIconPressed = false
	private var isShowingCheckmark = false
	private var iconView: PassthroughImageView?
	private var checkmarkView: PassthroughImageView?
	private var checkmarkTask: Task<Void, Never>?

	init(cornerRadius: CGFloat = 7, continuous: Bool = true) {
		super.init(frame: .zero)
		styleRounded(radius: cornerRadius, continuous: continuous)
		installHoverTracking()
	}

	@available(*, unavailable) required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override var alignmentRectInsets: NSEdgeInsets {
		NSEdgeInsets()
	}

	override var image: NSImage? {
		get { iconView != nil ? iconView?.image : super.image }
		set {
			if let iconView {
				iconView.image = newValue
			} else {
				super.image = newValue
			}
		}
	}

	override var symbolConfiguration: NSImage.SymbolConfiguration? {
		didSet { iconView?.symbolConfiguration = symbolConfiguration; checkmarkView?.symbolConfiguration = symbolConfiguration }
	}

	override var contentTintColor: NSColor? {
		didSet { applyIconTint() }
	}

	override var imageScaling: NSImageScaling {
		didSet { iconView?.imageScaling = imageScaling }
	}

	override var isEnabled: Bool {
		didSet {
			iconView?.isEnabled = isEnabled
			if !isEnabled {
				setIconPressed(false)
			}
			updateHoverFill()
		}
	}

	override func menu(for _: NSEvent) -> NSMenu? {
		isEnabled ? contextMenuProvider?() : nil
	}

	override func layout() {
		super.layout()
		syncIconLayers()
	}

	private var restIconOpacity: Float {
		guard let rgb = contentTintColor?.usingColorSpace(.sRGB), rgb.alphaComponent < 0.99 else { return 1 }
		return Float(rgb.alphaComponent)
	}

	private func applyIconTint() {
		if let iconView {
			if let rgb = contentTintColor?.usingColorSpace(.sRGB), rgb.alphaComponent < 0.99 {
				iconView.contentTintColor = rgb.withAlphaComponent(1)
				if !isShowingCheckmark {
					iconView.layer?.opacity = isIconPressed ? 1 : Float(rgb.alphaComponent)
				}
			} else {
				iconView.contentTintColor = contentTintColor
				if !isShowingCheckmark {
					iconView.layer?.opacity = 1
				}
			}
		}
		checkmarkView?.contentTintColor = contentTintColor
	}

	@discardableResult
	private func ensureIconView() -> PassthroughImageView {
		if let iconView {
			return iconView
		}
		let iv = PassthroughImageView()
		iv.wantsLayer = true
		iv.imageAlignment = .alignCenter
		iv.image = super.image
		iv.symbolConfiguration = super.symbolConfiguration
		iv.imageScaling = super.imageScaling
		iv.isEnabled = super.isEnabled
		super.image = nil
		addSubview(iv)
		iconView = iv
		applyIconTint()
		syncIconLayers()
		return iv
	}

	@discardableResult
	private func ensureCheckmarkView() -> PassthroughImageView {
		ensureIconView()
		if let checkmarkView {
			return checkmarkView
		}
		let cv = PassthroughImageView()
		cv.wantsLayer = true
		cv.imageAlignment = .alignCenter
		cv.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied")
		cv.symbolConfiguration = symbolConfiguration
		cv.contentTintColor = contentTintColor
		cv.addSymbolEffect(.drawOff, animated: false)
		addSubview(cv)
		checkmarkView = cv
		syncIconLayers()
		return cv
	}

	private func syncIconLayers() {
		for subview in [iconView, checkmarkView].compactMap(\.self) {
			subview.syncCenteredLayer(in: bounds)
		}
	}

	private func updateHoverFill() {
		guard hoverFill != nil || baseFill != nil else { return }
		let fill = (isHovered && isEnabled ? hoverFill : nil) ?? baseFill
		layer?.backgroundColor = (fill ?? .clear).cgColor
	}

	static func pressAnimationSpec(for effect: PressEffect, pressed: Bool, isGeometryFlipped: Bool) -> PressSpec? {
		let scale: CGFloat = pressed ? 0.95 : 1.0
		switch effect {
			case .none: return nil
			case .scaleDown: return PressSpec(keyPath: nil, value: 0, scale: scale)
			case .nudgeLeft: return PressSpec(keyPath: "transform.translation.x", value: pressed ? -2.75 : 0, scale: scale)
			case .nudgeRight: return PressSpec(keyPath: "transform.translation.x", value: pressed ? 2.75 : 0, scale: scale)
			case .rotateClockwise:
				return PressSpec(keyPath: "transform.rotation.z", value: pressed ? (isGeometryFlipped ? 1 : -1) * (.pi / 2) : 0, scale: scale)
		}
	}

	private func setIconPressed(_ pressed: Bool) {
		let effective = pressed && !isPressEffectSuppressed && !isShowingCheckmark && pressEffect != .none
		guard effective != isIconPressed else { return }
		isIconPressed = effective
		guard let layer = iconView?.layer else { return }
		syncIconLayers()
		guard let spec = Self.pressAnimationSpec(for: pressEffect, pressed: effective, isGeometryFlipped: layer.isEffectivelyFlipped) else { return }
		let targetOpacity: Float = effective ? 1.0 : restIconOpacity
		if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
			CATransaction.withoutAnimation {
				if let keyPath = spec.keyPath {
					layer.setValue(spec.value, forKeyPath: keyPath)
				}
				layer.setValue(spec.scale, forKeyPath: "transform.scale")
				layer.opacity = targetOpacity
			}
		} else if pressEffect == .rotateClockwise {
			if let keyPath = spec.keyPath {
				layer.animateSpring(keyPath, to: spec.value, stiffness: 450, damping: 26.5, maxDuration: 0.45, key: "iconPressMove")
			}
			layer.animateSpring("transform.scale", to: spec.scale, stiffness: 450, damping: 26.5, maxDuration: 0.45, key: "iconPressScale")
			layer.animate("opacity", to: targetOpacity, duration: 0.15, timing: .init(name: .easeInEaseOut), key: "iconPressOpacity")
		} else {
			let duration: CFTimeInterval = pressEffect == .scaleDown ? 0.12 : 0.15
			let timing = CAMediaTimingFunction(name: .easeInEaseOut)
			if let keyPath = spec.keyPath {
				layer.animate(keyPath, to: spec.value, duration: duration, timing: timing, key: "iconPressMove")
			}
			layer.animate("transform.scale", to: spec.scale, duration: duration, timing: timing, key: "iconPressScale")
			layer.animate("opacity", to: targetOpacity, duration: duration, timing: timing, key: "iconPressOpacity")
		}
		CATransaction.flush()
	}

	func playCheckmarkDraw() {
		let iconView = ensureIconView()
		let checkmarkView = ensureCheckmarkView()
		layoutSubtreeIfNeeded()
		syncIconLayers()
		checkmarkTask?.cancel()
		let animated = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
		let wasShowing = isShowingCheckmark
		isShowingCheckmark = true

		if wasShowing {
			checkmarkView.addSymbolEffect(.drawOff, animated: false)
		} else if let layer = iconView.layer {
			if animated {
				let easeIn = CAMediaTimingFunction(name: .easeIn)
				layer.animate("transform.scale", to: CGFloat(0.08), duration: 0.11, timing: easeIn, key: "iconPressScale")
				layer.animate("opacity", to: Float(0), duration: 0.11, timing: easeIn, key: "iconPressOpacity")
			} else {
				CATransaction.withoutAnimation { layer.setValue(CGFloat(1), forKeyPath: "transform.scale"); layer.opacity = 0 }
			}
		}

		checkmarkTask = Task { @MainActor [weak self, weak iconView, weak checkmarkView] in
			if animated {
				try? await Task.sleep(for: .milliseconds(wasShowing ? 35 : 165))
			}
			guard !Task.isCancelled, let self, let iconView, let checkmarkView else { return }
			checkmarkView.addSymbolEffect(.drawOn, options: .speed(1.8), animated: animated)
			try? await Task.sleep(for: .milliseconds(900))
			guard !Task.isCancelled else { return }
			checkmarkView.addSymbolEffect(.drawOff.reversed, options: .speed(2.0), animated: animated)
			if animated {
				try? await Task.sleep(for: .milliseconds(140))
			}
			guard !Task.isCancelled else { return }
			if let layer = iconView.layer {
				if animated {
					layer.animateSpring("transform.scale", from: CGFloat(0.05), to: CGFloat(1), stiffness: 630, damping: 32, maxDuration: 0.42, key: "iconPressScale")
					layer.animate("opacity", from: Float(0), to: self.restIconOpacity, duration: 0.11, timing: .init(name: .easeOut), key: "iconPressOpacity")
				} else {
					CATransaction.withoutAnimation { layer.setValue(CGFloat(1), forKeyPath: "transform.scale"); layer.opacity = self.restIconOpacity }
				}
			}
			self.isShowingCheckmark = false
		}
	}

	override func mouseEntered(with _: NSEvent) {
		isHovered = true; updateHoverFill(); onHoverChanged?(true)
	}

	override func mouseExited(with _: NSEvent) {
		isHovered = false; updateHoverFill(); onHoverChanged?(false)
	}

	func syncHover() {
		let inside = isMouseInside
		if isHovered != inside { isHovered = inside; updateHoverFill(); onHoverChanged?(inside) }
	}

	override func mouseDown(with event: NSEvent) {
		guard isEnabled, onLongPress != nil || pressEffect != .none else { super.mouseDown(with: event); return }
		isHighlighted = true
		setIconPressed(true)
		defer { isHighlighted = false; setIconPressed(false); isHovered = isMouseInside; updateHoverFill() }
		let deadline = onLongPress != nil ? Date(timeIntervalSinceNow: 0.32) : .distantFuture
		while let next = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged], until: deadline, inMode: .eventTracking, dequeue: true) {
			let inside = bounds.contains(convert(next.locationInWindow, from: nil))
			isHighlighted = inside
			setIconPressed(inside)
			if next.type == .leftMouseUp {
				setIconPressed(false)
				if inside {
					sendAction(action, to: target)
				}
				return
			}
		}
		if let onLongPress, isMouseInside {
			setIconPressed(false)
			onLongPress()
		}
	}
}

@MainActor
final class PinnedExtensionsBarView: NSStackView {
	private var buttons: [(id: UUID, button: HoverIconButton)] = []

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		orientation = .horizontal; spacing = 2; alignment = .centerY; distribution = .gravityAreas
		setHuggingPriority(.required, for: .horizontal)
		isHidden = true
	}

	@available(*, unavailable) required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	func update(
		extensionManager: ExtensionManager?, profileID: UUID, activeTabID: UUID?, isVisible: Bool = true,
		cornerRadius: CGFloat = 6, buttonSize: CGSize = CGSize(width: 24, height: 24),
		hoverFill: NSColor, fallbackTint: NSColor,
		onOpenSidebar: (@MainActor (UUID) -> Void)? = nil,
		onTrigger: @escaping @MainActor (UUID, HoverIconButton) -> Void
	) {
		guard isVisible, let extensionManager else {
			if !buttons.isEmpty {
				clearArrangedSubviews(); buttons.removeAll()
			}
			isHidden = true
			return
		}
		let pinned = extensionManager.toolbarItems(for: profileID, activeTabID: activeTabID, pinnedOnly: true)
		isHidden = pinned.isEmpty
		if pinned.map(\.id) == buttons.map(\.id) {
			for (entry, item) in zip(buttons, pinned) {
				Self.configure(entry.button, item: item, hoverFill: hoverFill, fallbackTint: fallbackTint)
			}
			return
		}
		clearArrangedSubviews()
		buttons.removeAll(keepingCapacity: true)
		for item in pinned {
			let btn = HoverIconButton(cornerRadius: cornerRadius)
			btn.configureIcon(pointSize: 12.5, weight: .regular, size: nil) { [weak btn] in
				if let btn {
					onTrigger(item.id, btn)
				}
			}
			btn.imageScaling = .scaleProportionallyDown
			btn.snp.makeConstraints { $0.width.equalTo(buttonSize.width); $0.height.equalTo(buttonSize.height) }
			Self.configure(btn, item: item, hoverFill: hoverFill, fallbackTint: fallbackTint)
			btn.contextMenuProvider = { [weak extensionManager] in
				let menu = NSMenu()
				menu.addAction("Unpin from Address Bar") { extensionManager?.setPinned(item.id, isPinned: false) }
				if item.hasOptionsPage {
					menu.addAction("Options…") { Task { await extensionManager?.openOptionsPage(for: item.id) } }
				}
				if item.hasSidebar, let onOpenSidebar {
					menu.addAction("Open Side Panel") { onOpenSidebar(item.id) }
				}
				menu.addItem(.separator())
				menu.addAction("Manage Extensions…") { AppAction.showExtensionsSettings.send() }
				return menu
			}
			addArrangedSubview(btn)
			buttons.append((item.id, btn))
		}
	}

	private static func configure(_ button: HoverIconButton, item: ExtensionToolbarItem, hoverFill: NSColor, fallbackTint: NSColor) {
		button.toolTip = item.label
		button.hoverFill = hoverFill
		if let icon = item.icon?.copy() as? NSImage {
			icon.size = NSSize(width: 14, height: 14)
			button.image = icon
			button.contentTintColor = nil
		} else {
			button.image = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: item.label)
			button.contentTintColor = fallbackTint
		}
	}
}

@MainActor
struct TrafficLightBarAligner {
	var topConstraint: Constraint?
	var leadingConstraint: Constraint?
	var lastTop: CGFloat
	var lastLeading: CGFloat
	private let initialTop: CGFloat

	init(initialTop: CGFloat, initialLeading: CGFloat) {
		self.initialTop = initialTop
		lastTop = initialTop
		lastLeading = initialLeading
	}

	mutating func align(in view: NSView, barHeight: CGFloat, minTop: CGFloat, leadingGap: CGFloat, fullScreenLeading: CGFloat) {
		guard let window = view.window, view.bounds.height > 0 else { return }
		guard window.hostsTrafficLights else {
			apply(top: initialTop, leading: fullScreenLeading)
			return
		}
		guard let close = window.standardWindowButton(.closeButton), close.bounds.height > 0 else { return }
		let windowFromTop = window.frame.height - close.convert(close.bounds, to: nil).midY
		guard (0...max(barHeight, window.frame.height - window.contentLayoutRect.maxY)).contains(windowFromTop) else { return }
		let closeMidY = view.convert(close.bounds, from: close).midY
		let fromTop = view.isFlipped ? closeMidY : (view.bounds.maxY - closeMidY)
		let leading = window.standardWindowButton(.zoomButton).flatMap { zoom -> CGFloat? in
			guard zoom.bounds.width > 0 else { return nil }
			let windowLeading = max(78, round(zoom.convert(zoom.bounds, to: nil).maxX + leadingGap))
			return max(0, round(view.convert(NSPoint(x: windowLeading, y: 0), from: nil).x))
		}
		apply(top: max(minTop, round(fromTop - barHeight / 2)), leading: leading)
	}

	private mutating func apply(top: CGFloat, leading: CGFloat?) {
		if abs(top - lastTop) > 0.5 { lastTop = top; topConstraint?.update(offset: top) }
		if let leading, abs(leading - lastLeading) > 0.5 { lastLeading = leading; leadingConstraint?.update(offset: leading) }
	}
}

private nonisolated(unsafe) var controlActionKey: UInt8 = 0

@MainActor
private final class ActionClosure: NSObject {
	let handler: @MainActor () -> Void
	init(_ handler: @escaping @MainActor () -> Void) {
		self.handler = handler
	}

	@objc func invoke() {
		handler()
	}
}

@MainActor
private final class ShareSubmenuDelegate: NSObject, NSMenuDelegate {
	static let menuSelector = NSSelectorFromString("menu")
	private let picker: NSSharingServicePicker
	private var populated = false

	init(picker: NSSharingServicePicker) {
		self.picker = picker
	}

	func menuNeedsUpdate(_ menu: NSMenu) {
		guard !populated else { return }
		populated = true
		guard let source = picker.perform(Self.menuSelector)?.takeUnretainedValue() as? NSMenu else { return }
		let items = source.items
		source.removeAllItems()
		for item in items {
			menu.addItem(item)
		}
	}
}

@MainActor
extension NSControl {
	func onAction(_ handler: @escaping @MainActor () -> Void) {
		let box = ActionClosure(handler)
		target = box; action = #selector(ActionClosure.invoke)
		objc_setAssociatedObject(self, &controlActionKey, box, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
	}
}

@MainActor
extension NSMenu {
	@discardableResult
	func addAction(_ title: String, handler: @escaping @MainActor () -> Void) -> NSMenuItem {
		let item = NSMenuItem.makeAction(title, handler: handler)
		addItem(item)
		return item
	}

	@discardableResult
	func addShareMenuItem(for items: [Any], enabled: Bool = true) -> NSMenuItem {
		let item = NSMenuItem.makeShareItem(for: items, enabled: enabled)
		addItem(item)
		return item
	}

	static func makeProfileMenu(
		profiles: [Profile],
		selectedID: UUID?,
		onSelect: @escaping @MainActor (UUID) -> Void
	) -> NSMenu {
		let menu = NSMenu()
		for profile in profiles {
			let profileID = profile.id
			let item = menu.addAction(profile.name) { onSelect(profileID) }
			item.state = profileID == selectedID ? .on : .off
		}
		menu.addItem(.separator())
		menu.addAction("New Profile…") { AppAction.showProfilesSettings.send() }
		return menu
	}
}

@MainActor
extension NSMenuItem {
	static func makeAction(
		_ title: String,
		symbol: String? = nil,
		enabled: Bool = true,
		handler: @escaping @MainActor () -> Void
	) -> NSMenuItem {
		let box = ActionClosure(handler)
		let item = NSMenuItem(title: title, action: #selector(ActionClosure.invoke), keyEquivalent: "")
		item.target = box
		item.isEnabled = enabled
		if let symbol {
			item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
		}
		objc_setAssociatedObject(item, &controlActionKey, box, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
		return item
	}

	static func makeShareItem(for items: [Any], enabled: Bool = true) -> NSMenuItem {
		let item = NSMenuItem(title: "Share", action: nil, keyEquivalent: "")
		item.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "Share")
		guard enabled, !items.isEmpty else {
			item.isEnabled = false
			return item
		}
		let sanitizedItems = items.map { ($0 as? URL)?.sanitizedForCopying ?? $0 }
		let picker = NSSharingServicePicker(items: sanitizedItems)
		guard picker.responds(to: ShareSubmenuDelegate.menuSelector) else {
			let fallback = picker.standardShareMenuItem
			fallback.title = "Share"
			return fallback
		}
		let submenu = NSMenu(title: "Share")
		let delegate = ShareSubmenuDelegate(picker: picker)
		submenu.delegate = delegate
		objc_setAssociatedObject(submenu, &controlActionKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
		item.submenu = submenu
		return item
	}

	func setVisibleImage(_ image: NSImage?, size: NSSize? = nil) {
		guard let image else { self.image = nil; return }
		if let size, image.size != size {
			let rendered = NSImage(size: size, flipped: false) { image.draw(in: $0); return true }
			rendered.isTemplate = image.isTemplate
			self.image = rendered
		} else {
			self.image = image
		}
		preferredImageVisibility = .visible
	}
}

@MainActor
extension NSAlert {
	enum DownloadInterruptAction {
		case quit, restart, closeIncognitoWindow
	}

	static func downloadInterrupt(count: Int, action: DownloadInterruptAction) -> NSAlert {
		let (title, gerund, confirm): (String, String, String) = switch action {
			case .quit: ("Are you sure you want to quit Mosaic?", "Quitting Mosaic", "Quit")
			case .restart: ("Are you sure you want to restart Mosaic?", "Restarting Mosaic", "Restart")
			case .closeIncognitoWindow: ("Are you sure you want to close this Incognito window?", "Closing this window", "Close Window")
		}
		let message = count == 1
			? "1 download is in progress. \(gerund) will cancel it."
			: "\(count) downloads are in progress. \(gerund) will cancel them."
		return make(title: title, message: message, style: .warning, buttons: [confirm, "Cancel"], destructiveFirst: true)
	}

	static func make(
		title: String, message: String = "", style: Style = .informational,
		buttons: [String] = ["OK"], destructiveFirst: Bool = false, accessoryView: NSView? = nil
	) -> NSAlert {
		let alert = NSAlert()
		alert.alertStyle = style; alert.messageText = title; alert.informativeText = message; alert.accessoryView = accessoryView
		buttons.forEach { alert.addButton(withTitle: $0) }
		if destructiveFirst {
			alert.buttons.first?.hasDestructiveAction = true
		}
		if buttons.count > 1, alert.buttons.last?.keyEquivalent.isEmpty == true {
			alert.buttons.last?.keyEquivalent = "\u{1b}"
		}
		return alert
	}

	static func confirm(
		title: String, message: String = "", style: Style = .informational,
		buttons: [String] = ["OK"], destructiveFirst: Bool = false, accessoryView: NSView? = nil, in window: NSWindow?
	) async -> Bool {
		await make(title: title, message: message, style: style, buttons: buttons, destructiveFirst: destructiveFirst, accessoryView: accessoryView).confirm(in: window)
	}

	func run(in window: NSWindow?) async -> NSApplication.ModalResponse {
		window != nil ? await beginSheetModal(for: window!) : runModal()
	}

	func confirm(in window: NSWindow?) async -> Bool {
		await run(in: window) == .alertFirstButtonReturn
	}

	func present(in window: NSWindow?, allowModalFallback: Bool = true, onConfirm: @escaping @MainActor () -> Void) {
		guard window != nil || allowModalFallback else { return }
		Task {
			@MainActor in if await confirm(in: window) {
				onConfirm()
			}
		}
	}

	static func promptText(
		title: String, initial: String = "", placeholder: String? = nil, confirmTitle: String,
		in window: NSWindow?, allowModalFallback: Bool = true, onConfirm: @escaping @MainActor (String) -> Void
	) {
		let field = NSTextField(string: initial)
		field.placeholderString = placeholder
		field.frame = NSRect(x: 0, y: 0, width: 220, height: 24)
		let alert = make(title: title, buttons: [confirmTitle, "Cancel"], accessoryView: field)
		alert.layout()
		alert.window.initialFirstResponder = field
		alert.present(in: window, allowModalFallback: allowModalFallback) { onConfirm(field.stringValue) }
	}
}

@MainActor
extension NSSavePanel {
	func presentModal(in window: NSWindow?) async -> NSApplication.ModalResponse {
		window != nil ? await beginSheetModal(for: window!) : runModal()
	}
}

@MainActor
extension SFCertificatePanel {
	@discardableResult
	static func presentCertificate(trust: SecTrust, host: String, in window: NSWindow) -> Bool {
		guard let panel = shared() else { return false }
		panel.setPolicies(SecPolicyCreateSSL(true, host as CFString))
		panel.beginSheet(for: window, modalDelegate: nil, didEnd: nil, contextInfo: nil, trust: trust, showGroup: true)
		return true
	}
}

@MainActor
extension NSWindowController {
	func present(activate: Bool = true) {
		@Dependency(\.context) var context
		if context == .test {
			if let window {
				window.alphaValue = 0
				window.ignoresMouseEvents = true
				window.orderBack(nil)
			}
			return
		}
		showWindow(nil)
		window?.makeKeyAndOrderFront(nil)
		if activate {
			NSApp.activateSuppressingFullscreenRestore()
		}
	}
}

@MainActor
extension NSWindow {
	func restoreAutosavedFrame(named name: String) {
		setFrameAutosaveName(name)
		if frame.origin == .zero {
			center()
		}
	}

	@discardableResult
	func focus(_ view: NSView?) -> Bool {
		guard let view, view.window === self, !view.isHiddenOrHasHiddenAncestor else { return false }
		return makeFirstResponder(view)
	}
}

@MainActor
extension BrowserStore {
	func openChromeWebStore(profileID: UUID) {
		guard let url = URL(string: "https://\(ChromeWebStore.host)") else { return }
		_ = openTab(url: url, kind: .today, in: preferredSpace(for: profileID)?.id, select: true)
		AppAction.showMainWindow.send()
	}
}

@MainActor
extension NSTableView {
	func dequeueCell<T: NSView>(_ identifier: NSUserInterfaceItemIdentifier, make: () -> T) -> T {
		if let existing = makeView(withIdentifier: identifier, owner: nil) as? T {
			return existing
		}
		let created = make(); created.identifier = identifier; return created
	}
}

@MainActor
extension NSButton {
	func configureIcon(
		symbol: String? = nil, pointSize: CGFloat = 12, weight: NSFont.Weight = .medium,
		tint: NSColor? = nil, tooltip: String? = nil, size: CGFloat? = 24,
		onAction handler: (@MainActor () -> Void)? = nil
	) {
		isBordered = false; imagePosition = .imageOnly
		if let symbol {
			image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
		}
		symbolConfiguration = .init(pointSize: pointSize, weight: weight)
		if let tint {
			contentTintColor = tint
		}
		if let tooltip {
			toolTip = tooltip
		}
		if let handler {
			onAction(handler)
		}
		if let size {
			snp.makeConstraints { $0.size.equalTo(size) }
		}
	}

	func setReloadIcon(isLoading: Bool) {
		image = NSImage(systemSymbolName: isLoading ? "xmark" : "arrow.clockwise", accessibilityDescription: isLoading ? "Stop" : "Reload")
		(self as? HoverIconButton)?.isPressEffectSuppressed = isLoading
	}
}

extension URL {
	var sanitizedForCopying: URL {
		isHTTPOrHTTPS ? MosaicSanitizeTrackingURL(self) : self
	}
}

@MainActor
extension NSPasteboard {
	static func copyString(_ string: String) {
		general.clearContents(); general.setString(string, forType: .string)
	}

	@discardableResult
	static func copyURL(_ url: URL, sanitize: Bool = true) -> URL {
		let output = sanitize ? url.sanitizedForCopying : url
		copyString(output.absoluteString)
		return output
	}
}

@MainActor
extension NSPopover {
	static func showSwiftUI<Content: View>(
		_ content: Content,
		width: CGFloat? = nil,
		maxHeight: CGFloat = 640,
		relativeTo rect: NSRect? = nil,
		of view: NSView,
		preferredEdge: NSRectEdge = .minY,
		delegate: (any NSPopoverDelegate)? = nil
	) -> NSPopover {
		let popover = NSPopover()
		popover.behavior = .transient
		popover.delegate = delegate
		let hosting = NSHostingController(rootView: content)
		hosting.sizingOptions = .preferredContentSize
		hosting.preferredContentSize = hosting.sizeThatFits(in: CGSize(width: width ?? 600, height: maxHeight))
		popover.contentSize = hosting.preferredContentSize
		popover.contentViewController = hosting
		popover.show(relativeTo: rect ?? view.bounds, of: view, preferredEdge: preferredEdge)
		if let sharingType = view.window?.sharingType {
			popover.contentViewController?.view.window?.sharingType = sharingType
		}
		return popover
	}
}

@MainActor
final class LoadingIndicatorView: NSView {
	static let shortWidth: CGFloat = 48
	static let longWidth: CGFloat = 128
	static let barHeight: CGFloat = 4
	static let maxOpacity: Float = 0.92
	static let pulseMinScale: CGFloat = 0.88
	static let pulseCycleDuration: CFTimeInterval = 1.6
	static let switchToLongDelay: CFTimeInterval = 3.2
	static let sweepCycleDuration: CFTimeInterval = 1.125
	static let maxLoadingDuration: CFTimeInterval = 30.0
	static let fadeOutSpring = Spring(response: 0.8, dampingRatio: 0.92)
	static let expandSpring = Spring(response: 0.7, dampingRatio: 1.0)
	private static let sweepRevealSpring = Spring(response: 0.45, dampingRatio: 1.0)
	private static let pulseTiming = CAMediaTimingFunction(controlPoints: 0.37, 0, 0.63, 1)

	private enum Phase: Equatable {
		case idle, pulsing(startedAt: AnyClock<Duration>.Instant), sweeping, fadingOut
		var isActive: Bool {
			switch self {
				case .pulsing, .sweeping: true
				case .idle, .fadingOut: false
			}
		}
	}

	var onActiveChanged: ((Bool) -> Void)?

	private let clock: AnyClock<Duration>
	let capsuleLayer = CALayer()
	let sweepLayer = CALayer()
	private weak var boundWebView: MosaicWebView?
	private var loadingObservation: NSKeyValueObservation?
	private var timelineTask: Task<Void, Never>?
	private var fillColor: NSColor = SpacePalette.default.overlay(dark: 0.78, light: 0.68)
	private var trackColor: NSColor = SpacePalette.default.overlay(dark: 0.21, light: 0.18)
	private var phase: Phase = .idle {
		didSet {
			if phase.isActive != oldValue.isActive {
				onActiveChanged?(phase.isActive)
			}
		}
	}

	var isActive: Bool { phase.isActive }
	var isSweeping: Bool { phase == .sweeping }
	override var intrinsicContentSize: NSSize { NSSize(width: Self.longWidth, height: Self.barHeight) }

	override init(frame frameRect: NSRect) {
		@Dependency(\.continuousClock) var continuousClock
		clock = AnyClock(continuousClock)
		super.init(frame: frameRect)
		wantsLayer = true
		layer?.masksToBounds = false
		capsuleLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
		capsuleLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
		capsuleLayer.cornerRadius = Self.barHeight / 2
		capsuleLayer.cornerCurve = .continuous
		capsuleLayer.masksToBounds = true
		sweepLayer.anchorPoint = .zero
		sweepLayer.bounds = CGRect(x: 0, y: 0, width: Self.longWidth, height: Self.barHeight)
		sweepLayer.backgroundColor = fillColor.cgColor
		capsuleLayer.addSublayer(sweepLayer)
		layer?.addSublayer(capsuleLayer)
		reset()
	}

	@available(*, unavailable) required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func hitTest(_: NSPoint) -> NSView? { nil }

	override func layout() {
		super.layout()
		CATransaction.withoutAnimation { capsuleLayer.position = CGPoint(x: bounds.midX, y: bounds.midY) }
	}

	func applyPalette(_ palette: SpacePalette) {
		fillColor = palette.overlay(dark: 0.78, light: 0.68)
		trackColor = palette.overlay(dark: 0.21, light: 0.18)
		CATransaction.withoutAnimation {
			sweepLayer.backgroundColor = fillColor.cgColor
			capsuleLayer.backgroundColor = (isSweeping ? trackColor : fillColor).cgColor
		}
	}

	func retarget(_ webView: MosaicWebView?) {
		if boundWebView === webView, (webView == nil) == (loadingObservation == nil) { return }
		boundWebView = webView
		loadingObservation = nil
		reset()
		guard let webView else { return }
		if webView.isLoading { setLoading(true) }
		loadingObservation = webView.observeOnMain(\.isLoading) { [weak self] view, _, _ in
			self?.setLoading(view.isLoading)
		}
	}

	func setLoading(_ loading: Bool) {
		guard loading else { beginFadeOut(); return }
		guard !isActive else { return }
		let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
		let presWidth = capsuleLayer.presentation()?.bounds.width ?? capsuleLayer.bounds.width
		timelineTask?.cancel()
		resetLayers(scale: reduceMotion ? 1 : Self.pulseMinScale)
		isHidden = false
		phase = .pulsing(startedAt: clock.now)
		if !reduceMotion, abs(presWidth - Self.shortWidth) > 0.5 {
			capsuleLayer.animateSpring("bounds.size.width", from: presWidth, to: Self.shortWidth, spring: Self.fadeOutSpring, key: "width")
		}
		if reduceMotion {
			capsuleLayer.animate("opacity", to: Self.maxOpacity * 0.8, duration: 0.25, key: "opacity")
		} else {
			for (keyPath, from, to) in [("opacity", Float(0) as Any, Self.maxOpacity as Any), ("transform.scale", Self.pulseMinScale, CGFloat(1))] {
				let anim = CABasicAnimation(keyPath: keyPath)
				anim.fromValue = from; anim.toValue = to; anim.duration = Self.pulseCycleDuration / 2
				anim.autoreverses = true; anim.repeatCount = 2; anim.timingFunction = Self.pulseTiming
				capsuleLayer.add(anim, forKey: keyPath)
			}
		}
		timelineTask = Task { @MainActor [weak self, clock] in
			if !reduceMotion {
				try? await clock.sleep(for: .seconds(Self.switchToLongDelay))
				guard !Task.isCancelled, let self, case .pulsing = self.phase else { return }
				self.enterSweeping()
			}
			try? await clock.sleep(for: .seconds(reduceMotion ? Self.maxLoadingDuration : Self.maxLoadingDuration - Self.switchToLongDelay))
			guard !Task.isCancelled, let self, self.isActive else { return }
			self.beginFadeOut()
		}
	}

	func reset() {
		timelineTask?.cancel()
		timelineTask = nil
		resetLayers()
		isHidden = true
		phase = .idle
	}

	private func resetLayers(scale: CGFloat = pulseMinScale) {
		capsuleLayer.removeAllAnimations()
		sweepLayer.removeAllAnimations()
		CATransaction.withoutAnimation {
			sweepLayer.isHidden = true
			capsuleLayer.backgroundColor = fillColor.cgColor
			capsuleLayer.bounds = CGRect(x: 0, y: 0, width: Self.shortWidth, height: Self.barHeight)
			capsuleLayer.transform = CATransform3DMakeScale(scale, scale, 1)
			capsuleLayer.opacity = 0
		}
	}

	private func enterSweeping() {
		phase = .sweeping
		capsuleLayer.removeAllAnimations()
		CATransaction.withoutAnimation {
			capsuleLayer.backgroundColor = trackColor.cgColor
			capsuleLayer.transform = CATransform3DIdentity
			sweepLayer.isHidden = false
			sweepLayer.position = CGPoint(x: -Self.longWidth, y: 0)
		}
		capsuleLayer.animateSpring("bounds.size.width", from: Self.shortWidth, to: Self.longWidth, spring: Self.expandSpring, key: "width")
		capsuleLayer.animateSpring("opacity", from: Float(0), to: Self.maxOpacity, spring: Self.sweepRevealSpring, key: "opacity")
		let sweep = CABasicAnimation(keyPath: "position.x")
		sweep.fromValue = -Self.longWidth; sweep.toValue = Self.longWidth * 2
		sweep.duration = Self.sweepCycleDuration; sweep.repeatCount = .infinity
		sweep.timingFunction = CAMediaTimingFunction(name: .linear)
		sweepLayer.add(sweep, forKey: "sweep")
	}

	private func beginFadeOut() {
		let prev = phase
		guard prev.isActive else { return }
		timelineTask?.cancel()
		phase = .fadingOut

		let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
		let pres = capsuleLayer.presentation()
		let width = pres?.bounds.width ?? (prev == .sweeping ? Self.longWidth : Self.shortWidth)
		var scale = (pres?.value(forKeyPath: "transform.scale.x") as? CGFloat) ?? 1
		var opacity = pres?.opacity ?? (reduceMotion ? Self.maxOpacity * 0.8 : Self.maxOpacity)
		var vel: CGFloat = 0

		if case let .pulsing(startedAt) = prev, !reduceMotion {
			let d = startedAt.duration(to: clock.now)
			let t = max(0, Double(d.components.seconds) + Double(d.components.attoseconds) * 1e-18)
			let w = 2 * .pi / Self.pulseCycleDuration
			let wave = 0.5 * (1 - cos(w * t))
			scale = Self.pulseMinScale + (1 - Self.pulseMinScale) * wave
			opacity = Float(Double(Self.maxOpacity) * wave)
			if wave > 0.005 { vel = min(12, max(-12, -0.5 * w * sin(w * t) / wave)) }
		}

		capsuleLayer.removeAllAnimations()
		sweepLayer.removeAllAnimations()
		CATransaction.withoutAnimation { sweepLayer.isHidden = true; capsuleLayer.backgroundColor = fillColor.cgColor }
		guard opacity > 0.003 || abs(width - Self.shortWidth) > 0.5 else { reset(); return }

		let duration: CFTimeInterval
		if reduceMotion {
			duration = 0.2
			capsuleLayer.animate("opacity", from: opacity, to: Float(0), duration: duration, key: "opacity")
		} else {
			duration = max(
				capsuleLayer.animateSpring("opacity", from: opacity, to: Float(0), spring: Self.fadeOutSpring, initialVelocity: vel, key: "opacity"),
				capsuleLayer.animateSpring("bounds.size.width", from: width, to: Self.shortWidth, spring: Self.fadeOutSpring, key: "width"),
				capsuleLayer.animateSpring("transform.scale", from: scale, to: Self.pulseMinScale, spring: Self.fadeOutSpring, initialVelocity: vel, key: "transform.scale")
			)
		}
		timelineTask = Task { @MainActor [weak self, clock] in
			try? await clock.sleep(for: .seconds(duration))
			guard !Task.isCancelled, let self, self.phase == .fadingOut else { return }
			self.reset()
		}
	}
}
