import AppKit
import SnapKit
import SwiftUI

extension TabRecord {
	var audioSymbolName: String {
		isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
	}
}

@MainActor
final class PeekBadgeView: NSView {
	private let iconView = NSImageView()

	init(iconSize: CGFloat, iconRadius: CGFloat, fill: NSColor? = nil, shadowed: Bool = false) {
		super.init(frame: .zero)
		styleRounded(radius: 6, fill: fill)
		if shadowed {
			applyDropShadow(alpha: 0.35, radius: 4, offset: NSSize(width: 0, height: -1))
		}
		isHidden = true
		iconView.imageScaling = .scaleProportionallyDown
		iconView.styleRounded(radius: iconRadius, clips: true)
		addSubview(iconView)
		snp.makeConstraints { $0.size.equalTo(22) }
		iconView.snp.makeConstraints { $0.center.equalToSuperview(); $0.size.equalTo(iconSize) }
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	func configure(indicator: ActivePeekIndicator?, fallbackTint: NSColor, background: NSColor? = nil) {
		isHidden = indicator == nil
		guard let indicator else { return }
		if let background {
			layer?.backgroundColor = background.cgColor
		}
		if let icon = indicator.favicon {
			iconView.image = icon; iconView.contentTintColor = nil
		} else {
			iconView.image = NSImage(systemSymbolName: "globe", accessibilityDescription: "Peek")
			iconView.contentTintColor = fallbackTint
		}
	}
}

@MainActor
class HoverTableCellView: NSTableCellView {
	private(set) var isHovered = false
	private(set) var isCapturingDragImage = false
	var palette: SpacePalette = .default

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		installHoverTracking()
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	func updateAppearance() {}
	var collapseIconView: NSImageView? { nil }

	func applyDragPillSurface() {
		let lift: CGFloat = palette.isDark ? 0.14 : 0.30
		let fill = (palette.tint.blended(withFraction: lift, of: .white) ?? palette.tint)
			.withAlphaComponent(palette.isDark ? 0.78 : 0.84)
		layer?.backgroundColor = fill.cgColor
		layer?.borderColor = palette.overlay(dark: 0.22, light: 0.12).cgColor
		layer?.borderWidth = 0.5
		clearDropShadow()
	}

	override var draggingImageComponents: [NSDraggingImageComponent] {
		isCapturingDragImage = true
		CATransaction.withoutAnimation {
			updateAppearance()
			layoutSubtreeIfNeeded()
		}
		let snapshot = snapshotImage()
		isCapturingDragImage = false
		CATransaction.withoutAnimation {
			updateAppearance()
			layoutSubtreeIfNeeded()
		}
		guard let snapshot else { return [] }
		let component = NSDraggingImageComponent(key: .icon)
		component.frame = bounds
		component.contents = snapshot
		return [component]
	}

	override func prepareForReuse() {
		super.prepareForReuse(); isHovered = false; updateAppearance()
	}

	override func mouseEntered(with _: NSEvent) {
		isHovered = true; updateAppearance()
	}

	override func mouseExited(with _: NSEvent) {
		isHovered = false; updateAppearance()
	}
}

@MainActor
final class SidebarTabCellView: HoverTableCellView {
	static let identifier = NSUserInterfaceItemIdentifier("SidebarTabCellView")

	var onClose: ((Bool) -> Void)?
	var onResetPinned: (() -> Void)?
	var onToggleMute: (() -> Void)?

	private let resetCap = ClickableView()
	private let iconView = NSImageView()
	private let slashLabel = NSTextField(labelWithString: "/")
	private let titleLabel = NSTextField(labelWithString: "")
	private let fadeMask = CAGradientLayer.makeTrailingFadeMask()
	private let audioButton = HoverIconButton(cornerRadius: 6)
	private let portContainer = NSView()
	private let portLabel = NSTextField(labelWithString: "")
	private let closeButton = HoverIconButton(cornerRadius: 6)
	private let peekBadge = PeekBadgeView(iconSize: 14, iconRadius: 3)
	private let trailingStack = NSStackView.make(.horizontal, spacing: 2)
	private let statusDot = NSView()
	private struct RenderState: Equatable {
		let displayTitle: String
		let url: String
		let pinnedURL: String?
		let kind: TabKind
		let isMuted: Bool
		let isSelected: Bool
		let runtimeIndicator: TabRowIndicator
		let faviconID: ObjectIdentifier?
		let palette: SpacePalette
		let peekIndicator: ActivePeekIndicator?
	}

