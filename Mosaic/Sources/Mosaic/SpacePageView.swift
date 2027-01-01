import AppKit
import SnapKit

let mosaicTabDragPasteboardType = NSPasteboard.PasteboardType("build.miguel.Mosaic.tabID")
let mosaicFolderDragPasteboardType = NSPasteboard.PasteboardType("build.miguel.Mosaic.folderID")

@MainActor
final class SidebarNode: NSObject {
	enum Kind: Hashable { case folder(UUID), tab(UUID), divider, newTabButton }
	let kind: Kind
	init(_ kind: Kind) {
		self.kind = kind
	}
}

@MainActor
private final class SidebarScrollView: NSScrollView {
	var onScrollWheel: ((NSEvent) -> Bool)?
	var onScrollChanged: (() -> Void)?

	override func scrollWheel(with event: NSEvent) {
		if onScrollWheel?(event) != true {
			super.scrollWheel(with: event)
		}
	}

	override func reflectScrolledClipView(_ cView: NSClipView) {
		super.reflectScrolledClipView(cView)
		onScrollChanged?()
	}
}

@MainActor
private final class FlippedView: NSView {
	override var isFlipped: Bool { true }
}

@MainActor
final class FullWidthOutlineView: NSOutlineView {
	var contextMenuProvider: ((Int) -> NSMenu?)?

	override func frameOfOutlineCell(atRow _: Int) -> NSRect {
		.zero
	}

	override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
		var rect = super.frameOfCell(atColumn: column, row: row)
		let indent = CGFloat(max(0, level(forRow: row))) * indentationPerLevel
		rect.origin.x = indent
		rect.size.width = max(0, (enclosingScrollView?.contentView.bounds.width ?? bounds.width) - indent)
		return rect
	}

	/// Bypass super.menu(for:) so NSTableView doesn't draw its rectangular context-menu outline over pill rows.
	override func menu(for event: NSEvent) -> NSMenu? {
		contextMenuProvider?(row(at: convert(event.locationInWindow, from: nil)))
	}
}

@MainActor
final class SpacePageView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {
	let store: BrowserStore
	weak var sidebar: SidebarViewController?
	private(set) var spaceID: UUID

	let favoritesGrid = FavoritesGridView()
	private let contentContainer = NSView()
	let spaceHeaderRow = ClickableView()

	private var contentTopOffset: CGFloat {
		favoritesGrid.isHidden ? 7 : 10
	}

	private var contentTopConstraint: Constraint?
	let spaceHeaderEmoji = NSTextField(labelWithString: "")
	let spaceHeaderBadge = NSView()
	private let spaceHeaderPrivateIcon = NSImageView()
	let spaceHeaderChevronLayer = CALayer()
	let spaceHeaderLabel = NSTextField(labelWithString: "")
	let spaceMenuButton = HoverIconButton(cornerRadius: 6)
	let spaceDoneButton = ClickableView()
	private let spaceDoneLabel = NSTextField(labelWithString: "Done")
	private let spaceHeaderTrailingStack = NSStackView.make(.horizontal, spacing: 0)
	private(set) var isRenamingSpace = false
	private let scrollView = SidebarScrollView()
	let outlineView = FullWidthOutlineView()

	enum SelectionOverride: Equatable { case live, frozen(UUID?) }

	enum OutlineTransition: Equatable {
		case pinnedSection(collapsing: Bool)
		case folder(collapsing: Bool)
		case clearToday
		case restoreTabs
		case reorder

		var isCollapsing: Bool {
			switch self {
				case let .pinnedSection(c), let .folder(c): c
				case .clearToday: true
				case .restoreTabs, .reorder: false
			}
		}
	}

	private typealias RowEntry = (row: Int, kind: SidebarNode.Kind, rect: NSRect)

	struct OutlineStructure: Equatable {
		let spaceID: UUID
		let isPinnedExpanded: Bool
		let rootKinds: [SidebarNode.Kind]
		let childKinds: [UUID: [SidebarNode.Kind]]
		let folderStates: [UUID: Bool]
	}

	private enum DragItem {
		case tab(UUID)
		case folder(UUID)

		init?(pasteboard: NSPasteboard) {
			if let id = pasteboard.string(forType: mosaicTabDragPasteboardType).flatMap(UUID.init(uuidString:)) {
				self = .tab(id)
			} else if let id = pasteboard.string(forType: mosaicFolderDragPasteboardType).flatMap(UUID.init(uuidString:)) {
				self = .folder(id)
			} else {
				return nil
			}
		}

		var id: UUID {
			switch self { case let .tab(id), let .folder(id): id }
		}
	}

	private enum DropTarget {
		case pinned(DragItem, folderID: UUID?, gapIndex: Int?)
		case today(tabID: UUID, gapIndex: Int)
	}

	private var rootNodes: [SidebarNode] = []
	private var folderChildNodes: [UUID: [SidebarNode]] = [:]
	private var nodeCache: [SidebarNode.Kind: SidebarNode] = [:]
	private var lastOutlineStructure: OutlineStructure?
	private var hasTodayTabs = false
	private var hasPinnedAbove = false
	private(set) var palette: SpacePalette = .default
	private var isReloadingOutline = false
	private(set) var isDraggingOutlineItem = false
	private var selectionOverride: SelectionOverride = .live
	private var renderedActiveTabID: UUID?
	private var renderedTheme: SpaceTheme?
	private let outlineAnimation = LayerAnimationSession()
	var pendingOutlineTransition: OutlineTransition?
	var isDirty = false

	private(set) var hasBottomOverflow = false

	private func syncBottomOverflow() {
		let overflow: Bool = if scrollView.bounds.height > 0, outlineView.numberOfRows > 0 {
			outlineView.rect(ofRow: outlineView.numberOfRows - 1).maxY - outlineView.intercellSpacing.height / 2 > scrollView.documentVisibleRect.maxY + 1
		} else {
			false
		}
		guard overflow != hasBottomOverflow else { return }
		hasBottomOverflow = overflow
		sidebar?.updateBottomBarDivider(for: self)
	}

	var isTransitioning: Bool {
		selectionOverride != .live
	}

	private var effectiveActiveTabID: UUID? {
		resolvedActiveTabID(for: selectionOverride)
	}

	private func resolvedActiveTabID(for override: SelectionOverride) -> UUID? {
		switch override {
			case .live: store.activeTabID
			case let .frozen(id): id
		}
	}

	private var peekIndicators: [UUID: ActivePeekIndicator] {
		isTransitioning ? [:] : (sidebar?.peekIndicators ?? [:])
	}

