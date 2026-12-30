import AppKit

@MainActor
final class ConcentricViewportView: NSView {
	let contentView = NSView()
	private var cornerRadius: CGFloat = 6

	var isFramed = true {
		didSet {
			guard isFramed != oldValue else { return }
			if isFramed {
				applyDropShadow(alpha: 0.22, radius: 4, offset: .zero)
				contentView.styleRounded(radius: cornerRadius, border: NSColor.white.withAlphaComponent(0.09), borderWidth: 0.5, clips: true)
				updateRoundedShadowPath(radius: cornerRadius)
			} else {
				clearDropShadow()
				contentView.layer?.cornerRadius = 0
				contentView.layer?.borderWidth = 0
			}
		}
	}

	override var cornerConfiguration: NSViewCornerConfiguration? {
		isFramed ? .uniformCorners(radius: .containerConcentric(6)) : nil
	}

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		applyDropShadow(alpha: 0.22, radius: 4, offset: .zero)
		contentView.styleRounded(radius: cornerRadius, border: NSColor.white.withAlphaComponent(0.09), borderWidth: 0.5, clips: true)
		addSubview(contentView)
		contentView.pinEdges(to: self)
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func viewDidChangeEffectiveCornerRadii() {
		super.viewDidChangeEffectiveCornerRadii()
		guard isFramed else { return }
		cornerRadius = effectiveCornerRadii?.topRight ?? 6
		contentView.layer?.cornerRadius = cornerRadius
		updateRoundedShadowPath(radius: cornerRadius)
	}

	override func layout() {
		super.layout()
		if isFramed {
			updateRoundedShadowPath(radius: cornerRadius)
		}
	}

	func applyChrome(borderColor: CGColor, isDark: Bool) {
		guard isFramed else { return }
		contentView.layer?.borderColor = borderColor
		applyDropShadow(alpha: isDark ? 0.22 : 0.10, radius: 4, offset: .zero)
		updateRoundedShadowPath(radius: cornerRadius)
	}

	func setBackgroundColor(_ color: CGColor, animatedDuration: CFTimeInterval = 0) {
		guard let layer = contentView.layer else { return }
		let hasAnimation = layer.animation(forKey: "viewportBg") != nil
		guard hasAnimation || layer.backgroundColor != color else { return }
		if animatedDuration > 0, layer.backgroundColor != nil {
			layer.animate("backgroundColor", to: color, duration: animatedDuration, timing: .mosaicEaseOut, key: "viewportBg")
		} else {
			CATransaction.withoutAnimation {
				layer.removeAnimation(forKey: "viewportBg")
				layer.backgroundColor = color
			}
		}
	}
}

@MainActor
final class SpaceTintBackgroundView: NSView {
	private static let grainPatternColor: CGColor? = {
		let size = 64
		var bytes = [UInt8](repeating: 0, count: size * size)
		var state: UInt32 = 0x9E37_79B9
		for i in bytes.indices {
			state ^= state << 13; state ^= state >> 17; state ^= state << 5
			bytes[i] = UInt8(truncatingIfNeeded: state)
		}
		guard let provider = CGDataProvider(data: Data(bytes) as CFData),
		      let image = CGImage(
		      	width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: size,
		      	space: CGColorSpaceCreateDeviceGray(),
		      	bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
		      	provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
		      ) else { return nil }
		return NSColor(patternImage: NSImage(cgImage: image, size: NSSize(width: size / 2, height: size / 2))).cgColor
	}()

	var onLayout: (() -> Void)?
	var onAppearanceChanged: (() -> Void)?

	let gradientLayer = CAGradientLayer()
	let grainLayer = CALayer()

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		wantsLayer = true
		gradientLayer.startPoint = CGPoint(x: 0, y: 1)
		gradientLayer.endPoint = CGPoint(x: 1, y: 0)
		layer?.insertSublayer(gradientLayer, at: 0)
		if let pattern = Self.grainPatternColor {
			grainLayer.backgroundColor = pattern
			grainLayer.opacity = 0.028
			layer?.insertSublayer(grainLayer, at: 1)
		}
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func layout() {
		super.layout()
		CATransaction.withoutAnimation {
			gradientLayer.frame = bounds
			grainLayer.frame = bounds
		}
		onLayout?()
	}

	override func viewDidChangeEffectiveAppearance() {
		super.viewDidChangeEffectiveAppearance()
		onAppearanceChanged?()
	}