	private var titleLeadingConstraint: Constraint?
	private var isDriftedPinned = false
	private var sleepsPinnedOnClose = false
	private var portLabelText: String?
	private var lastFadeKey: (title: String, width: CGFloat)?
	private var lastRenderState: RenderState?

	private var isSelectedRow: Bool {
		lastRenderState?.isSelected ?? false
	}

	var displayedPortLabel: String? {
		portContainer.isHidden ? nil : portLabel.stringValue
	}

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		styleRounded(radius: 9)

		iconView.imageScaling = .scaleProportionallyDown
		iconView.styleRounded(radius: 4, clips: true)
		slashLabel.configureLabel(size: 13.5)
		slashLabel.alignment = .center
		slashLabel.isHidden = true
		titleLabel.configureLabel(size: 13.5, weight: .medium, lineBreak: .byClipping, compressible: true)
		titleLabel.maximumNumberOfLines = 1
		titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
		titleLabel.wantsLayer = true
		statusDot.styleRounded(radius: 2.5, continuous: false)

		resetCap.isEnabled = false
		resetCap.styleRounded(radius: 8.5)
		resetCap.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
		resetCap.onClick = { [weak self] in self?.onResetPinned?() }
		resetCap.onHoverChanged = { [weak self] _ in self?.updateAppearance() }
		resetCap.onPressChanged = { [weak self] _ in self?.updateAppearance() }
		resetCap.addSubviews(iconView, statusDot)

		audioButton.configureIcon(pointSize: 10.5, size: 22) { [weak self] in self?.onToggleMute?() }
		portLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
		portLabel.lineBreakMode = .byClipping
		portLabel.maximumNumberOfLines = 1
		portLabel.usesSingleLineMode = true
		portLabel.setContentHuggingPriority(.required, for: .horizontal)
		portLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
		portContainer.setContentHuggingPriority(.required, for: .horizontal)
		portContainer.setContentCompressionResistancePriority(.required, for: .horizontal)
		portContainer.addSubview(portLabel)
		portLabel.snp.makeConstraints { $0.leading.equalToSuperview().offset(4); $0.trailing.equalToSuperview().inset(5); $0.top.bottom.equalToSuperview() }
		portContainer.isHidden = true
		closeButton.configureIcon(symbol: "xmark", pointSize: 12, weight: .bold, size: 24) { [weak self] in
			guard let self else { return }
			self.onClose?(!self.sleepsPinnedOnClose)
		}
		closeButton.isHidden = true
		trailingStack.setHuggingPriority(.required, for: .horizontal)
		trailingStack.setContentCompressionResistancePriority(.required, for: .horizontal)
		for v: NSView in [audioButton, portContainer, closeButton, peekBadge] {
			trailingStack.addArrangedSubview(v)
		}

		addSubviews(slashLabel, resetCap, titleLabel, trailingStack)
		resetCap.snp.makeConstraints { $0.leading.top.bottom.equalToSuperview().inset(0.5); $0.width.equalTo(35.5) }
		iconView.snp.makeConstraints { $0.leading.equalTo(self).offset(10); $0.centerY.equalToSuperview(); $0.size.equalTo(16) }
		statusDot.snp.makeConstraints { $0.trailing.equalTo(iconView).offset(2); $0.bottom.equalTo(iconView).offset(1); $0.size.equalTo(5) }
		slashLabel.snp.makeConstraints { $0.centerX.equalTo(resetCap.snp.trailing); $0.centerY.equalToSuperview() }
		titleLabel.snp.makeConstraints {
			titleLeadingConstraint = $0.leading.equalTo(iconView.snp.trailing).offset(11).constraint
			$0.centerY.equalToSuperview()
			$0.trailing.equalTo(trailingStack.snp.leading).offset(-4)
		}
		trailingStack.snp.makeConstraints { $0.trailing.equalToSuperview().inset(6); $0.centerY.equalToSuperview() }
	}

