import AppKit
import SnapKit

@MainActor
final class FavoritesGridView: NSView {
	var onSelect: ((UUID) -> Void)?
	var onDropTab: ((UUID, Int) -> Void)?
	var makeContextMenu: ((TabRecord) -> NSMenu)?
	var allowsDragging = true

	private let stackView = NSStackView.make(.vertical, spacing: 8, alignment: .width, distribution: .fillEqually)
	private let emptyDropLabel = NSTextField(labelWithString: "Drop to add Favorite")
	private var heightConstraint: Constraint?
	private var tiles: [FavoriteTileButton] = []
	private var columnsCount = 2
	private var isDragActive = false
	private var isDropTargeted = false
	private var lastPalette: SpacePalette = .default

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		styleRounded(radius: 11)
		addSubviews(stackView, emptyDropLabel)
		stackView.pinEdges(to: self)
		emptyDropLabel.configureLabel(size: 12, weight: .medium)
		emptyDropLabel.isHidden = true
		emptyDropLabel.snp.makeConstraints { $0.center.equalToSuperview() }
		snp.makeConstraints { heightConstraint = $0.height.equalTo(0).priority(.high).constraint }
		registerForDraggedTypes([mosaicTabDragPasteboardType])
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	func setDragActive(_ active: Bool, palette: SpacePalette) {
		guard allowsDragging || !active, isDragActive != active else { return }
		isDragActive = active
		lastPalette = palette
		if !active {
			isDropTargeted = false
		}
		syncEmptyAndDropAppearance()
	}

	private func syncEmptyAndDropAppearance() {
		let showEmptySlot = tiles.isEmpty && isDragActive
		emptyDropLabel.isHidden = !showEmptySlot
		emptyDropLabel.textColor = lastPalette.secondaryText
		if tiles.isEmpty {
			isHidden = !showEmptySlot
			heightConstraint?.update(offset: showEmptySlot ? 48 : 0)
		}
		if isDropTargeted {
			layer?.backgroundColor = lastPalette.hoverFill.cgColor
			layer?.borderWidth = 1.5
			layer?.borderColor = lastPalette.primaryText.withAlphaComponent(0.45).cgColor
		} else if showEmptySlot {
			layer?.backgroundColor = lastPalette.pillFill.cgColor
			layer?.borderWidth = 1
			layer?.borderColor = lastPalette.hairline.cgColor
		} else {
			layer?.backgroundColor = NSColor.clear.cgColor
			layer?.borderWidth = 0
		}
	}

	override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
		guard allowsDragging, sender.draggingPasteboard.string(forType: mosaicTabDragPasteboardType) != nil else { return [] }
		isDropTargeted = true; syncEmptyAndDropAppearance(); return .move
	}

	override func draggingExited(_: (any NSDraggingInfo)?) {
		isDropTargeted = false; syncEmptyAndDropAppearance()
	}

	override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
		isDropTargeted = false; isDragActive = false; syncEmptyAndDropAppearance()
		guard allowsDragging,
		      let raw = sender.draggingPasteboard.string(forType: mosaicTabDragPasteboardType),
		      let tabID = UUID(uuidString: raw) else { return false }
		let index: Int
		if tiles.isEmpty || bounds.width <= 0 {
			index = 0
		} else {
			let pt = convert(sender.draggingLocation, from: nil)
			let row = max(0, Int((bounds.height - pt.y) / 56))
			let col = max(0, min(columnsCount - 1, Int(pt.x / (bounds.width / CGFloat(columnsCount)))))
			index = min(tiles.count, row * columnsCount + col)
		}
		onDropTab?(tabID, index)
		return true
	}

	func update(
		tabs: [TabRecord], activeTabID: UUID?, isAudioPlaying: (UUID) -> Bool,
		palette: SpacePalette, peekIndicators: [UUID: ActivePeekIndicator] = [:],
		animateReorder: Bool = false
	) {
		lastPalette = palette
		guard !tabs.isEmpty else {
			guard !tiles.isEmpty || isDragActive || isDropTargeted || !isHidden else { return }
			if !tiles.isEmpty {
				tiles.removeAll(); stackView.clearArrangedSubviews()
			}
			syncEmptyAndDropAppearance()
			return
		}
		isHidden = false
		var oldTileOrigins: [UUID: CGPoint] = [:]
		if tabs.map(\.id) != tiles.map(\.tabID) {
			if animateReorder {
				oldTileOrigins = Dictionary(uniqueKeysWithValues: tiles.map { tile in
					let origin = tile.convert(tile.bounds, to: self).origin
					let live = tile.layer?.liveTranslation ?? .zero
					return (tile.tabID, CGPoint(x: origin.x + live.x, y: origin.y + live.y))
				})
			}
			stackView.clearArrangedSubviews()
			tiles.removeAll()
			let columns = min(4, max(1, tabs.count))
			columnsCount = columns
			let rows = (tabs.count + columns - 1) / columns
			for r in 0..<rows {
				let rowStack = NSStackView.make(.horizontal, spacing: 8, distribution: .fillEqually)
				for c in 0..<columns {
					let idx = r * columns + c
					if idx < tabs.count {
						let tabID = tabs[idx].id
						let tile = FavoriteTileButton(tabID: tabID, allowsDragging: allowsDragging)
						tile.onClick = { [weak self] in self?.onSelect?(tabID) }
						tiles.append(tile)
						rowStack.addArrangedSubview(tile)
					} else {
						rowStack.addArrangedSubview(NSView())
					}
				}
				stackView.addArrangedSubview(rowStack)
				rowStack.snp.makeConstraints { $0.height.equalTo(48) }
			}
			heightConstraint?.update(offset: CGFloat(rows) * 48 + CGFloat(max(0, rows - 1)) * 8)
		}
		for (tile, tab) in zip(tiles, tabs) {
			tile.configure(
				tab: tab, favicon: FaviconCache.shared.cachedImage(for: tab),
				isSelected: tab.id == activeTabID, isAudioPlaying: isAudioPlaying(tab.id),
				palette: palette, peekIndicator: peekIndicators[tab.id]
			)
			tile.contextMenuProvider = { [weak self] in self?.makeContextMenu?(tab) }
		}
		if !oldTileOrigins.isEmpty {
			layoutSubtreeIfNeeded()
			for tile in tiles {
				guard let old = oldTileOrigins[tile.tabID], let layer = tile.layer else { continue }
				let cur = tile.convert(tile.bounds, to: self).origin
				layer.animateSlide(from: CGPoint(x: old.x - cur.x, y: old.y - cur.y), duration: 0.125, key: "favoriteSlide")
			}
		}
		syncEmptyAndDropAppearance()
	}
}