	func applyTheme(_ palette: SpacePalette, animatedDuration: CFTimeInterval = 0) {
		let colors = palette.gradientStops.map(\.cgColor)
		let opacity = palette.grainOpacity
		CATransaction.withoutAnimation {
			gradientLayer.locations = palette.gradientLocations
		}
		if animatedDuration > 0, gradientLayer.colors != nil {
			gradientLayer.animate("colors", to: colors, duration: animatedDuration, timing: .mosaicEaseOut, key: "themeColors")
			grainLayer.animate("opacity", to: opacity, duration: animatedDuration, timing: .mosaicEaseOut, key: "themeGrain")
		} else {
			CATransaction.withoutAnimation {
				gradientLayer.removeAnimation(forKey: "themeColors")
				grainLayer.removeAnimation(forKey: "themeGrain")
				gradientLayer.colors = colors
				grainLayer.opacity = opacity
			}
		}
	}
}

@MainActor
extension NSApplication {
	func validate(target: AnyObject, for item: NSMenuItem) -> AnyObject? {
		if item.menu?.autoenablesItems == false {
			return item.isEnabled ? target : nil
		}
		if let validator = target as? any NSMenuItemValidation {
			return validator.validateMenuItem(item) ? target : nil
		}
		if let validator = target as? any NSUserInterfaceValidations {
			return validator.validateUserInterfaceItem(item) ? target : nil
		}
		return target
	}

	func validatedTarget(for item: NSMenuItem, from sender: Any? = nil) -> AnyObject? {
		guard let action = item.action,
		      let target = target(forAction: action, to: item.target, from: sender ?? item) as AnyObject? else { return nil }
		return validate(target: target, for: item)
	}

	func validatedTarget(forAction action: Selector, from sender: Any? = nil) -> AnyObject? {
		validatedTarget(for: NSMenuItem(title: "", action: action, keyEquivalent: ""), from: sender)
	}

	func activateSuppressingFullscreenRestore() {
		(delegate as? MosaicAppDelegate)?.suppressFullscreenRestore()
		activate()
	}
}

@MainActor
extension NSWindow {
	func validatedTarget(for item: NSMenuItem, from sender: Any? = nil) -> AnyObject? {
		guard let action = item.action else { return nil }
		if item.target == nil,
		   let local = firstResponder.flatMap({ sequence(first: $0, next: \.nextResponder).first { $0.responds(to: action) } })
		   ?? ([self, delegate, windowController] as [AnyObject?]).compactMap(\.self).first(where: { $0.responds(to: action) })
		{
			return NSApp.validate(target: local, for: item)
		}
		return NSApp.validatedTarget(for: item, from: sender)
	}
}

@MainActor
final class MosaicWindow: NSWindow {
	var onInterceptEvent: ((NSEvent) -> Bool)?
	var isEnteringFullScreen = false

	override func sendEvent(_ event: NSEvent) {
		if event.type == .keyDown || event.type == .flagsChanged, onInterceptEvent?(event) == true {
			return
		}
		super.sendEvent(event)
	}

	override func performKeyEquivalent(with event: NSEvent) -> Bool {
		if super.performKeyEquivalent(with: event) {
			return true
		}
		guard let match = CommandRegistry.windowShortcut(for: event) else { return false }
		let probe = match.probeItem()
		guard let target = validatedTarget(for: probe) else { return false }
		return NSApp.sendAction(match.selector, to: target, from: probe)
	}
}

@MainActor
extension NSWindow {
	static func makeMosaicWindow(
		contentRect: NSRect,
		minSize: NSSize? = nil,
		toolbarIdentifier: String,
		toolbarStyle: NSWindow.ToolbarStyle = .unifiedCompact,
		autosaveName: String? = nil,
		initialFrame: NSRect? = nil,
		cascadeOffset: CGFloat = 0
	) -> NSWindow {
		let window = MosaicWindow(
			contentRect: contentRect,
			styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
			backing: .buffered,
			defer: false
		)
		if let minSize {
			window.minSize = minSize
		}
		window.titleVisibility = .hidden
		window.titlebarAppearsTransparent = true
		window.isMovableByWindowBackground = true
		let toolbar = NSToolbar(identifier: toolbarIdentifier)
		toolbar.allowsUserCustomization = false
		toolbar.displayMode = .iconOnly
		window.toolbar = toolbar
		window.toolbarStyle = toolbarStyle
		window.titlebarSeparatorStyle = .none
		if let autosaveName, cascadeOffset == 0 {
			window.restoreAutosavedFrame(named: autosaveName)
		} else {
			if let initialFrame {
				window.setFrame(initialFrame, display: false)
			} else if autosaveName.map(window.setFrameUsingName) != true {
				window.center()
			}
			if initialFrame != nil || cascadeOffset > 0 {
				var frame = window.frame
				frame.origin.x += cascadeOffset
				frame.origin.y -= cascadeOffset
				if let visible = window.screen?.visibleFrame {
					frame.size.width = min(frame.size.width, visible.width)
					frame.size.height = min(frame.size.height, visible.height)
					frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
					frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
				}
				window.setFrame(frame, display: false)
			}
		}
		return window
	}