	override func layout() {
		super.layout()
		updateTitleFadeIfNeeded()
		if isSelectedRow {
			updateRoundedShadowPath(radius: 9)
		}
	}

	private func updateTitleFadeIfNeeded() {
		let key = (titleLabel.stringValue, titleLabel.bounds.width)
		if let last = lastFadeKey, last == key {
			return
		}
		lastFadeKey = key
		titleLabel.updateTrailingFade(mask: fadeMask)
	}

	func configure(tab: TabRecord, runtime: TabRuntimeState, isSelected: Bool, palette: SpacePalette, isPrivate: Bool = false, peekIndicator: ActivePeekIndicator? = nil) {
		let displayTitle = tab.displayTitle
		let favicon = FaviconCache.shared.cachedImage(for: tab, isPrivate: isPrivate)
		let state = RenderState(
			displayTitle: displayTitle,
			url: tab.url,
			pinnedURL: tab.pinnedURL,
			kind: tab.kind,
			isMuted: tab.isMuted,
			isSelected: isSelected,
			runtimeIndicator: runtime.rowIndicator,
			faviconID: favicon.map(ObjectIdentifier.init),
			palette: palette,
			peekIndicator: peekIndicator
		)
		guard lastRenderState != state else { return }
		lastRenderState = state
		self.palette = palette
		isDriftedPinned = tab.isPinnedURLDrifted
		resetCap.isEnabled = isDriftedPinned
		resetCap.toolTip = isDriftedPinned ? tab.pinnedURL.map { "Return to \($0)" } : nil
		slashLabel.textColor = palette.primaryText.withAlphaComponent(0.36)
		titleLeadingConstraint?.update(offset: isDriftedPinned ? 20 : 11)

		titleLabel.stringValue = displayTitle
		titleLabel.textColor = isSelected ? palette.primaryText : palette.primaryText.withAlphaComponent(0.84)
		portLabelText = tab.localhostPortLabel
		portLabel.stringValue = portLabelText ?? ""
		portLabel.textColor = palette.overlay(dark: 0.46, light: 0.44)
		toolTip = "\(displayTitle)\n\(tab.url)"

		if let favicon {
			iconView.image = favicon; iconView.contentTintColor = nil
		} else {
			iconView.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
			iconView.contentTintColor = palette.secondaryText
		}

		let dotColor: NSColor? = !runtime.isProcessResponsive ? .systemOrange : (runtime.hasActiveMediaCapture ? .systemRed : nil)
		statusDot.isHidden = dotColor == nil
		statusDot.layer?.backgroundColor = dotColor?.cgColor

		let showAudio = runtime.isAudioPlaying || tab.isMuted
		audioButton.isHidden = !showAudio
		if showAudio {
			audioButton.image = NSImage(systemSymbolName: tab.audioSymbolName, accessibilityDescription: "Audio")
			audioButton.contentTintColor = palette.primaryText
		}

		let isPeeking = peekIndicator != nil
		peekBadge.configure(indicator: peekIndicator, fallbackTint: palette.secondaryText, background: palette.pillHoverFill)
		sleepsPinnedOnClose = tab.kind == .pinned && (isPeeking || isSelected || isDriftedPinned || runtime.sleepState.isLive)
		closeButton.image = NSImage(
			systemSymbolName: sleepsPinnedOnClose ? "minus" : "xmark",
			accessibilityDescription: sleepsPinnedOnClose
				? (isPeeking ? "Close Peek and Sleep Pinned Tab" : "Sleep Pinned Tab")
				: (isPeeking ? "Close Tab and Peek" : (tab.kind == .pinned ? "Archive Pinned Tab" : "Close"))
		)
		closeButton.contentTintColor = palette.secondaryText
		audioButton.hoverFill = palette.hoverFill
		closeButton.hoverFill = palette.overlay(dark: 0.05, light: 0.05)
		updateAppearance()
		updateTitleFadeIfNeeded()
	}

