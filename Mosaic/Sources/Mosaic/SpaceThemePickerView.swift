import AppKit
import SwiftUI

struct SpaceThemeSwatches: View {
	static let blendDuration: CFTimeInterval = 0.38
	private static let fullWidth: CGFloat = 340

	let selection: SpaceTheme
	var fixedWidth: CGFloat? = nil
	let onSelect: (SpaceTheme) -> Void

	@State private var page: Int
	@State private var measuredWidth: CGFloat = 220
	@Environment(\.accessibilityReduceMotion) private var reduceMotion

	init(selection: SpaceTheme, fixedWidth: CGFloat? = nil, onSelect: @escaping (SpaceTheme) -> Void) {
		self.selection = selection
		self.fixedWidth = fixedWidth
		self.onSelect = onSelect
		_page = State(initialValue: SpaceTheme.pageIndex(for: selection) ?? 0)
	}

	var body: some View {
		let width = max(148, fixedWidth ?? measuredWidth)
		let scale = min(1, width / Self.fullWidth)
		let arrowSize = max(18, floor(32 * scale))
		let arrowGap: CGFloat = arrowSize >= 26 ? 2 : 1
		let edgeFade = max(3, floor(6 * scale))
		let spacing = max(2, floor(5.5 * scale * 2) / 2)
		let circleSize = min(24, max(10, floor((width - 2 * (arrowSize + arrowGap + edgeFade) - 8 * spacing) / 9)))
		let pageWidth = 9 * circleSize + 8 * spacing
		let pageGap = max(spacing, edgeFade + 1)
		let viewportWidth = pageWidth + 2 * edgeFade
		let rowHeight = max(arrowSize, ceil(circleSize * 1.14) + 4)
		let fade = min(0.12, edgeFade / max(1, viewportWidth))
		let pages = SpaceTheme.presetPages
		let ringAnim: Animation? = reduceMotion ? nil : .mosaicEaseOut(duration: Self.blendDuration)
		let scrollAnim: Animation? = reduceMotion ? nil : .timingCurve(0.16, 1.0, 0.3, 1.0, duration: 0.40)

		let row = HStack(spacing: arrowGap) {
			PageArrowButton(systemName: "chevron.left", label: "Previous Themes", isEnabled: page > 0, size: arrowSize) {
				stepPage(by: -1, animation: scrollAnim)
			}

			HStack(spacing: pageGap) {
				ForEach(Array(pages.enumerated()), id: \.element.id) { pageIndex, themePage in
					HStack(spacing: spacing) {
						ForEach(themePage.presets) { preset in
							SwatchCircle(preset: preset, isSelected: selection.id == preset.id, size: circleSize, ringAnimation: ringAnim) {
								if preset.id != selection.id { onSelect(preset) }
							}
						}
					}
					.allowsHitTesting(pageIndex == page)
				}
			}
			.padding(.horizontal, edgeFade)
			.offset(x: -CGFloat(page) * (pageWidth + pageGap))
			.frame(width: viewportWidth, height: rowHeight, alignment: .leading)
			.clipped()
			.mask {
				LinearGradient(
					stops: [.init(color: .clear, location: 0), .init(color: .black, location: fade), .init(color: .black, location: 1 - fade), .init(color: .clear, location: 1)],
					startPoint: .leading,
					endPoint: .trailing
				)
			}

			PageArrowButton(systemName: "chevron.right", label: "Next Themes", isEnabled: page < pages.count - 1, size: arrowSize) {
				stepPage(by: 1, animation: scrollAnim)
			}
		}

		Group {
			if fixedWidth != nil {
				row
			} else {
				Color.clear.frame(height: rowHeight).overlay { row }
					.onGeometryChange(for: CGFloat.self) { $0.size.width } action: { w in
						if w > 0, abs(w - measuredWidth) > 0.5 { measuredWidth = w }
					}
			}
		}
		.onChange(of: selection.id) { _, _ in
			if let targetPage = SpaceTheme.pageIndex(for: selection), targetPage != page {
				withAnimation(scrollAnim) { page = targetPage }
			}
		}
	}