	var trafficLightButtons: [NSButton] {
		[NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap(standardWindowButton)
	}

	var hostsTrafficLights: Bool {
		!styleMask.contains(.fullScreen)
			&& (self as? MosaicWindow)?.isEnteringFullScreen != true
			&& standardWindowButton(.closeButton)?.window === self
	}
}

extension NSColor {
	convenience init(mosaicHex: String) {
		let rgb = SpaceTheme.parseHexRGB(mosaicHex) ?? (r: 0, g: 0, b: 0)
		self.init(srgbRed: CGFloat(rgb.r), green: CGFloat(rgb.g), blue: CGFloat(rgb.b), alpha: 1.0)
	}

	static func color(alpha: CGFloat, dark: Bool) -> NSColor {
		(dark ? NSColor.white : NSColor.black).withAlphaComponent(alpha)
	}

	fileprivate func mixedSRGB(withFraction fraction: CGFloat, of other: NSColor) -> NSColor {
		let base = usingColorSpace(.sRGB) ?? self
		let target = other.usingColorSpace(.sRGB) ?? other
		return base.blended(withFraction: fraction, of: target)?.usingColorSpace(.sRGB) ?? base
	}
}

struct SpacePalette: Equatable {
	let tint: NSColor
	let accent: NSColor
	let gradientStops: [NSColor]
	var gradientLocations: [NSNumber]? = nil
	let grainOpacity: Float
	let isDark: Bool
	let primaryText: NSColor
	let secondaryText: NSColor
	let pillFill: NSColor
	let selectedFill: NSColor
	let hoverFill: NSColor
	let hairline: NSColor
	let pillHoverFill: NSColor
	let emptyViewportFill: NSColor

	var appearance: NSAppearance? {
		NSAppearance(named: isDark ? .darkAqua : .aqua)
	}
}

extension SpacePalette {
	init(
		tint: NSColor,
		accent: NSColor = NSColor(mosaicHex: SpaceTheme.default.accentHex),
		gradientStops rawStops: [NSColor] = [],
		grainOpacity: Float? = nil,
		emptyViewportFill: NSColor? = nil
	) {
		let baseSRGB = tint.usingColorSpace(.sRGB) ?? tint
		let accentSRGB = accent.usingColorSpace(.sRGB) ?? accent
		let stops: [NSColor]
		if rawStops.count >= 2 {
			let srgb = rawStops.map { $0.usingColorSpace(.sRGB) ?? $0 }
			stops = srgb.count == 2
				? [srgb[0], srgb[0].mixedSRGB(withFraction: 0.5, of: srgb[1]), srgb[1]]
				: [srgb[0], srgb[srgb.count / 2], srgb[srgb.count - 1]]
		} else {
			let topLeft = accentSRGB.saturationComponent < 0.08 ? baseSRGB : baseSRGB.mixedSRGB(withFraction: 0.04, of: accentSRGB)
			stops = [topLeft, topLeft.mixedSRGB(withFraction: 0.5, of: baseSRGB), baseSRGB]
		}
		self.tint = baseSRGB
		self.accent = accentSRGB
		self.gradientStops = stops
		let style = SpaceTheme.sidebarTextStyle(r: baseSRGB.redComponent, g: baseSRGB.greenComponent, b: baseSRGB.blueComponent)
		let dark = style.isDark
		isDark = dark
		self.grainOpacity = grainOpacity ?? (dark ? 0.028 : 0.016)
		let primary = NSColor(srgbRed: style.text.r, green: style.text.g, blue: style.text.b, alpha: 1)
		primaryText = primary
		secondaryText = primary.withAlphaComponent(dark ? 0.62 : 0.58)
		pillFill = NSColor.color(alpha: 0.06, dark: dark)
		selectedFill = NSColor.white.withAlphaComponent(dark ? 0.29 : 0.82)
		hoverFill = NSColor.color(alpha: dark ? 0.09 : 0.06, dark: dark)
		hairline = NSColor.color(alpha: 0.08, dark: dark)
		pillHoverFill = NSColor.color(alpha: dark ? 0.14 : 0.10, dark: dark)
		self.emptyViewportFill = emptyViewportFill ?? Self.emptyViewportFill(for: baseSRGB, isDark: dark)
	}