	override func updateAppearance() {
		let hovered = isHovered && !isCapturingDragImage
		let showReset = isDriftedPinned && resetCap.isHovered && !isCapturingDragImage
		slashLabel.isHidden = !isDriftedPinned || showReset
		let capColor = resetCap.isPressed ? palette.overlay(dark: 0.18, light: 0.12) : palette.overlay(dark: 0.12, light: 0.08)
		resetCap.layer?.backgroundColor = (showReset ? capColor : .clear).cgColor
		closeButton.isHidden = !hovered
		portContainer.isHidden = portLabelText == nil || hovered
		if isCapturingDragImage {
			applyDragPillSurface()
			return
		}
		layer?.backgroundColor = (isSelectedRow ? palette.selectedFill : (hovered ? palette.hoverFill : .clear)).cgColor
		layer?.borderWidth = isSelectedRow ? 0.5 : 0
		layer?.borderColor = palette.overlay(dark: 0.18, light: 0.08).cgColor
		if isSelectedRow {
			let alpha: CGFloat = palette.isDark ? 0.18 : 0.08
			if shadow?.shadowColor?.alphaComponent != alpha {
				applyDropShadow(alpha: alpha, radius: 3, offset: NSSize(width: 0, height: -1))
			}
			updateRoundedShadowPath(radius: 9)
		} else if shadow != nil {
			clearDropShadow()
		}
	}

	override var collapseIconView: NSImageView? { iconView }

	override func prepareForReuse() {
		onClose = nil; onResetPinned = nil; onToggleMute = nil
		isDriftedPinned = false; sleepsPinnedOnClose = false; portLabelText = nil; lastFadeKey = nil; lastRenderState = nil
		portLabel.stringValue = ""; portContainer.isHidden = true; peekBadge.isHidden = true; resetCap.isEnabled = false
		resetCap.layer?.backgroundColor = NSColor.clear.cgColor
		super.prepareForReuse()
	}
}

@MainActor
final class SidebarFolderCellView: HoverTableCellView {
	static let identifier = NSUserInterfaceItemIdentifier("SidebarFolderCellView")

	private let iconView = NSImageView()
	private let nameLabel = NSTextField(labelWithString: "")
	private var lastRenderKey: (symbol: String, title: String, palette: SpacePalette, prominent: Bool)?

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		styleRounded(radius: 9)
		iconView.symbolConfiguration = .init(pointSize: 16.5, weight: .medium)
		iconView.imageScaling = .scaleProportionallyDown
		nameLabel.configureLabel(size: 13.5, weight: .semibold, lineBreak: .byTruncatingTail)
		addSubviews(iconView, nameLabel)
		iconView.snp.makeConstraints { $0.centerX.equalTo(snp.leading).offset(18); $0.centerY.equalToSuperview(); $0.size.equalTo(20) }
		nameLabel.snp.makeConstraints { $0.leading.equalToSuperview().offset(37); $0.trailing.equalToSuperview().inset(8); $0.centerY.equalToSuperview() }
	}

	func configure(symbol: String, title: String, palette: SpacePalette, prominent: Bool) {
		let key = (symbol, title, palette, prominent)
		if let last = lastRenderKey, last == key { return }
		lastRenderKey = key
		self.palette = palette
		iconView.symbolConfiguration = .init(pointSize: prominent ? 16.5 : 14, weight: .medium)
		iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
		iconView.contentTintColor = palette.secondaryText
		nameLabel.font = .systemFont(ofSize: 13.5, weight: prominent ? .semibold : .medium)
		nameLabel.stringValue = title
		nameLabel.textColor = prominent ? palette.primaryText : palette.secondaryText
		updateAppearance()
	}

	override func prepareForReuse() {
		lastRenderKey = nil
		super.prepareForReuse()
	}

	override var collapseIconView: NSImageView? { iconView }

	override func updateAppearance() {
		if isCapturingDragImage {
			applyDragPillSurface()
			return
		}
		layer?.backgroundColor = (isHovered ? palette.hoverFill : .clear).cgColor
		layer?.borderWidth = 0
		layer?.borderColor = nil
	}
}

@MainActor
final class SidebarDividerCellView: NSTableCellView {
	static let identifier = NSUserInterfaceItemIdentifier("SidebarDividerCellView")