	init(space: Space, store: BrowserStore, sidebar: SidebarViewController, selectionOverride: SelectionOverride = .live) {
		spaceID = space.id
		self.store = store
		self.sidebar = sidebar
		self.selectionOverride = selectionOverride
		super.init(frame: .zero)
		wantsLayer = true
		translatesAutoresizingMaskIntoConstraints = true
		autoresizingMask = [.width, .height]
		contentContainer.wantsLayer = true
		buildViews()
		applySpace(space)
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func hitTest(_ point: NSPoint) -> NSView? {
		isTransitioning ? nil : super.hitTest(point)
	}

	override func layout() {
		super.layout()
		let clipWidth = scrollView.contentView.bounds.width
		if clipWidth > 0, abs(outlineView.frame.width - clipWidth) > 0.5 || abs((outlineView.tableColumns.first?.width ?? 0) - clipWidth) > 0.5 {
			outlineView.tableColumns.first?.width = clipWidth
			outlineView.frame.size.width = clipWidth
			outlineView.tile()
		}
		syncBottomOverflow()
	}

	// MARK: - Space & Transition Lifecycle

	func applySpace(_ space: Space) {
		spaceID = space.id
		isDirty = false
		applySpaceHeader(for: space)
		reloadContent(for: space)
	}

	func refreshIfNeeded(for space: Space) {
		let needsRefresh = isDirty || spaceID != space.id || renderedTheme != space.theme
			|| renderedActiveTabID != effectiveActiveTabID || (!isRenamingSpace && spaceHeaderLabel.stringValue != space.name)
		if needsRefresh {
			applySpace(space)
		}
	}

	func beginTransition(activeTabID: UUID?) {
		endSpaceRename(commit: true)
		sidebar?.endPickingSpaceIcon()
		outlineAnimation.finishPending()
		selectionOverride = .frozen(activeTabID)
	}

	func prepareAsNeighbor(for space: Space, activeTabID: UUID?) {
		selectionOverride = .frozen(activeTabID)
		refreshIfNeeded(for: space)
	}

	func setSlideOffset(_ offsetX: CGFloat, splitFavoritesOffset: CGFloat? = nil) {
		let tx = CATransform3DMakeTranslation(offsetX, 0, 0)
		if let favOffset = splitFavoritesOffset {
			contentContainer.layer?.sublayerTransform = tx
			favoritesGrid.layer?.transform = CATransform3DMakeTranslation(favOffset, 0, 0)
		} else {
			layer?.sublayerTransform = tx
		}
	}

	func animateSlide(from: CGFloat, to: CGFloat, splitFavorites: (from: CGFloat, to: CGFloat)? = nil, initialVelocity: CGFloat) {
		if let fav = splitFavorites {
			contentContainer.layer?.animateSpaceSlide(from: from, to: to, initialVelocity: initialVelocity)
			if abs(fav.to - fav.from) > 0.5 {
				favoritesGrid.layer?.animateSpaceSlide(from: fav.from, to: fav.to, keyPath: "transform.translation.x", initialVelocity: initialVelocity)
			} else {
				CATransaction.withoutAnimation { favoritesGrid.layer?.transform = CATransform3DMakeTranslation(fav.to, 0, 0) }
			}
		} else {
			layer?.animateSpaceSlide(from: from, to: to, initialVelocity: initialVelocity)
		}
	}

	func animateFlipIn(from sourceRowRect: NSRect, in coordinateView: NSView, hadCustomEmoji: Bool) {
		let targetRect = coordinateView.convert(spaceHeaderRow.bounds, from: spaceHeaderRow)
		let dx = sourceRowRect.minX - targetRect.minX
		let dy = sourceRowRect.minY - targetRect.minY
		spaceHeaderRow.layer?.animateSpring("transform.translation.x", from: dx, to: CGFloat(0), stiffness: 340, damping: 32, maxDuration: 0.36, key: "flipX")
		spaceHeaderRow.layer?.animateSpring("transform.translation.y", from: dy, to: CGFloat(0), stiffness: 340, damping: 32, maxDuration: 0.36, key: "flipY")
		spaceHeaderRow.layer?.animate("backgroundColor", from: palette.pillFill.cgColor, to: NSColor.clear.cgColor, duration: 0.18, timing: .mosaicEaseOut, key: "flipFill")
		if !hadCustomEmoji {
			spaceHeaderEmoji.wantsLayer = true
			spaceHeaderEmoji.layer?.animate("opacity", from: Float(0), to: Float(1), duration: 0.18, timing: .mosaicEaseOut, key: "flipEmoji")
		}
		for body in [favoritesGrid, scrollView] as [NSView] {
			body.wantsLayer = true
			body.layer?.animate("opacity", from: Float(0), to: Float(1), duration: 0.22, delay: 0.08, timing: .mosaicEaseOut, key: "flipBody")
		}
	}

	func endTransition(refresh: Bool) {
		for layer in [layer, contentContainer.layer, favoritesGrid.layer, spaceHeaderRow.layer].compactMap(\.self) {
			for key in ["spaceSlide", "flipX", "flipY", "flipFill"] {
				layer.removeAnimation(forKey: key)
			}
			layer.transform = CATransform3DIdentity
			layer.sublayerTransform = CATransform3DIdentity
		}
		spaceHeaderEmoji.layer?.removeAnimation(forKey: "flipEmoji")
		spaceHeaderEmoji.layer?.opacity = 1
		for body in [favoritesGrid, scrollView] as [NSView] {
			body.layer?.removeAnimation(forKey: "flipBody")
			body.layer?.opacity = 1
		}
		guard isTransitioning else { return }
		selectionOverride = .live
		appearance = nil
		favoritesGrid.alphaValue = 1
		if refresh, let space = store.spaces[id: spaceID] {
			refreshIfNeeded(for: space)
			setSidebarHovered(sidebar?.isSidebarHovered ?? false, animated: false)
		}
	}

	func setSidebarHovered(_ hovered: Bool, animated: Bool) {
		guard let dividerNode = nodeCache[.divider] else { return }
		let row = outlineView.row(forItem: dividerNode)
		guard row >= 0,
		      let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarDividerCellView else { return }
		cell.setClearVisible(!isTransitioning && hovered, animated: animated)
	}

	// MARK: - Inline Space Rename

	func beginRenamingSpace() {
		guard !store.isPrivate, !isRenamingSpace, !isTransitioning,
		      let space = store.spaces[id: spaceID] else { return }
		sidebar?.dismissTransientUI()
		isRenamingSpace = true
		spaceHeaderLabel.stringValue = space.name
		spaceHeaderLabel.isEditable = true
		spaceHeaderLabel.isSelectable = true
		spaceHeaderLabel.cell?.isScrollable = true
		spaceHeaderLabel.lineBreakMode = .byClipping
		updateSpaceHeaderAppearance()
		spaceDoneButton.syncHover()
		spaceHeaderRow.layoutSubtreeIfNeeded()
		window?.makeFirstResponder(spaceHeaderLabel)
		(spaceHeaderLabel.currentEditor() as? NSTextView)?.selectAll(nil)
	}

	func endSpaceRename(commit: Bool) {
		guard isRenamingSpace else { return }
		let editedText = spaceHeaderLabel.currentEditor()?.string ?? spaceHeaderLabel.stringValue
		isRenamingSpace = false
		if let window, let editor = spaceHeaderLabel.currentEditor(), window.firstResponder === editor {
			window.makeFirstResponder(nil)
		}
		spaceHeaderLabel.isEditable = false
		spaceHeaderLabel.isSelectable = false
		spaceHeaderLabel.cell?.isScrollable = false
		spaceHeaderLabel.lineBreakMode = .byTruncatingTail
		if commit, let trimmed = editedText.nonEmptyTrimmed, store.spaces[id: spaceID]?.name != trimmed {
			store.updateSpace(spaceID, name: trimmed)
		}
		if let space = store.spaces[id: spaceID] {
			spaceHeaderLabel.stringValue = space.name
		}
		spaceHeaderRow.syncHover()
		updateSpaceHeaderAppearance()
		sidebar?.host?.transientSidebarUIDidDismiss()
	}

	private func updateSpaceDoneButtonColor() {
		spaceDoneLabel.textColor = if spaceDoneButton.isPressed {
			palette.primaryText.withAlphaComponent(0.78)
		} else if spaceDoneButton.isHovered {
			palette.primaryText
		} else {
			palette.primaryText.withAlphaComponent(0.62)
		}
	}

	func controlTextDidEndEditing(_: Notification) {
		endSpaceRename(commit: true)
	}

	func control(_: NSControl, textView _: NSTextView, doCommandBy selector: Selector) -> Bool {
		guard isRenamingSpace else { return false }
		if selector == #selector(NSResponder.insertNewline(_:)) {
			endSpaceRename(commit: true)
			return true
		}
		if selector == #selector(NSResponder.cancelOperation(_:)) {
			endSpaceRename(commit: false)
			return true
		}
		return false
	}

	// MARK: - Updates & Scrolling

	func updateSpaceHeaderAppearance(animated: Bool = false) {
		guard !store.isPrivate, let space = store.spaces[id: spaceID] else { return }
		let hovered = !isTransitioning && !isRenamingSpace && sidebar?.isPickingSpaceIcon != true && spaceHeaderRow.isHovered
		let collapsed = !space.isPinnedExpanded
		let showChevron = collapsed || hovered
		let wasShowingChevron = !spaceHeaderChevronLayer.isHidden
		spaceHeaderEmoji.stringValue = space.iconName
		spaceHeaderEmoji.isHidden = showChevron
		let targetAngle: CGFloat = collapsed ? 0 : spaceHeaderChevronLayer.verticalDirection * (.pi / 2)
		spaceHeaderChevronLayer.setAnimated("transform.rotation.z", to: targetAngle, duration: 0.16, animated: animated && wasShowingChevron && showChevron && canAnimateMotion, key: "chevronRotation")
		CATransaction.withoutAnimation { spaceHeaderChevronLayer.isHidden = !showChevron }
		spaceHeaderRow.layer?.backgroundColor = (hovered ? palette.hoverFill : .clear).cgColor
		spaceMenuButton.isHidden = !hovered
		spaceDoneButton.isHidden = !isRenamingSpace
		updateSpaceDoneButtonColor()
	}

	private func resolveSpace(_ space: Space?) -> Space? {
		guard let space = space ?? store.spaces[id: spaceID] else { return nil }
		let theme = space.theme
		if renderedTheme != theme {
			renderedTheme = theme
			palette = SpacePalette(theme: theme)
		}
		return space
	}

	func applySpaceHeader(for space: Space? = nil) {
		guard let space = resolveSpace(space) else { return }
		let primary = palette.primaryText
		if store.isPrivate {
			spaceHeaderPrivateIcon.contentTintColor = primary.withAlphaComponent(0.85)
		} else {
			spaceHeaderChevronLayer.setSymbol("chevron.right", pointSize: 12, weight: .semibold, color: primary.withAlphaComponent(0.85), scale: window?.backingScaleFactor ?? 2)
		}
		if !isRenamingSpace {
			spaceHeaderLabel.stringValue = space.name
		}
		spaceHeaderLabel.textColor = primary.withAlphaComponent(0.76)
		spaceMenuButton.contentTintColor = primary.withAlphaComponent(0.75)
		spaceMenuButton.hoverFill = palette.hoverFill
		updateSpaceHeaderAppearance()
	}

	func reloadContent(for space: Space? = nil) {
		guard let space = resolveSpace(space) else { return }
		isDirty = false
		renderedActiveTabID = effectiveActiveTabID
		reloadFavorites(for: space, animateReorder: pendingOutlineTransition == .reorder && !isTransitioning && canAnimateMotion)
		reloadOutline(for: space)
	}

	func reloadFavorites(for space: Space? = nil, selectionOverride override: SelectionOverride? = nil, animateReorder: Bool = false) {
		guard let space = resolveSpace(space) else { return }
		let wasHidden = favoritesGrid.isHidden
		favoritesGrid.update(
			tabs: store.favorites(for: space.profileID),
			activeTabID: resolvedActiveTabID(for: override ?? selectionOverride),
			isAudioPlaying: { [weak self] in self?.store.runtimeState(for: $0).isAudioPlaying ?? false },
			palette: palette,
			peekIndicators: peekIndicators,
			animateReorder: animateReorder
		)
		if favoritesGrid.isHidden != wasHidden {
			contentTopConstraint?.update(offset: contentTopOffset)
		}
	}

	func reloadOutline(for space: Space? = nil, animated: Bool = true) {
		guard let space = resolveSpace(space) else { return }
		var span = PerformanceMonitor.shared.beginMain("sidebar.reload")
		defer { span.end() }
		renderedActiveTabID = effectiveActiveTabID
		let activeAncestors: Set<UUID> = effectiveActiveTabID.flatMap { store.tabs[id: $0] }
			.flatMap { $0.spaceID == space.id && $0.kind == .pinned ? Set(store.folderAncestors(of: $0.folderID)) : nil } ?? []
		let oldStructure = lastOutlineStructure
		let structure = buildOutlineNodes(for: space.id, activeAncestors: activeAncestors)
		isReloadingOutline = true
		defer { isReloadingOutline = false }

		let pending = pendingOutlineTransition
		pendingOutlineTransition = nil
		let isFullReload = oldStructure != structure
		var didAnimate = false
		if isFullReload { PerformanceMonitor.shared.count("sidebar_full") }

		if isFullReload {
			lastOutlineStructure = structure
			let canAnimate = animated && !isTransitioning && canAnimateMotion
			let transition = canAnimate ? Self.detectTransition(from: oldStructure, to: structure, pending: pending) : nil
			didAnimate = transition != nil
			let oldRows = transition != nil ? captureOutlineRows() : []
			outlineAnimation.finishPending()

			let oldVisibleRect = outlineView.visibleRect
			var oldIcons: [SidebarNode.Kind: (view: NSImageView, frame: NSRect)] = [:]
			if let transition, transition.isCollapsing {
				for entry in oldRows {
					if let icon = (outlineView.view(atColumn: 0, row: entry.row, makeIfNecessary: false) as? HoverTableCellView)?.collapseIconView {
						oldIcons[entry.kind] = (icon, icon.convert(icon.bounds, to: outlineView))
					}
				}
			}

			outlineView.reloadData()
			syncExpansion(in: rootNodes)
			if let transition {
				outlineView.tile()
				scrollView.layoutSubtreeIfNeeded()
				let scrollDelta = outlineView.visibleRect.minY - oldVisibleRect.minY
				animateToggle(transition, oldRows: oldRows, oldIcons: oldIcons, oldVisibleRect: oldVisibleRect, scrollDelta: scrollDelta)
			}
		} else {
			refreshVisibleCells()
		}

		if let activeID = effectiveActiveTabID, let row = outlineRow(forTabID: activeID) {
			if outlineView.selectedRow != row {
				outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
			}
		} else if outlineView.selectedRow >= 0 {
			outlineView.deselectAll(nil)
		}
		syncBottomOverflow()
		span.finish(minMs: 12, tally: true) { [
			"kind": isFullReload ? "full" : "cells",
			"rows": outlineView.numberOfRows,
			"animated": didAnimate,
		] }
	}

	private func syncExpansion(in nodes: [SidebarNode]) {
		for node in nodes {
			guard case let .folder(id) = node.kind else { continue }
			if let children = folderChildNodes[id], !children.isEmpty {
				outlineView.expandItem(node)
				syncExpansion(in: children)
			} else {
				outlineView.collapseItem(node)
			}
		}
	}

	static func detectTransition(from old: OutlineStructure?, to new: OutlineStructure, pending: OutlineTransition? = nil) -> OutlineTransition? {
		guard let old, old.spaceID == new.spaceID else { return nil }
		if pending == .clearToday, let oldNewTabIdx = old.rootKinds.firstIndex(of: .newTabButton) {
			let oldToday = Set(old.rootKinds.dropFirst(oldNewTabIdx + 1))
			let newToday: Set<SidebarNode.Kind> = new.rootKinds.firstIndex(of: .newTabButton)
				.map { Set(new.rootKinds.dropFirst($0 + 1)) } ?? []
			if !oldToday.subtracting(newToday).isEmpty {
				return .clearToday
			}
		}
		if pending == .reorder {
			return .reorder
		}
		if pending == .restoreTabs {
			let oldKinds = Set(old.rootKinds).union(old.childKinds.values.joined())
			let newKinds = Set(new.rootKinds).union(new.childKinds.values.joined())
			if newKinds.subtracting(oldKinds).contains(where: { if case .tab = $0 { true } else { false } }) {
				return .restoreTabs
			}
		}
		if old.isPinnedExpanded != new.isPinnedExpanded {
			let isToday: (SidebarNode.Kind) -> Bool = { $0 == .divider || $0 == .newTabButton }
			let tail: ([SidebarNode.Kind]) -> [SidebarNode.Kind] = { kinds in
				kinds.firstIndex(where: isToday).map { Array(kinds[$0...]) } ?? []
			}
			return tail(old.rootKinds) == tail(new.rootKinds) ? .pinnedSection(collapsing: !new.isPinnedExpanded) : nil
		}
		let toggled = new.folderStates.compactMap { id, expanded in
			old.folderStates[id].flatMap { $0 != expanded ? !expanded : nil }
		}
		guard toggled.count == 1, old.rootKinds == new.rootKinds else { return nil }
		return .folder(collapsing: toggled[0])
	}

	private static func drawerDuration(forHeight height: CGFloat, base: CFTimeInterval = 0.125) -> CFTimeInterval {
		min(0.18, max(base, Double(height) / 740))
	}

	private func captureOutlineRows() -> [RowEntry] {
		(0..<outlineView.numberOfRows).compactMap { row in
			guard let node = outlineView.item(atRow: row) as? SidebarNode else { return nil }
			var rect = outlineView.rect(ofRow: row)
			rect.origin.x = CGFloat(max(0, outlineView.level(forRow: row))) * outlineView.indentationPerLevel
			if let live = outlineView.rowView(atRow: row, makeIfNecessary: false)?.layer?.liveTranslation {
				rect.origin.x += live.x
				rect.origin.y += live.y
			}
			return (row, node.kind, rect)
		}
	}

	private func animateToggle(
		_ transition: OutlineTransition,
		oldRows: [RowEntry],
		oldIcons: [SidebarNode.Kind: (view: NSImageView, frame: NSRect)],
		oldVisibleRect: NSRect,
		scrollDelta: CGFloat
	) {
		let oldRects = Dictionary(oldRows.map { ($0.kind, $0.rect) }, uniquingKeysWith: { first, _ in first })
		let newRows = captureOutlineRows()
		let newRects = Dictionary(newRows.map { ($0.kind, $0.rect) }, uniquingKeysWith: { first, _ in first })
		let removedRows = oldRows.filter { newRects[$0.kind] == nil }
		let insertedRows = newRows.filter { oldRects[$0.kind] == nil }
		guard !removedRows.isEmpty || !insertedRows.isEmpty || transition == .reorder else { return }

		func contiguousRuns(in entries: [RowEntry]) -> [ArraySlice<RowEntry>] {
			var runs: [ArraySlice<RowEntry>] = []
			var start = entries.startIndex
			for i in entries.indices where i + 1 == entries.endIndex || entries[i + 1].row != entries[i].row + 1 {
				runs.append(entries[start...i])
				start = i + 1
			}
			return runs
		}
		func anchorShift(before entry: RowEntry, in rows: [RowEntry], lookup: [SidebarNode.Kind: NSRect], sourceIsOld: Bool) -> CGFloat {
			guard entry.row > 0,
			      let prev = rows.first(where: { $0.row == entry.row - 1 }),
			      let counterpart = lookup[prev.kind] else { return 0 }
			return sourceIsOld ? (prev.rect.minY - counterpart.minY) : (counterpart.minY - prev.rect.minY)
		}

		let visibleRect = outlineView.visibleRect
		let timing = CAMediaTimingFunction(name: .default)
		let (duration, isCollapsing, fadesInPlace): (CFTimeInterval, Bool, Bool) = switch transition {
			case let .pinnedSection(c): (0.125, c, true)
			case let .folder(c): (0.24, c, false)
			case .clearToday: (0.125, true, true)
			case .reorder: (0.125, false, true)
			case .restoreTabs:
				(Self.drawerDuration(forHeight: insertedRows.filter { $0.kind != .divider && $0.rect.intersects(visibleRect) }.reduce(0) { $0 + $1.rect.height }), false, false)
		}
		let width = outlineView.bounds.width
		var animatedLayers: [CALayer] = []
		var collapseOverlays: [NSView] = []
		func rowLayer(at row: Int) -> CALayer? {
			guard let rv = outlineView.rowView(atRow: row, makeIfNecessary: true) else { return nil }
			rv.wantsLayer = true
			return rv.layer
		}

		outlineAnimation.run({
			// 1. Surviving rows glide from old screen position → new screen position.
			for entry in newRows {
				guard let oldRect = oldRects[entry.kind] else { continue }
				let deltaX = transition == .reorder ? (oldRect.minX - entry.rect.minX) : 0
				let deltaY = (oldRect.minY - entry.rect.minY) + scrollDelta
				guard abs(deltaX) > 0.5 || abs(deltaY) > 0.5,
				      entry.rect.intersects(visibleRect) || oldRect.intersects(oldVisibleRect),
				      let layer = rowLayer(at: entry.row) else { continue }
				layer.animateSlide(from: CGPoint(x: deltaX, y: deltaY), duration: duration, timing: timing, key: "outlineSlide")
				animatedLayers.append(layer)
			}

			// 2. Inserted rows: pinned/clear fade in place; folders & restored tabs pull down from top-clipped drawers.
			let visibleInserted = insertedRows.filter { $0.rect.intersects(visibleRect) }
			for run in contiguousRuns(in: visibleInserted) {
				let originY = run[run.startIndex].rect.minY
				let runHeight = run.reduce(CGFloat(0)) { $0 + $1.rect.height }
				let clipShift = fadesInPlace ? 0 : anchorShift(before: run[run.startIndex], in: newRows, lookup: oldRects, sourceIsOld: false)
				for entry in run {
					guard let layer = rowLayer(at: entry.row) else { continue }
					if fadesInPlace {
						layer.animate("opacity", from: Float(0), to: Float(1), duration: duration, timing: timing, key: "outlineFade")
					} else {
						let localY = entry.rect.minY - originY
						layer.animate("transform.translation.y", from: -runHeight + clipShift + scrollDelta, to: CGFloat(0), duration: duration, timing: timing, key: "outlineSlide")
						if transition == .restoreTabs {
							layer.animate("opacity", from: Float(0), to: Float(1), duration: duration, timing: timing, key: "outlineFade")
						}
						let mask = CALayer()
						mask.backgroundColor = NSColor.white.cgColor
						mask.anchorPoint = .zero
						mask.bounds = CGRect(x: 0, y: 0, width: width + 32, height: entry.rect.height + runHeight)
						mask.position = CGPoint(x: -16, y: -localY)
						layer.mask = mask
						mask.animate("position.y", from: runHeight - localY, to: -localY, duration: duration, timing: timing, key: "outlineMask")
					}
					animatedLayers.append(layer)
				}
			}

			// 3. Collapsing rows: titles vanish immediately; each contiguous removed run slides straight upward.
			if isCollapsing {
				for run in contiguousRuns(in: removedRows.filter { oldIcons[$0.kind] != nil }) {
					let originY = run[run.startIndex].rect.minY
					let clipH = run[run.endIndex - 1].rect.maxY - originY
					guard clipH > 0.5 else { continue }
					let shift = anchorShift(before: run[run.startIndex], in: oldRows, lookup: newRects, sourceIsOld: true)
					let clipView = FlippedView(frame: CGRect(x: 0, y: originY - shift, width: width, height: clipH))
					clipView.wantsLayer = true
					clipView.layer?.masksToBounds = true
					clipView.layer?.zPosition = -1

					let drawer = FlippedView(frame: CGRect(x: 0, y: -clipH, width: width, height: clipH))
					drawer.wantsLayer = true
					for entry in run {
						guard let (src, frame) = oldIcons[entry.kind] else { continue }
						let copy = NSImageView(frame: frame.offsetBy(dx: 0, dy: -originY))
						copy.wantsLayer = true
						copy.image = src.image
						copy.symbolConfiguration = src.symbolConfiguration
						copy.contentTintColor = src.contentTintColor
						copy.imageAlignment = src.imageAlignment
						copy.imageScaling = src.imageScaling
						if let r = src.layer?.cornerRadius, r > 0 {
							copy.styleRounded(radius: r, clips: src.layer?.masksToBounds ?? true)
						}
						drawer.addSubview(copy)
					}
					clipView.addSubview(drawer)
					outlineView.addSubview(clipView)
					collapseOverlays.append(clipView)

					if abs(shift + scrollDelta) > 0.5 {
						clipView.layer?.animate("transform.translation.y", from: shift + scrollDelta, to: CGFloat(0), duration: duration, timing: timing, key: "drawerAnchor")
					}
					let contentDuration = transition == .clearToday ? Self.drawerDuration(forHeight: clipH, base: duration) : duration
					drawer.layer?.animate("transform.translation.y", from: clipH, to: CGFloat(0), duration: contentDuration, timing: timing, key: "drawerSlide")
					if fadesInPlace {
						drawer.alphaValue = 0
						drawer.layer?.animate("opacity", from: Float(1), to: Float(0), duration: contentDuration, timing: timing, key: "drawerFade")
					}
				}
			}
		}) {
			CATransaction.withoutAnimation {
				for layer in animatedLayers {
					layer.removeAnimation(forKey: "outlineSlide")
					layer.removeAnimation(forKey: "outlineFade")
					layer.mask?.removeAllAnimations()
					layer.mask = nil
				}
				collapseOverlays.forEach { $0.removeFromSuperview() }
			}
		}
	}

	private func configureCell(_ cell: NSView, for kind: SidebarNode.Kind, activeID: UUID?, peeks: [UUID: ActivePeekIndicator]) {
		switch kind {
			case let .tab(tabID):
				guard let tab = store.tabs[id: tabID], let cell = cell as? SidebarTabCellView else { return }
				cell.configure(tab: tab, runtime: store.runtimeState(for: tabID), isSelected: tabID == activeID, palette: palette, isPrivate: store.isPrivate, peekIndicator: peeks[tabID])
			case let .folder(folderID):
				guard let folder = store.folders[id: folderID], let cell = cell as? SidebarFolderCellView else { return }
				cell.configure(symbol: folder.isExpanded ? "folder.fill" : "folder", title: folder.name, palette: palette, prominent: true)
			case .divider:
				(cell as? SidebarDividerCellView)?.configure(
					palette: palette,
					hasPinnedAbove: hasPinnedAbove,
					isSidebarHovered: !isTransitioning && (sidebar?.isSidebarHovered ?? false)
				)
			case .newTabButton:
				(cell as? SidebarFolderCellView)?.configure(symbol: "plus", title: "New tab", palette: palette, prominent: false)
		}
	}

	private func refreshVisibleCells(where predicate: (SidebarNode.Kind) -> Bool = { _ in true }) {
		let (peeks, activeID) = (peekIndicators, effectiveActiveTabID)
		outlineView.enumerateAvailableRowViews { rowView, row in
			guard let node = outlineView.item(atRow: row) as? SidebarNode,
			      predicate(node.kind),
			      let cell = rowView.view(atColumn: 0) as? NSView else { return }
			configureCell(cell, for: node.kind, activeID: activeID, peeks: peeks)
		}
	}

	func refreshVisibleTabCells(matching tabIDs: Set<UUID>? = nil) {
		refreshVisibleCells { kind in
			guard case let .tab(tabID) = kind else { return false }
			return tabIDs?.contains(tabID) ?? true
		}
		if tabIDs == nil || tabIDs!.contains(where: { store.tabs[id: $0]?.kind == .favorite }) {
			reloadFavorites()
		}
	}

	func scrollToTop() {
		scrollView.contentView.scroll(to: .zero)
		scrollView.reflectScrolledClipView(scrollView.contentView)
	}

	private func outlineRow(forTabID tabID: UUID) -> Int? {
		guard let node = nodeCache[.tab(tabID)] else { return nil }
		let row = outlineView.row(forItem: node)
		return row >= 0 ? row : nil
	}

	func scrollTabIntoView(_ tabID: UUID) {
		if let row = outlineRow(forTabID: tabID) {
			outlineView.scrollRowToVisible(row)
		}
	}

	func setBottomScrollInset(_ inset: CGFloat) {
		let target = max(0, inset)
		guard abs(scrollView.contentInsets.bottom - target) > 0.5 else { return }
		scrollView.automaticallyAdjustsContentInsets = false
		scrollView.contentInsets.bottom = target
		scrollView.scrollerInsets.bottom = target
		syncBottomOverflow()
	}

	private func buildOutlineNodes(for spaceID: UUID, activeAncestors: Set<UUID>) -> OutlineStructure {
		var roots: [SidebarNode] = [], children: [UUID: [SidebarNode]] = [:], activeKinds: Set<SidebarNode.Kind> = []
		var childKinds: [UUID: [SidebarNode.Kind]] = [:], folderStates: [UUID: Bool] = [:]
		func node(_ kind: SidebarNode.Kind) -> SidebarNode {
			activeKinds.insert(kind)
			return nodeCache[kind] ?? { let n = SidebarNode(kind); nodeCache[kind] = n; return n }()
		}
		func populatePinned(in folderID: UUID?) -> [SidebarNode] {
			store.pinnedItems(in: spaceID, folderID: folderID).map { item in
				switch item {
					case let .folder(folder):
						populateFolder(folder)
						return node(.folder(folder.id))
					case let .tab(tab):
						return node(.tab(tab.id))
				}
			}
		}
		func populateFolder(_ folder: Folder) {
			folderStates[folder.id] = folder.isExpanded
			guard folder.isExpanded else {
				let list = (activeAncestors.contains(folder.id) ? effectiveActiveTabID : nil).map { [node(.tab($0))] } ?? []
				children[folder.id] = list
				childKinds[folder.id] = list.map(\.kind)
				return
			}
			let list = populatePinned(in: folder.id)
			children[folder.id] = list
			childKinds[folder.id] = list.map(\.kind)
		}
		let isPinnedExpanded = store.spaces[id: spaceID]?.isPinnedExpanded != false
		if !isPinnedExpanded {
			if let id = effectiveActiveTabID, let tab = store.tabs[id: id], tab.spaceID == spaceID, tab.kind == .pinned {
				roots.append(node(.tab(id)))
			}
		} else {
			roots = populatePinned(in: nil)
		}
		let today = store.todayTabs(in: spaceID)
		hasPinnedAbove = !roots.isEmpty
		hasTodayTabs = !today.isEmpty
		if hasTodayTabs {
			roots.append(node(.divider))
		}
		roots.append(node(.newTabButton))
		roots += today.map { node(.tab($0.id)) }
		nodeCache = nodeCache.filter { activeKinds.contains($0.key) }
		rootNodes = roots
		folderChildNodes = children
		return OutlineStructure(spaceID: spaceID, isPinnedExpanded: isPinnedExpanded, rootKinds: roots.map(\.kind), childKinds: childKinds, folderStates: folderStates)
	}

	// MARK: - View Setup

	private func buildViews() {
		spaceHeaderRow.styleRounded(radius: 9)
		spaceHeaderBadge.wantsLayer = true
		spaceHeaderEmoji.font = .systemFont(ofSize: 13.5)
		spaceHeaderEmoji.alignment = .center
		spaceHeaderLabel.configureLabel(size: 13, weight: .semibold, lineBreak: .byTruncatingTail, compressible: true)
		spaceHeaderLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
		spaceHeaderLabel.usesSingleLineMode = true
		spaceHeaderLabel.focusRingType = .none
		spaceHeaderLabel.delegate = self
		spaceMenuButton.configureIcon(symbol: "ellipsis", pointSize: 13, weight: .semibold, tooltip: "Space Options", size: 24) { [weak self] in
			guard let self else { return }
			self.sidebar?.showSpaceMenu(relativeTo: self.spaceMenuButton, headerRow: self.spaceHeaderRow)
		}
		spaceMenuButton.isHidden = true
		spaceDoneLabel.configureLabel(size: 12, weight: .semibold)
		spaceDoneLabel.requireHorizontalSize()
		spaceDoneButton.requireHorizontalSize()
		spaceDoneButton.configureAsAccessibleButton(label: "Done")
		spaceDoneButton.isHidden = true
		spaceDoneButton.onClick = { [weak self] in self?.endSpaceRename(commit: true) }
		spaceDoneButton.onHoverChanged = { [weak self] _ in self?.updateSpaceDoneButtonColor() }
		spaceDoneButton.onPressChanged = { [weak self] _ in self?.updateSpaceDoneButtonColor() }
		spaceDoneButton.addSubview(spaceDoneLabel)
		spaceDoneLabel.snp.makeConstraints { $0.leading.trailing.equalToSuperview().inset(4); $0.centerY.equalToSuperview() }
		if store.isPrivate {
			spaceHeaderEmoji.isHidden = true
			spaceHeaderPrivateIcon.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
			spaceHeaderPrivateIcon.imageScaling = .scaleProportionallyDown
			spaceHeaderPrivateIcon.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: "Incognito Window")
			spaceHeaderBadge.addSubview(spaceHeaderPrivateIcon)
			spaceHeaderPrivateIcon.pinEdges(to: spaceHeaderBadge)
		} else {
			spaceHeaderRow.onHoverChanged = { [weak self] _ in self?.updateSpaceHeaderAppearance() }
			spaceHeaderRow.onClick = { [weak self] in
				guard let self, !self.isRenamingSpace else { return }
				self.sidebar?.endPickingSpaceIcon()
				self.sidebar?.togglePinnedTabsCollapsed()
			}
			let makeContextMenu: () -> NSMenu? = { [weak self] in
				guard let self, !self.isRenamingSpace, let space = self.store.spaces[id: self.spaceID] else { return nil }
				return self.sidebar?.makeSpaceMenu(for: space)
			}
			spaceHeaderRow.contextMenuProvider = makeContextMenu
			spaceMenuButton.contextMenuProvider = makeContextMenu
			spaceHeaderChevronLayer.bounds = CGRect(x: 0, y: 0, width: 16, height: 16)
			spaceHeaderChevronLayer.position = CGPoint(x: 8, y: 8)
			spaceHeaderChevronLayer.contentsGravity = .center
			spaceHeaderChevronLayer.isHidden = true
			spaceHeaderBadge.layer?.addSublayer(spaceHeaderChevronLayer)
		}
		spaceHeaderTrailingStack.requireHorizontalSize()
		for v: NSView in [spaceMenuButton, spaceDoneButton] {
			spaceHeaderTrailingStack.addArrangedSubview(v)
		}
		spaceHeaderRow.addSubviews(spaceHeaderEmoji, spaceHeaderBadge, spaceHeaderLabel, spaceHeaderTrailingStack)
		spaceHeaderRow.snp.makeConstraints { $0.height.equalTo(36) }
		spaceHeaderBadge.snp.makeConstraints { $0.leading.equalToSuperview().offset(10); $0.centerY.equalToSuperview(); $0.size.equalTo(16) }
		spaceHeaderEmoji.snp.makeConstraints { $0.center.equalTo(spaceHeaderBadge) }
		spaceHeaderLabel.snp.makeConstraints {
			$0.leading.equalTo(spaceHeaderBadge.snp.trailing).offset(11)
			$0.centerY.equalToSuperview()
			$0.trailing.equalTo(spaceHeaderTrailingStack.snp.leading).offset(-6)
		}
		spaceHeaderTrailingStack.snp.makeConstraints { $0.trailing.equalToSuperview().inset(5); $0.centerY.equalToSuperview() }
		spaceDoneButton.snp.makeConstraints { $0.height.equalTo(24) }

		favoritesGrid.allowsDragging = !store.isPrivate
		favoritesGrid.onSelect = { [weak self] in self?.store.selectTab($0) }
		favoritesGrid.onDropTab = { [weak self] tabID, idx in
			if let self {
				self.store.moveTab(tabID, toKind: .favorite, spaceID: self.spaceID, folderID: nil, at: idx)
			}
		}
		favoritesGrid.makeContextMenu = { [weak self] in self?.sidebar?.makeTabContextMenu(for: $0) ?? NSMenu() }

		let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Sidebar"))
		column.minWidth = 0; column.resizingMask = .autoresizingMask
		outlineView.addTableColumn(column); outlineView.outlineTableColumn = column
		outlineView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
		outlineView.style = .plain; outlineView.headerView = nil; outlineView.backgroundColor = .clear
		outlineView.selectionHighlightStyle = .none; outlineView.focusRingType = .none; outlineView.refusesFirstResponder = true
		outlineView.indentationPerLevel = 15; outlineView.rowHeight = 37; outlineView.intercellSpacing = NSSize(width: 0, height: 4)
		outlineView.dataSource = self; outlineView.delegate = self
		outlineView.target = self; outlineView.action = #selector(outlineClicked(_:))
		outlineView.contextMenuProvider = { [weak self] in self?.makeOutlineContextMenu(forRow: $0) }
		outlineView.registerForDraggedTypes([mosaicTabDragPasteboardType, mosaicFolderDragPasteboardType])
		outlineView.setDraggingSourceOperationMask(.move, forLocal: true)

		scrollView.drawsBackground = false; scrollView.hasVerticalScroller = true; scrollView.hasHorizontalScroller = false
		scrollView.horizontalScrollElasticity = .none; scrollView.autohidesScrollers = true; scrollView.borderType = .noBorder
		scrollView.onScrollWheel = { [weak self] in self?.sidebar?.handleSidebarScrollWheel($0) ?? false }
		scrollView.onScrollChanged = { [weak self] in self?.syncBottomOverflow() }
		scrollView.documentView = outlineView

		contentContainer.addSubviews(spaceHeaderRow, scrollView)
		addSubviews(favoritesGrid, contentContainer)

		favoritesGrid.snp.makeConstraints {
			$0.leading.equalToSuperview().inset(8); $0.trailing.equalToSuperview().inset(8).priority(999); $0.top.equalToSuperview().offset(4)
		}
		contentContainer.snp.makeConstraints {
			$0.leading.trailing.bottom.equalToSuperview()
			contentTopConstraint = $0.top.equalTo(favoritesGrid.snp.bottom).offset(contentTopOffset).constraint
		}
		spaceHeaderRow.snp.makeConstraints {
			$0.leading.equalToSuperview().inset(8); $0.trailing.equalToSuperview().inset(8).priority(999); $0.top.equalToSuperview()
		}
		scrollView.snp.makeConstraints {
			$0.leading.equalToSuperview().inset(8); $0.trailing.equalToSuperview().inset(8).priority(999)
			$0.top.equalTo(spaceHeaderRow.snp.bottom).offset(4); $0.bottom.equalToSuperview()
		}
	}

	// MARK: - NSOutlineViewDataSource & Delegate

	func outlineView(_: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
		guard let node = item as? SidebarNode else { return rootNodes.count }
		if case let .folder(id) = node.kind {
			return folderChildNodes[id]?.count ?? 0
		}
		return 0
	}

	func outlineView(_: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
		guard let node = item as? SidebarNode else { return rootNodes[index] }
		if case let .folder(id) = node.kind, let list = folderChildNodes[id] {
			return list[index]
		}
		return SidebarNode(.divider)
	}

	func outlineView(_: NSOutlineView, isItemExpandable item: Any) -> Bool {
		if let node = item as? SidebarNode, case .folder = node.kind {
			return true
		}
		return false
	}

	func outlineView(_: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
		(item as? SidebarNode)?.kind == .divider ? 20 : 37
	}

	func outlineView(_: NSOutlineView, shouldSelectItem item: Any) -> Bool {
		guard let node = item as? SidebarNode, case .tab = node.kind else { return false }
		return true
	}

	@objc private func outlineClicked(_ sender: NSOutlineView) {
		endSpaceRename(commit: true)
		sidebar?.endPickingSpaceIcon()
		let row = sender.clickedRow
		guard row >= 0, let node = sender.item(atRow: row) as? SidebarNode else { return }
		switch node.kind {
			case let .folder(id):
				guard let folder = store.folders[id: id] else { return }
				store.setFolderExpanded(id, isExpanded: !folder.isExpanded)
				reloadOutline()
			case .newTabButton:
				sidebar?.host?.presentCommandPalette(mode: .newTab)
			case .divider, .tab:
				break
		}
	}

	func outlineViewSelectionDidChange(_: Notification) {
		guard !isReloadingOutline, outlineView.selectedRow >= 0,
		      let node = outlineView.item(atRow: outlineView.selectedRow) as? SidebarNode,
		      case let .tab(tabID) = node.kind else { return }
		store.selectTab(tabID)
	}

	func outlineView(_: NSOutlineView, viewFor _: NSTableColumn?, item: Any) -> NSView? {
		guard let node = item as? SidebarNode else { return nil }
		let cell: NSView
		switch node.kind {
			case let .tab(tabID):
				guard store.tabs[id: tabID] != nil else { return nil }
				let tabCell = outlineView.dequeueCell(SidebarTabCellView.identifier) { SidebarTabCellView() }
				tabCell.onClose = { [weak self] forceDelete in self?.sidebar?.host?.closeTab(tabID, forceDelete: forceDelete) }
				tabCell.onResetPinned = { [weak self] in self?.sidebar?.host?.resetPinnedURL(tabID, activate: true) }
				tabCell.onToggleMute = { [weak self] in self?.sidebar?.host?.toggleMute(tabID) }
				cell = tabCell
			case let .folder(folderID):
				guard store.folders[id: folderID] != nil else { return nil }
				cell = outlineView.dequeueCell(SidebarFolderCellView.identifier) { SidebarFolderCellView() }
			case .divider:
				let dividerCell = outlineView.dequeueCell(SidebarDividerCellView.identifier) { SidebarDividerCellView() }
				dividerCell.onClear = { [weak self] in
					self?.sidebar?.clearTodayTabs(in: self?.spaceID)
				}
				cell = dividerCell
			case .newTabButton:
				cell = outlineView.dequeueCell(SidebarFolderCellView.identifier) { SidebarFolderCellView() }
		}
		configureCell(cell, for: node.kind, activeID: effectiveActiveTabID, peeks: peekIndicators)
		return cell
	}

	func outlineView(_: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
		guard let kind = (item as? SidebarNode)?.kind else { return nil }
		let payload: (UUID, NSPasteboard.PasteboardType)? = switch kind {
			case let .tab(id): (id, mosaicTabDragPasteboardType)
			case let .folder(id) where !store.isPrivate: (id, mosaicFolderDragPasteboardType)
			default: nil
		}
		guard let (id, type) = payload else { return nil }
		let pb = NSPasteboardItem()
		pb.setString(id.uuidString, forType: type)
		return pb
	}

	func outlineView(_: NSOutlineView, draggingSession _: NSDraggingSession, willBeginAt _: NSPoint, forItems items: [Any]) {
		beginOutlineDrag(forItems: items)
	}

	func outlineView(_: NSOutlineView, draggingSession _: NSDraggingSession, endedAt _: NSPoint, operation _: NSDragOperation) {
		endOutlineDrag()
	}

	func beginOutlineDrag(forItems items: [Any]) {
		isDraggingOutlineItem = true
		let isTab = items.contains { if case .tab = ($0 as? SidebarNode)?.kind { true } else { false } }
		if isTab, !store.isPrivate {
			favoritesGrid.setDragActive(true, palette: palette)
			contentTopConstraint?.update(offset: contentTopOffset)
		}
	}

	func endOutlineDrag() {
		isDraggingOutlineItem = false
		if !store.isPrivate {
			favoritesGrid.setDragActive(false, palette: palette)
			contentTopConstraint?.update(offset: contentTopOffset)
		}
		sidebar?.host?.transientSidebarUIDidDismiss()
	}

	private func resolveDrop(
		_ info: any NSDraggingInfo,
		item: Any?,
		childIndex index: Int,
		retarget outlineView: NSOutlineView? = nil
	) -> DropTarget? {
		guard let dragged = DragItem(pasteboard: info.draggingPasteboard) else { return nil }
		switch dragged {
			case let .tab(id): guard store.tabs[id: id] != nil else { return nil }
			case let .folder(id): guard store.canMoveFolder(id, toParent: nil, in: spaceID) else { return nil }
		}

		if let node = item as? SidebarNode {
			guard !store.isPrivate,
			      case let .folder(folderID) = node.kind,
			      let folder = store.folders[id: folderID],
			      folder.spaceID == spaceID else { return nil }
			if case let .folder(draggedID) = dragged, !store.canMoveFolder(draggedID, toParent: folderID, in: spaceID) {
				return nil
			}
			let isDropOn = index == NSOutlineViewDropOnItemIndex || !folder.isExpanded
			if !folder.isExpanded, index != NSOutlineViewDropOnItemIndex {
				outlineView?.setDropItem(node, dropChildIndex: NSOutlineViewDropOnItemIndex)
			}
			return .pinned(dragged, folderID: folderID, gapIndex: isDropOn ? nil : index)
		}

		guard index != NSOutlineViewDropOnItemIndex else { return nil }
		let newTabIdx = rootNodes.firstIndex { $0.kind == .newTabButton } ?? rootNodes.count
		let pinnedBoundary = hasTodayTabs ? newTabIdx - 1 : newTabIdx
		if !store.isPrivate, index <= pinnedBoundary {
			return .pinned(dragged, folderID: nil, gapIndex: index)
		}
		guard case let .tab(tabID) = dragged else { return nil }
		if (store.isPrivate && index <= newTabIdx) || (hasTodayTabs && index == newTabIdx) {
			outlineView?.setDropItem(nil, dropChildIndex: newTabIdx + 1)
		}
		return .today(tabID: tabID, gapIndex: max(0, index - (newTabIdx + 1)))
	}

	func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
		resolveDrop(info, item: item, childIndex: index, retarget: outlineView) != nil ? .move : []
	}

	func outlineView(_: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
		guard let target = resolveDrop(info, item: item, childIndex: index) else { return false }
		func destIndex(for id: UUID, gap: Int, in ids: [UUID]) -> Int {
			let clamped = max(0, min(gap, ids.count))
			return ids.firstIndex(of: id).map { $0 < clamped ? clamped - 1 : clamped } ?? clamped
		}
		switch target {
			case let .pinned(dragged, folderID, gapIndex):
				let wasCollapsedRoot = folderID == nil && store.spaces[id: spaceID]?.isPinnedExpanded == false
				if wasCollapsedRoot {
					store.setPinnedExpanded(true, for: spaceID)
					updateSpaceHeaderAppearance()
				}
				let siblingIDs = store.pinnedItems(in: spaceID, folderID: folderID).map(\.id)
				let dest = gapIndex.map { wasCollapsedRoot ? ($0 == 0 ? 0 : siblingIDs.count) : destIndex(for: dragged.id, gap: $0, in: siblingIDs) } ?? 0
				switch dragged {
					case let .tab(id): store.moveTab(id, toKind: .pinned, spaceID: spaceID, folderID: folderID, at: dest)
					case let .folder(id): _ = store.moveFolder(id, parentFolderID: folderID, at: dest)
				}
			case let .today(tabID, gapIndex):
				let dest = destIndex(for: tabID, gap: gapIndex, in: store.todayTabs(in: spaceID).map(\.id))
				store.moveTab(tabID, toKind: .today, spaceID: spaceID, folderID: nil, at: dest)
		}
		reloadOutline(animated: false)
		return true
	}

	private func makeOutlineContextMenu(forRow row: Int) -> NSMenu? {
		guard let sidebar else { return nil }
		guard row >= 0, let node = outlineView.item(atRow: row) as? SidebarNode else {
			guard !store.isPrivate else { return nil }
			let menu = NSMenu()
			menu.addAction("New Folder…") { [weak sidebar] in sidebar?.promptNewFolder() }
			menu.addAction("New Space…") { [weak sidebar] in sidebar?.presentNewSpace() }
			return menu
		}
		switch node.kind {
			case let .tab(id): return store.tabs[id: id].map(sidebar.makeTabContextMenu(for:))
			case let .folder(id):
				guard let folder = store.folders[id: id] else { return nil }
				let menu = NSMenu()
				menu.addAction("Rename Folder…") { [weak self] in
					NSAlert.promptText(title: "Rename Folder", initial: folder.name, confirmTitle: "Save", in: self?.window, allowModalFallback: false) {
						self?.store.renameFolder(id, name: $0)
					}
				}
				menu.addAction("New Subfolder…") { [weak sidebar] in sidebar?.promptNewFolder(parentFolderID: id) }
				menu.addItem(.separator())
				menu.addAction("Delete Folder") { [weak self] in self?.store.deleteFolder(id) }
				return menu
			case .divider, .newTabButton:
				guard !store.isPrivate else { return nil }
				let menu = NSMenu()
				menu.addAction("New Folder…") { [weak sidebar] in sidebar?.promptNewFolder() }
				return menu
		}
	}
}