	private func stepPage(by delta: Int, animation: Animation?) {
		let next = min(max(0, page + delta), SpaceTheme.presetPages.count - 1)
		if next != page { withAnimation(animation) { page = next } }
	}
}

private struct SwatchCircle: View {
	let preset: SpaceTheme
	let isSelected: Bool
	let size: CGFloat
	let ringAnimation: Animation?
	let onSelect: () -> Void

	@State private var isHovered = false
	@Environment(\.accessibilityReduceMotion) private var reduceMotion

	var body: some View {
		let rim = preset.isDark ? Color.white.opacity(isHovered ? 0.34 : 0.20) : Color.black.opacity(isHovered ? 0.24 : 0.14)
		let fill: AnyShapeStyle = preset.gradientHexes.count >= 2
			? AnyShapeStyle(LinearGradient(colors: preset.swatchHexes.map { Color(nsColor: NSColor(mosaicHex: $0)) }, startPoint: .topLeading, endPoint: .bottomTrailing))
			: AnyShapeStyle(Color(nsColor: NSColor(mosaicHex: preset.tintHex)))

		Button(action: onSelect) {
			Circle()
				.fill(fill)
				.frame(width: size, height: size)
				.overlay { Circle().strokeBorder(rim, lineWidth: size >= 20 ? 1.5 : 1) }
				.overlay {
					ZStack {
						Circle().strokeBorder(.primary, lineWidth: 2)
						Circle().inset(by: 2).strokeBorder(Color.black.opacity(0.16), lineWidth: 0.75)
					}
					.opacity(isSelected ? 1 : 0)
					.animation(ringAnimation, value: isSelected)
				}
				.scaleEffect(isHovered && !reduceMotion ? 1.10 : 1)
				.animation(reduceMotion ? nil : .spring(duration: 0.16, bounce: 0.2), value: isHovered)
		}
		.buttonStyle(.plain)
		.onHover { isHovered = $0 }
		.help(preset.name)
	}
}

private struct PageArrowButton: View {
	let systemName: String
	let label: String
	let isEnabled: Bool
	let size: CGFloat
	let action: () -> Void

	@State private var isHovered = false
	@Environment(\.accessibilityReduceMotion) private var reduceMotion

	var body: some View {
		let shape = RoundedRectangle(cornerRadius: max(5, round(size * 0.28)), style: .continuous)
		Button(action: action) {
			Image(systemName: systemName)
				.font(.system(size: max(9.5, round(size * 0.42 * 2) / 2), weight: .semibold))
				.foregroundStyle(.primary.opacity(!isEnabled ? 0.22 : (isHovered ? 0.92 : 0.60)))
				.scaleEffect(isEnabled && isHovered && !reduceMotion ? 0.88 : 1)
				.frame(width: size, height: size)
				.background(shape.fill(.primary.opacity(isEnabled && isHovered ? 0.10 : 0)))
				.contentShape(shape)
				.animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
		}
		.buttonStyle(PressScaleButtonStyle(pressedScale: isEnabled ? 0.90 : 1.0))
		.disabled(!isEnabled)
		.onHover { isHovered = $0 && isEnabled }
		.onChange(of: isEnabled) { _, enabled in if !enabled { isHovered = false } }
		.accessibilityLabel(label)
	}
}

struct SpaceThemePopoverView: View {
	let store: BrowserStore
	let spaceID: Space.ID
	let onSelectTheme: (SpaceTheme) -> Void

	var body: some View {
		SpaceThemeSwatches(selection: store.spaces[id: spaceID]?.theme ?? .default, fixedWidth: 340, onSelect: onSelectTheme)
			.padding(8)
			.fixedSize()
	}
}