	var onClear: (() -> Void)?
	private let line = NSView()
	private let trailingLine = NSView()
	let clearButton = ClickableView()
	private let clearArrow = NSImageView()
	private let clearLabel = NSTextField(labelWithString: "Clear")
	private var palette: SpacePalette = .default
	private(set) var isClearVisible = false
	private var lastRenderKey: (palette: SpacePalette, hasPinnedAbove: Bool)?

	var showsArrow: Bool {
		!clearArrow.isHidden
	}

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		line.wantsLayer = true
		trailingLine.wantsLayer = true

		clearArrow.wantsLayer = true
		clearArrow.image = NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil)
		clearArrow.symbolConfiguration = .init(pointSize: 9.5, weight: .semibold)
		clearArrow.imageAlignment = .alignCenter
		clearArrow.imageScaling = .scaleProportionallyDown
		clearArrow.isHidden = true

		clearLabel.configureLabel(size: 11.5, weight: .semibold)
		let buttonStack = NSStackView.make(.horizontal, spacing: 3.5, alignment: .centerY, views: [clearArrow, clearLabel])
		buttonStack.setHuggingPriority(.required, for: .horizontal)
		for view: NSView in [clearArrow, clearLabel, buttonStack, clearButton] {
			view.requireHorizontalSize()
		}

		clearButton.wantsLayer = true
		clearButton.layer?.masksToBounds = false
		clearButton.layer?.opacity = 0
		clearButton.isEnabled = false
		clearButton.configureAsAccessibleButton(label: "Clear Today Tabs")
		clearButton.onClick = { [weak self] in self?.onClear?() }
		clearButton.onHoverChanged = { [weak self] _ in self?.updateClearColors() }
		clearButton.onPressChanged = { [weak self] pressed in self?.handleClearPress(pressed) }
		clearButton.addSubview(buttonStack)
		buttonStack.snp.makeConstraints { $0.leading.equalToSuperview().offset(2); $0.trailing.equalToSuperview(); $0.centerY.equalToSuperview() }

		addSubviews(line, trailingLine, clearButton)
		clearButton.snp.makeConstraints {
			$0.trailing.equalToSuperview().inset(2)
			$0.centerY.equalToSuperview()
			$0.height.equalTo(20)
		}
		line.snp.makeConstraints {
			$0.leading.equalToSuperview().offset(2)
			$0.trailing.equalTo(clearButton.snp.leading).offset(-8)
			$0.centerY.equalToSuperview()
			$0.height.equalTo(1)
		}
		trailingLine.snp.makeConstraints {
			$0.leading.equalTo(line.snp.trailing)
			$0.trailing.equalToSuperview().inset(2)
			$0.centerY.equalToSuperview()
			$0.height.equalTo(1)
		}
		updateClearColors()
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	func configure(palette: SpacePalette, hasPinnedAbove: Bool, isSidebarHovered: Bool) {
		let key = (palette, hasPinnedAbove)
		if let last = lastRenderKey, last == key, isClearVisible == isSidebarHovered { return }
		lastRenderKey = key
		self.palette = palette
		line.layer?.backgroundColor = palette.hairline.cgColor
		trailingLine.layer?.backgroundColor = palette.hairline.cgColor
		clearArrow.isHidden = !hasPinnedAbove
		if !hasPinnedAbove {
			clearArrow.layer?.removeAnimation(forKey: "arrowPressBounce")
		}
		updateClearColors()
		if isClearVisible != isSidebarHovered {
			setClearVisible(isSidebarHovered, animated: false)
		}
	}

	func setClearVisible(_ visible: Bool, animated: Bool) {
		let animate = animated && canAnimateMotion
		guard isClearVisible != visible || !animate else { return }
		isClearVisible = visible
		clearButton.isEnabled = visible
		if visible {
			clearButton.syncHover()
		}
		let timing = CAMediaTimingFunction(name: visible ? .easeOut : .easeIn)
		clearButton.layer?.setAnimated("opacity", to: visible ? 1 : 0, duration: 0.12, animated: animate, timing: timing, key: "clearFade")
		trailingLine.layer?.setAnimated("opacity", to: visible ? 0 : 1, duration: 0.12, animated: animate, timing: timing, key: "clearFade")
	}

	override func prepareForReuse() {
		super.prepareForReuse()
		onClear = nil
		lastRenderKey = nil
		clearArrow.layer?.removeAnimation(forKey: "arrowPressBounce")
		setClearVisible(false, animated: false)
	}

	private func updateClearColors() {
		let color = if clearButton.isPressed {
			palette.overlay(dark: 0.74, light: 0.70)
		} else if clearButton.isHovered {
			palette.primaryText
		} else {
			palette.overlay(dark: 0.38, light: 0.38)
		}
		clearLabel.textColor = color
		clearArrow.contentTintColor = color
	}

	private func handleClearPress(_ pressed: Bool) {
		updateClearColors()
		guard pressed, !clearArrow.isHidden, canAnimateMotion, let arrowLayer = clearArrow.layer else { return }
		let dy = arrowLayer.verticalDirection * 2.75
		arrowLayer.removeAnimation(forKey: "arrowPressBounce")
		arrowLayer.animateKeyframes(
			"transform.translation.y",
			values: [CGFloat(0), dy, CGFloat(0)],
			keyTimes: [0, 0.5, 1],
			duration: 0.20,
			timingFunctions: [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn)],
			key: "arrowPressBounce"
		)
	}
}