@MainActor
private final class FavoriteTileButton: ClickableView, NSDraggingSource {
	let tabID: UUID
	private let faviconView = NSImageView()
	private let fallbackLabel = NSTextField(labelWithString: "")
	private let audioBadge = NSImageView()
	private let peekBadge = PeekBadgeView(iconSize: 18, iconRadius: 4, fill: .black, shadowed: true)
	private struct RenderState: Equatable {
		let title: String
		let url: String
		let isMuted: Bool
		let isSelected: Bool
		let isAudioPlaying: Bool
		let faviconID: ObjectIdentifier?
		let palette: SpacePalette
		let peekIndicator: ActivePeekIndicator?
	}

	private var isSelected = false
	private var palette: SpacePalette = .default
	private var lastRenderState: RenderState?

	init(tabID: UUID, allowsDragging: Bool) {
		self.tabID = tabID
		super.init(frame: .zero)
		styleRounded(radius: 11)
		dragThreshold = 5
		if allowsDragging {
			onBeginDrag = { [weak self] event in
				guard let self else { return false }
				let pb = NSPasteboardItem()
				pb.setString(self.tabID.uuidString, forType: mosaicTabDragPasteboardType)
				let drag = NSDraggingItem(pasteboardWriter: pb)
				drag.setDraggingFrame(self.bounds, contents: self.snapshotImage())
				self.beginDraggingSession(with: [drag], event: event, source: self)
				return true
			}
		}
		faviconView.styleRounded(radius: 4, clips: true)
		fallbackLabel.configureLabel(size: 13, weight: .semibold)
		audioBadge.isHidden = true
		addSubviews(faviconView, fallbackLabel, audioBadge, peekBadge)
		faviconView.snp.makeConstraints { $0.center.equalToSuperview(); $0.size.equalTo(18) }
		fallbackLabel.snp.makeConstraints { $0.center.equalToSuperview() }
		audioBadge.snp.makeConstraints { $0.trailing.equalToSuperview().inset(5); $0.bottom.equalToSuperview().inset(4); $0.size.equalTo(10) }
		peekBadge.snp.makeConstraints { $0.trailing.equalToSuperview().offset(4); $0.top.equalToSuperview().offset(-4) }
	}

	func configure(tab: TabRecord, favicon: NSImage?, isSelected: Bool, isAudioPlaying: Bool, palette: SpacePalette, peekIndicator: ActivePeekIndicator?) {
		let state = RenderState(
			title: tab.displayTitle, url: tab.url, isMuted: tab.isMuted, isSelected: isSelected,
			isAudioPlaying: isAudioPlaying, faviconID: favicon.map(ObjectIdentifier.init), palette: palette, peekIndicator: peekIndicator
		)
		guard lastRenderState != state else { return }
		lastRenderState = state
		self.isSelected = isSelected
		self.palette = palette
		toolTip = tab.displayTitle
		faviconView.image = favicon
		faviconView.isHidden = favicon == nil
		fallbackLabel.isHidden = favicon != nil
		if favicon == nil {
			let host = URL(string: tab.url)?.normalizedHost ?? ""
			fallbackLabel.stringValue = String(tab.displayTitle.first ?? host.first ?? "•").uppercased()
			fallbackLabel.textColor = palette.primaryText
		}
		let showAudio = isAudioPlaying || tab.isMuted
		audioBadge.isHidden = !showAudio
		if showAudio {
			audioBadge.image = NSImage(systemSymbolName: tab.audioSymbolName, accessibilityDescription: nil)
			audioBadge.contentTintColor = palette.secondaryText
		}
		peekBadge.configure(indicator: peekIndicator, fallbackTint: .white.withAlphaComponent(0.8))
		updateAppearance()
	}

	override func hoverDidChange() {
		updateAppearance()
	}

	private func updateAppearance() {
		if isSelected {
			layer?.backgroundColor = palette.selectedFill.cgColor
			layer?.borderWidth = 1
			layer?.borderColor = palette.primaryText.withAlphaComponent(0.28).cgColor
		} else {
			let fill = isHovered ? palette.overlay(dark: 0.13, light: 0.10) : palette.overlay(dark: 0.085, light: 0.06)
			layer?.backgroundColor = fill.cgColor
			layer?.borderWidth = 0.5
			layer?.borderColor = palette.hairline.cgColor
		}
	}

	func draggingSession(_: NSDraggingSession, sourceOperationMaskFor _: NSDraggingContext) -> NSDragOperation {
		.move
	}
}