	static func emptyViewportFill(for tint: NSColor, isDark: Bool) -> NSColor {
		let base = tint.usingColorSpace(.sRGB) ?? tint
		return base.mixedSRGB(withFraction: isDark ? 0.10 : 0.45, of: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
	}

	init(tintHex: String, accentHex: String = SpaceTheme.default.accentHex, gradientHexes: [String] = []) {
		self.init(
			tint: NSColor(mosaicHex: tintHex),
			accent: NSColor(mosaicHex: accentHex),
			gradientStops: gradientHexes.map { NSColor(mosaicHex: $0) }
		)
	}

	init(theme: SpaceTheme) {
		self.init(tintHex: theme.tintHex, accentHex: theme.accentHex, gradientHexes: theme.gradientHexes)
	}

	func blended(toward target: SpacePalette, fraction: CGFloat) -> SpacePalette {
		let t = min(1, max(0, fraction))
		let stops = zip(gradientStops, target.gradientStops).map { $0.mixedSRGB(withFraction: t, of: $1) }
		return SpacePalette(
			tint: tint.mixedSRGB(withFraction: t, of: target.tint),
			accent: accent.mixedSRGB(withFraction: t, of: target.accent),
			gradientStops: stops,
			grainOpacity: grainOpacity * Float(1 - t) + target.grainOpacity * Float(t),
			emptyViewportFill: emptyViewportFill.mixedSRGB(withFraction: t, of: target.emptyViewportFill)
		)
	}

	func overlay(dark: CGFloat, light: CGFloat) -> NSColor {
		NSColor.color(alpha: isDark ? dark : light, dark: isDark)
	}

	static func mosaicLite(isDark: Bool) -> SpacePalette {
		func p3(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, alpha: CGFloat = 1) -> NSColor {
			NSColor(displayP3Red: r / 255, green: g / 255, blue: b / 255, alpha: alpha)
		}
		// Pre-composite the gradient stops over the solid base tint (black 17.5% dark / white 47.5% light).
		let (gAlpha, bAlpha, bVal): (CGFloat, CGFloat, CGFloat) = isDark ? (0.64, 0.175, 0) : (0.475, 0.475, 1)
		let outAlpha = gAlpha + bAlpha * (1 - gAlpha)
		func stop(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
			let blend: (CGFloat) -> CGFloat = { ($0 / 255 * gAlpha + bVal * bAlpha * (1 - gAlpha)) / outAlpha }
			return NSColor(displayP3Red: blend(r), green: blend(g), blue: blend(b), alpha: outAlpha)
		}
		let first = isDark ? stop(0x01, 0x02, 0x1E) : stop(0xC8, 0xCA, 0xFE)
		let second = isDark ? stop(0x17, 0x01, 0x1E) : stop(0xFF, 0xE6, 0xE6)
		let primary = isDark ? NSColor.white : NSColor.black
		return SpacePalette(
			tint: first,
			accent: second,
			gradientStops: [first, second, second],
			gradientLocations: [0, 0.75, 1],
			grainOpacity: 0,
			isDark: isDark,
			primaryText: primary,
			secondaryText: primary.withAlphaComponent(isDark ? 0.56 : 0.52),
			pillFill: isDark ? p3(0xFA, 0xFB, 0xFF, alpha: 0.10) : p3(0x0E, 0x0F, 0x10, alpha: 0.06),
			selectedFill: NSColor.white.withAlphaComponent(isDark ? 0.29 : 0.82),
			hoverFill: NSColor.color(alpha: isDark ? 0.09 : 0.06, dark: isDark),
			hairline: NSColor.color(alpha: 0.08, dark: isDark),
			pillHoverFill: isDark ? p3(0xFA, 0xFB, 0xFF, alpha: 0.15) : p3(0x0E, 0x0F, 0x10, alpha: 0.10),
			emptyViewportFill: isDark ? p3(0x12, 0x0A, 0x1E) : p3(0xFA, 0xF5, 0xFA)
		)
	}

	static let `default` = SpacePalette(theme: .default)
}

extension Space {
	var palette: SpacePalette {
		SpacePalette(theme: theme)
	}
}

extension Space? {
	var palette: SpacePalette {
		self?.palette ?? .default
	}
}