struct SidebarFooterView: View {
	let store: BrowserStore
	let updater: AppUpdater?
	let isAgentPopoverOpen: Bool
	let onToggleAgentPopover: () -> Void
	let onTogglePlayPause: (UUID, Bool) -> Void
	let onToggleMute: (UUID) -> Void
	let onTogglePiP: (UUID) -> Void
	let onRestartAndUpdate: () -> Void
	let onOpenReleaseNotes: (URL) -> Void
	let onDismissUpdated: () -> Void
	let onUpdateHintInteractingChanged: (Bool) -> Void
	let onRestingHeightChanged: (CGFloat) -> Void

	@Environment(\.accessibilityReduceMotion) private var reduceMotion
	@State private var isUpdateHintExpanded = false

	var body: some View {
		let track = store.primaryNowPlaying
		let agentLabel = store.sidebarAgentIndicatorLabel
		let updateHint = updater?.hint
		let hasContent = track != nil || agentLabel != nil || updateHint != nil
		let palette = store.activeSpace.palette
		let (accent, primary, secondary) = (Color(nsColor: palette.accent), Color(nsColor: palette.primaryText), Color(nsColor: palette.secondaryText))

		VStack(spacing: 6) {
			if let track {
				let subtitle = [track.artist, track.album].compactMap { $0?.nonEmptyTrimmed }.joined(separator: " · ")
				HStack(spacing: 8) {
					Image(systemName: track.isPlaying ? "waveform" : "music.note")
						.font(.system(size: 12, weight: .semibold))
						.foregroundStyle(track.isPlaying ? accent : secondary)
						.frame(width: 16, height: 16)
					VStack(alignment: .leading, spacing: 1) {
						Text(track.title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(primary).lineLimit(1)
						if !subtitle.isEmpty {
							Text(subtitle).font(.system(size: 10)).foregroundStyle(secondary).lineLimit(1)
						}
					}
					Spacer(minLength: 4)
					HStack(spacing: 2) {
						if track.canTogglePictureInPicture || track.isPictureInPicture {
							miniButton(track.isPictureInPicture ? "pip.exit" : "pip.enter", "Picture in Picture", secondary) { onTogglePiP(track.tabID) }
						}
						miniButton(track.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", "Mute / Unmute", secondary) { onToggleMute(track.tabID) }
						miniButton(track.isPlaying ? "pause.fill" : "play.fill", "Play / Pause", primary) { onTogglePlayPause(track.tabID, track.isPlaying) }
					}
				}
				.padding(.leading, 9).padding(.trailing, 7).frame(height: 44)
				.background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(nsColor: palette.pillFill)).stroke(primary.opacity(0.12), lineWidth: 0.5))
				.contentShape(Rectangle())
				.onTapGesture { store.selectTab(track.tabID) }
			}
			if let agentLabel {
				SidebarAgentIndicatorPill(
					label: agentLabel,
					palette: palette,
					isActive: isAgentPopoverOpen || store.activeTab?.kind == .agent,
					onTap: onToggleAgentPopover
				)
			}
			if let updateHint {
				SidebarUpdateHintCard(
					hint: updateHint,
					palette: palette,
					isExpanded: $isUpdateHintExpanded,
					onRestartAndUpdate: onRestartAndUpdate,
					onOpenReleaseNotes: onOpenReleaseNotes,
					onDismissUpdated: onDismissUpdated,
					onInteractingChanged: onUpdateHintInteractingChanged
				)
				.transition(.move(edge: .bottom).combined(with: .opacity))
			}
		}
		.padding(.top, hasContent ? 6 : 0)
		.animation(
			reduceMotion ? nil : (updateHint != nil ? .spring(response: 0.55, dampingFraction: 0.58) : .easeIn(duration: 0.25)),
			value: updateHint
		)
		.animation(reduceMotion ? nil : .mosaicEaseOut(duration: SpaceThemeSwatches.blendDuration), value: palette)
		.onChange(of: updateHint) {
			if updateHint != .available {
				isUpdateHintExpanded = false
			}
		}
		.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
			guard !(updateHint == .available && isUpdateHintExpanded) else { return }
			onRestingHeightChanged(height)
		}
	}

	private func miniButton(_ symbol: String, _ help: String, _ color: Color, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(color).frame(width: 21, height: 21).contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.help(help)
	}
}

@MainActor
final class SidebarFadeScrimView: NSView {
	let fadeHeight: CGFloat
	private let scrimLayer = CAGradientLayer()
	private var isScrimVisible: Bool

	init(fadeHeight: CGFloat, initiallyHidden: Bool = false) {
		self.fadeHeight = fadeHeight
		isScrimVisible = !initiallyHidden
		super.init(frame: .zero)
		wantsLayer = true
		if initiallyHidden {
			alphaValue = 0
			isHidden = true
		}
		scrimLayer.startPoint = CGPoint(x: 0.5, y: 1)
		scrimLayer.endPoint = CGPoint(x: 0.5, y: 0)
		layer?.addSublayer(scrimLayer)
		applyPalette(.default)
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func hitTest(_: NSPoint) -> NSView? {
		nil
	}

	override func layout() {
		super.layout()
		CATransaction.withoutAnimation {
			scrimLayer.frame = bounds
			guard bounds.height > 0 else { return }
			let fadeEnd = min(1, Double(fadeHeight / bounds.height))
			scrimLayer.locations = [0, NSNumber(value: fadeEnd * 0.58), NSNumber(value: fadeEnd), 1]
		}
	}

	func applyPalette(_ palette: SpacePalette, animatedDuration: CFTimeInterval = 0) {
		let base = palette.gradientStops[palette.gradientStops.count / 2]
		let colors = [base.withAlphaComponent(0).cgColor, base.withAlphaComponent(0.84).cgColor, base.cgColor, base.cgColor]
		if animatedDuration > 0, scrimLayer.colors != nil {
			scrimLayer.animate("colors", to: colors, duration: animatedDuration, timing: .mosaicEaseOut, key: "scrimColors")
		} else {
			CATransaction.withoutAnimation {
				scrimLayer.removeAnimation(forKey: "scrimColors")
				scrimLayer.colors = colors
			}
		}
	}

	func setVisible(_ visible: Bool, animated: Bool) {
		guard isScrimVisible != visible else { return }
		isScrimVisible = visible
		guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
			alphaValue = visible ? 1 : 0
			isHidden = !visible
			return
		}
		if visible {
			isHidden = false
		}
		NSAnimationContext.runAnimationGroup { ctx in
			ctx.duration = visible ? 0.18 : 0.22
			ctx.timingFunction = CAMediaTimingFunction(name: visible ? .easeOut : .easeIn)
			animator().alphaValue = visible ? 1 : 0
		} completionHandler: { [weak self] in
			MainActor.assumeIsolated {
				guard let self, !self.isScrimVisible else { return }
				self.isHidden = true
			}
		}
	}
}
