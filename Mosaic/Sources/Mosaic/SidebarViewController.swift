import AppKit
import SnapKit
import SwiftUI
import Observation
import SwiftNavigation

enum SidebarSwipeAction: Equatable, Sendable { case passThrough, beginFluidSwipe, switchSpace(delta: Int) }

struct SidebarSpaceSwipeTracker: Sendable {
	private enum AxisLock: Sendable { case undecided, horizontal, vertical }
	private var axisLock: AxisLock = .undecided
	private var accumulatedX: CGFloat = 0
	private var accumulatedY: CGFloat = 0
	private var lastDiscreteTriggerTime: TimeInterval = -.greatestFiniteMagnitude

	mutating func process(deltaX: CGFloat, deltaY: CGFloat, phase: NSEvent.Phase, momentumPhase: NSEvent.Phase, timestamp: TimeInterval) -> SidebarSwipeAction {
		if phase.isEmpty, momentumPhase.isEmpty {
			guard abs(deltaX) > abs(deltaY) * 1.4, abs(deltaX) >= 1, timestamp - lastDiscreteTriggerTime > 0.35 else { return .passThrough }
			lastDiscreteTriggerTime = timestamp
			return .switchSpace(delta: deltaX > 0 ? -1 : 1)
		}
		guard momentumPhase.isEmpty else { return .passThrough }
		if phase.contains(.began) || phase.contains(.mayBegin) {
			reset()
		}
		if phase.contains(.cancelled) {
			reset(); return .passThrough
		}
		accumulatedX += deltaX
		accumulatedY += deltaY
		if axisLock == .undecided, abs(accumulatedX) + abs(accumulatedY) >= 6 {
			if abs(accumulatedX) > abs(accumulatedY) * 1.35 {
				axisLock = .horizontal
			} else if abs(accumulatedY) > abs(accumulatedX) * 1.15 {
				axisLock = .vertical
			}
		}
		let lockedHorizontal = axisLock == .horizontal
		if phase.contains(.ended) || lockedHorizontal {
			reset()
		}
		return lockedHorizontal ? .beginFluidSwipe : .passThrough
	}

	mutating func reset() {
		axisLock = .undecided; accumulatedX = 0; accumulatedY = 0
	}
}

@MainActor
@Observable
private final class SidebarDraftState {
	var draft: NewSpaceDraft?
}

@MainActor
final class SidebarViewController: NSViewController {
	private static let spacePageGap: CGFloat = 4
	private static let clearTodayToastSegments: [ToastSegment] = [.text("Cleared Tabs! Use"), .key("⌘Z"), .text("to undo.")]

	enum TransientMode: Equatable {
		case newSpace, spaceTransition
	}

	private struct SpaceChromeKey: Equatable {
		let id: UUID
		let profileID: UUID
		let name: String
		let iconName: String
		let theme: SpaceTheme

		init(space: Space) {
			id = space.id
			profileID = space.profileID
			name = space.name
			iconName = space.iconName
			theme = space.theme
		}
	}

	@MainActor
	private final class SpaceTransition {
		let outgoing: SpacePageView
		let currentSpace: Space
		var neighbors: [(space: Space, page: SpacePageView, slot: CGFloat)] = []
		let splitFavorites: Bool
		let stride: CGFloat
		var isDragging = false
		var lastSample: (amount: CGFloat, time: CFTimeInterval, velocity: CGFloat)?

		init(outgoing: SpacePageView, currentSpace: Space, splitFavorites: Bool, stride: CGFloat) {
			self.outgoing = outgoing; self.currentSpace = currentSpace
			self.splitFavorites = splitFavorites; self.stride = stride
		}

		func applyOffset(_ offsetX: CGFloat, slideFavorites: Bool) {
			outgoing.setSlideOffset(offsetX, splitFavoritesOffset: splitFavorites ? (slideFavorites ? offsetX : 0) : nil)
			for item in neighbors {
				item.page.setSlideOffset(item.slot * stride + offsetX)
			}
		}

		func animateSettle(stripFrom: CGFloat, stripTo: CGFloat, favFrom: CGFloat, favTo: CGFloat, initialVelocity: CGFloat) {
			outgoing.animateSlide(
				from: stripFrom, to: stripTo,
				splitFavorites: splitFavorites ? (favFrom, favTo) : nil,
				initialVelocity: initialVelocity
			)
			for item in neighbors {
				let base = item.slot * stride
				item.page.animateSlide(from: base + stripFrom, to: base + stripTo, initialVelocity: initialVelocity)
			}
		}
	}

	let store: BrowserStore
	weak var host: MainWindowController?
	private let adblockManager: AdblockManager
	private let updater: AppUpdater?
	private let downloadManager: DownloadManager
	private var extensionManager: ExtensionManager? {
		host?.extensionManager
	}

	private var toolbarAligner = TrafficLightBarAligner(initialTop: 7, initialLeading: 82)
	private let sidebarToggleButton = HoverIconButton(cornerRadius: 8)
	private let navStack = NSStackView.make(.horizontal, spacing: 2)
	private let backButton = HoverIconButton(cornerRadius: 8)
	private let forwardButton = HoverIconButton(cornerRadius: 8)
	private let reloadButton = HoverIconButton(cornerRadius: 8)
	private let moreButton = HoverIconButton(cornerRadius: 7)
	private(set) var isCompactToolbar = false
	private var isMenuOpen = false

	private enum ActivePopoverKind { case siteControls, translation, other }

	private let addressContainer = ClickableView()
	private let addressBarLabel = AddressBarLabelView(style: .sidebar)
	private let addressOverlayStack = NSStackView.make(.horizontal, spacing: 2)
	private let pinnedExtensionsBar = PinnedExtensionsBarView()
	private let copyURLButton = HoverIconButton(cornerRadius: 6)
	private let siteControlsButton = HoverIconButton(cornerRadius: 6)

	private let spaceCarouselClipView = NSView()
	private let newSpaceClipView = NSView()
	private var newSpaceHost: NSHostingView<NewSpacePageView>?
	private let bottomBarDivider = NSView()
	private var isBottomBarDividerShown = false
	private var cachedPages: [UUID: SpacePageView] = [:]
	private var activePage: SpacePageView?
	let spaceBar = SpaceBarView()
	let spaceIconPicker = EmojiPickerAnchorView()
	private let addSpaceButton = HoverIconButton(cornerRadius: 8)
	private(set) lazy var downloadsTray = SidebarDownloadsTrayView(downloadManager: downloadManager, includePrivate: store.isPrivate)
	private let footerBackdrop = SidebarFadeScrimView(fadeHeight: 26, initiallyHidden: true)
	private let agentPopover = SidebarAgentPopoverOverlay()
	private var isUpdateHintInteracting = false
	private var footerRestingHeight: CGFloat = 0
	private lazy var footerHost: NSHostingView<SidebarFooterView> = {
		let hosting = NSHostingView(rootView: makeFooterView())
		hosting.sizingOptions = .intrinsicContentSize
		hosting.setContentHuggingPriority(.required, for: .vertical)
		return hosting
	}()

	private var activePopover: (popover: NSPopover, kind: ActivePopoverKind)?
	private var lastSpaceChrome: SpaceChromeKey?
	private var lastPinnedExtensions: (Profile.ID, Bool, Int?, SpaceTheme)?
	private var currentPalette: SpacePalette?
	private var cachedEffectivePalette: (theme: SpaceTheme, palette: SpacePalette)?
	private var lastAddressURL: String?
	private var lastRowIndicators: [UUID: TabRowIndicator] = [:]
	private var lastFaviconRevision = FaviconCache.shared.revision
	private weak var toolbarWebView: MosaicWebView?
	private var toolbarObservations: [NSKeyValueObservation] = []
	private let draftState = SidebarDraftState()
	private var activeTransition: SpaceTransition?
	private let newSpaceAnimation = LayerAnimationSession()
	private var clearTodayToastToken: UUID?
	private var swipeTracker = SidebarSpaceSwipeTracker()
	private let rootHoverView = HoverTrackView()
	private(set) var isSidebarHovered = false

	var activeNewSpaceDraft: NewSpaceDraft? {
		draftState.draft
	}

	var isCreatingSpace: Bool {
		draftState.draft != nil
	}

	var isRenamingSpace: Bool {
		activePage?.isRenamingSpace == true
	}

	var isPickingSpaceIcon: Bool {
		spaceIconPicker.isActive
	}

	var presentedPopover: NSPopover? {
		activePopover?.popover
	}

	func cancelRenamingSpace() {
		activePage?.endSpaceRename(commit: false)
	}

	func endPickingSpaceIcon() {
		spaceIconPicker.dismiss()
	}

	func handleEscape() -> Bool {
		if isCreatingSpace {
			cancelNewSpace(); return true
		}
		if isRenamingSpace {
			cancelRenamingSpace(); return true
		}
		if isPickingSpaceIcon {
			endPickingSpaceIcon(); return true
		}
		if downloadsTray.isVisible {
			downloadsTray.dismiss(); return true
		}
		return false
	}

	private var canAnimateTransitions: Bool {
		view.canAnimateMotion
	}

	var effectiveTheme: SpaceTheme {
		draftState.draft?.theme ?? store.activeSpace?.theme ?? .default
	}

	var effectivePalette: SpacePalette {
		let theme = effectiveTheme
		if let cached = cachedEffectivePalette, cached.theme == theme {
			return cached.palette
		}
		let palette = SpacePalette(theme: theme)
		cachedEffectivePalette = (theme, palette)
		return palette
	}

	func canStepFromNewSpace(delta: Int) -> Bool {
		draftState.draft?.canStep(delta: delta, in: store.spaces) ?? false
	}

	var extensionAnchorView: NSView {
		addressContainer
	}

	var isDraggingSpaceBar: Bool {
		spaceBar.isDragging
	}

	var preventsHoverSidebarCollapse: Bool {
		isCreatingSpace || isRenamingSpace || isPickingSpaceIcon || isMenuOpen || activePopover?.popover.isShown == true || agentPopover.isVisible
			|| downloadsTray.isInteracting || isUpdateHintInteracting || activeTransition?.isDragging == true || activePage?.isDraggingOutlineItem == true || spaceBar.isDragging
	}

	var peekIndicators: [UUID: ActivePeekIndicator] = [:] {
		didSet {
			guard peekIndicators != oldValue else { return }
			let changed = Set(peekIndicators.keys).union(oldValue.keys).filter { peekIndicators[$0] != oldValue[$0] }
			markInactivePagesDirty()
			activePage?.refreshVisibleTabCells(matching: changed)
		}
	}

	init(store: BrowserStore, adblockManager: AdblockManager, updater: AppUpdater? = nil, downloadManager: DownloadManager = .shared) {
		self.store = store
		self.adblockManager = adblockManager
		self.updater = updater
		self.downloadManager = downloadManager
		super.init(nibName: nil, bundle: nil)
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func loadView() {
		rootHoverView.wantsLayer = true
		rootHoverView.onHoverChanged = { [weak self] inside in
			self?.setSidebarHovered(inside, animated: true)
		}
		view = rootHoverView
	}

	override func viewDidLoad() {
		super.viewDidLoad()
		setupChromeAndLayout()
		startObserving()
	}

	override func viewWillLayout() {
		super.viewWillLayout()
		updateToolbarLayout()
	}

	override func viewDidLayout() {
		super.viewDidLayout()
		updateAddressFadeMask()
	}

	private func updateToolbarLayout() {
		toolbarAligner.align(in: view, barHeight: 32, minTop: 5, leadingGap: 10, fullScreenLeading: 6)
		guard view.bounds.width > 0 else { return }
		// Collapse sidebarToggle + reload into the overflow menu once the 32pt nav group (3×32 + 2×2 + 6 inset) would touch sidebarToggleButton (32 + 2 gap).
		let compact = view.bounds.width < toolbarAligner.lastLeading + 140
		guard compact != isCompactToolbar else { return }
		isCompactToolbar = compact
		sidebarToggleButton.isHidden = compact
		reloadButton.isHidden = compact
		moreButton.isHidden = !compact
		let buttonSize: CGFloat = compact ? 26 : 32
		let arrowConfig = NSImage.SymbolConfiguration(pointSize: compact ? 14 : 16, weight: .medium)
		for button in [backButton, forwardButton] {
			button.snp.updateConstraints { $0.size.equalTo(buttonSize) }
			button.symbolConfiguration = arrowConfig
			button.layer?.cornerRadius = compact ? 7 : 8
		}
	}

	override func viewWillDisappear() {
		super.viewWillDisappear()
		setSidebarHovered(false, animated: false)
		dismissTransientUI()
	}

	func setSidebarHovered(_ hovered: Bool, animated: Bool) {
		guard isSidebarHovered != hovered else { return }
		isSidebarHovered = hovered
		activePage?.setSidebarHovered(hovered, animated: animated)
	}

	// MARK: - Public Controls & Popovers

	private func closeActivePopover() {
		guard let current = activePopover else { return }
		activePopover = nil
		current.popover.close()
	}

	func dismissTransientUI(keeping kept: TransientMode? = nil) {
		activePage?.endSpaceRename(commit: true)
		endPickingSpaceIcon()
		spaceBar.finishDrag(commit: false)
		if kept != .spaceTransition {
			cancelSpaceTransition()
		}
		if kept != .newSpace {
			newSpaceAnimation.finishPending()
			cancelNewSpace(animated: false)
		}
		downloadsTray.dismiss(animated: false)
		agentPopover.dismiss(animated: false)
		closeActivePopover()
	}

	func triggerExtension(_ extensionID: UUID, profileID: UUID? = nil) {
		guard let pid = profileID ?? store.activeProfile?.id else { return }
		host?.showHoverSidebar()
		extensionManager?.triggerAction(for: extensionID, profileID: pid, activeTabID: store.activeTabID, relativeTo: addressContainer)
	}

	func togglePinnedTabsCollapsed() {
		guard !store.isPrivate, let space = store.activeSpace else { return }
		store.setPinnedExpanded(!space.isPinnedExpanded, for: space.id)
		activePage?.updateSpaceHeaderAppearance(animated: true)
		activePage?.reloadOutline()
	}

	func clearTodayTabs(in targetSpaceID: Space.ID? = nil) {
		guard let spaceID = targetSpaceID ?? store.activeSpaceID else { return }
		let today = store.todayTabs(in: spaceID)
		guard !today.isEmpty else { return }
		store.removeTabsAfterConfirmingUnload(
			today, partial: true, in: spaceID,
			willRemove: { [weak self] _ in
				if let self, spaceID == self.store.activeSpaceID {
					self.activePage?.pendingOutlineTransition = .clearToday
				}
			},
			didRemove: { [weak self] _ in
				guard let self else { return }
				self.clearTodayToastToken = self.host?.showToast(Self.clearTodayToastSegments)
			}
		)
	}

	func performBrowserUndo(isRedo: Bool) {
		let previousPage = activePage
		guard let action = isRedo ? store.redoLastAction() : store.undoLastAction() else { return }
		applyUndoTransition(for: action, on: previousPage)
	}

	func undoLastClose() {
		let previousPage = activePage
		let restored = store.undoLastClose()
		if !restored.isEmpty {
			applyUndoTransition(for: .restoreTabs(restored), on: previousPage)
		}
	}

	private func applyUndoTransition(for action: BrowserUndoAction, on previousPage: SpacePageView?) {
		if previousPage?.spaceID == store.activeSpaceID {
			previousPage?.pendingOutlineTransition = switch action {
				case .restoreTabs: .restoreTabs
				case .closeTabs: .clearToday
				case .moveFolder, .moveTab: .reorder
			}
		}
		if case .restoreTabs = action, let token = clearTodayToastToken {
			clearTodayToastToken = nil
			host?.dismissToast(animated: true, token: token)
		}
	}

	func revealTabInSidebar(_ tabID: UUID) {
		guard let tab = store.tabs[id: tabID], let page = activePage else { return }
		if tab.kind == .favorite {
			page.scrollToTop(); return
		}
		var needsReload = false
		if tab.kind == .pinned, let spaceID = tab.spaceID {
			if store.spaces[id: spaceID]?.isPinnedExpanded == false {
				store.setPinnedExpanded(true, for: spaceID)
				page.updateSpaceHeaderAppearance()
				needsReload = true
			}
			for fid in store.folderAncestors(of: tab.folderID) where store.folders[id: fid]?.isExpanded == false {
				store.setFolderExpanded(fid, isExpanded: true)
				needsReload = true
			}
		}
		if needsReload {
			page.reloadOutline(animated: false)
		}
		page.scrollTabIntoView(tabID)
	}

	func presentSpaceIconPicker(for spaceID: Space.ID, relativeTo anchor: NSView? = nil) {
		guard !store.isPrivate, store.spaces[id: spaceID] != nil else { return }
		dismissTransientUI()
		host?.showHoverSidebar()
		let targetAnchor = anchor ?? activePage?.spaceHeaderBadge ?? view
		spaceIconPicker.onInsert = { [weak self] emoji in
			guard let self else { return }
			self.store.updateSpace(spaceID, iconName: emoji)
			self.spaceIconPicker.dismiss()
		}
		spaceIconPicker.onDelete = nil
		spaceIconPicker.onSubmit = nil
		spaceIconPicker.onCancel = nil
		spaceIconPicker.presentCharacterPalette(relativeTo: targetAnchor, deferOrderFront: true)
	}

	private func presentDraftIconPicker(for draft: NewSpaceDraft, relativeTo anchor: NSView) {
		spaceIconPicker.onInsert = { [weak self, weak draft] emoji in
			draft?.pickedEmoji = emoji
			self?.spaceIconPicker.dismiss()
			draft?.focusTick &+= 1
		}
		spaceIconPicker.onDelete = { [weak draft] in draft?.pickedEmoji = nil }
		spaceIconPicker.onSubmit = { [weak draft] in draft?.submitCreate() }
		spaceIconPicker.onCancel = { [weak self] in self?.cancelNewSpace() }
		spaceIconPicker.presentCharacterPalette(relativeTo: anchor)
	}

	func presentSpaceThemePicker(for space: Space, relativeTo anchor: NSView? = nil, preferredEdge: NSRectEdge = .minY) {
		guard !store.isPrivate else { return }
		dismissTransientUI()
		host?.showHoverSidebar()
		let spaceID = space.id
		let picker = SpaceThemePopoverView(store: store, spaceID: spaceID) { [weak self] theme in
			guard let self else { return }
			self.store.updateSpace(spaceID, theme: theme)
			self.syncEffectivePalette(animatedDuration: self.canAnimateTransitions ? SpaceThemeSwatches.blendDuration : 0)
		}
		let targetAnchor = anchor ?? activePage?.spaceHeaderRow ?? view
		let anchorRect = view.convert(targetAnchor.bounds, from: targetAnchor)
		activePopover = (NSPopover.showSwiftUI(picker, relativeTo: anchorRect, of: view, preferredEdge: preferredEdge, delegate: self), .other)
	}

	// MARK: - In-Sidebar New Space Experience

	private var standardChromeViews: [NSView] {
		[addressContainer, downloadsTray.anchorView, addSpaceButton, footerHost]
	}

	func presentNewSpace() {
		guard !store.isPrivate, draftState.draft == nil,
		      let current = store.activeSpace,
		      let originIndex = store.spaces.index(id: current.id) else { return }
		newSpaceAnimation.finishPending()
		dismissTransientUI(keeping: .newSpace)
		host?.showHoverSidebar()

		let pageOne = SpaceTheme.presetPages[0].presets
		let initialTheme = (Array(pageOne.reversed()) + SpaceTheme.presets)
			.first { $0.id != current.theme.id } ?? pageOne[0]

		let draft = NewSpaceDraft(
			originSpaceID: current.id,
			insertIndex: originIndex + 1,
			initialProfileID: current.profileID,
			initialTheme: initialTheme
		)
		draft.onSelectTheme = { [weak self] _ in
			guard let self, self.isCreatingSpace else { return }
			self.syncEffectivePalette(animatedDuration: self.canAnimateTransitions ? SpaceThemeSwatches.blendDuration : 0)
		}
		draft.onCancel = { [weak self] in self?.cancelNewSpace() }
		draft.onCreate = { [weak self] in self?.commitNewSpace() }

		let hostView = NSHostingView(rootView: NewSpacePageView(store: store, draft: draft) { [weak self, weak draft] anchor in
			guard let self, let draft else { return }
			self.presentDraftIconPicker(for: draft, relativeTo: anchor)
		})
		hostView.wantsLayer = true
		hostView.safeAreaRegions = []
		hostView.translatesAutoresizingMaskIntoConstraints = true
		hostView.autoresizingMask = [.width, .height]

		let canAnimate = canAnimateTransitions && newSpaceClipView.bounds.width > 1
		newSpaceHost = hostView
		draftState.draft = draft

		newSpaceClipView.isHidden = false
		hostView.frame = newSpaceClipView.bounds
		newSpaceClipView.addSubview(hostView)
		hostView.layoutSubtreeIfNeeded()

		rebuildSpaceBar(activeSpaceID: nil, palette: draft.palette, animateSelection: canAnimate, draftDotAt: draft.insertIndex)
		updateBottomBarDivider(animated: canAnimate)
		footerBackdrop.setVisible(false, animated: canAnimate)
		NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)

		slideNewSpace(entering: true, pageView: hostView, spacePage: activePage, direction: -1, animated: canAnimate)
		syncEffectivePalette(animatedDuration: canAnimate ? 0.32 : 0)
	}

	func cancelNewSpace(to targetSpaceID: UUID? = nil, animated: Bool = true) {
		guard let draft = draftState.draft, let hostView = newSpaceHost else { return }
		newSpaceAnimation.finishPending()
		endPickingSpaceIcon()
		view.window?.makeFirstResponder(nil)

		let targetID = targetSpaceID ?? draft.originSpaceID
		let targetSpace = store.spaces[id: targetID] ?? store.activeSpace
		let direction = draft.slideDirection(to: targetSpace?.id, in: store.spaces)
		let canAnimate = animated && canAnimateTransitions && newSpaceClipView.bounds.width > 1

		newSpaceHost = nil
		draftState.draft = nil
		if let targetSpace, targetSpace.id != store.activeSpaceID {
			store.selectSpace(targetSpace.id)
		}
		if let targetSpace {
			rebuildSpaceBar(activeSpaceID: targetSpace.id, palette: targetSpace.palette)
		}

		activePage?.isHidden = false
		let incoming = targetSpace.map(ensureActivePage(for:))
		incoming?.isHidden = false
		setStandardChromeHidden(false)
		footerBackdrop.setVisible(hasFooterContent, animated: canAnimate)
		updateBottomBarDivider(animated: canAnimate)

		slideNewSpace(entering: false, pageView: hostView, spacePage: incoming, direction: direction, animated: canAnimate)
		syncEffectivePalette(animatedDuration: canAnimate ? 0.32 : 0)
	}

	private func commitNewSpace() {
		guard let draft = draftState.draft, let hostView = newSpaceHost,
		      let name = draft.trimmedName,
		      let targetProfileID = store.resolvedProfile(for: draft.selectedProfileID)?.id ?? store.activeProfile?.id else { return }
		newSpaceAnimation.finishPending()
		endPickingSpaceIcon()
		view.window?.makeFirstResponder(nil)
		let firstRowRect = draft.nameRowAnchor.map { view.convert($0.bounds, from: $0) } ?? .zero
		let hadCustomEmoji = draft.pickedEmoji != nil

		newSpaceHost = nil
		draftState.draft = nil
		guard let created = store.createSpace(
			name: name, iconName: draft.pickedEmoji ?? "🌐",
			theme: draft.theme, profileID: targetProfileID,
			insertAfter: draft.originSpaceID
		) else { return }

		let canAnimate = canAnimateTransitions && firstRowRect.width > 0
		let palette = created.palette
		lastSpaceChrome = SpaceChromeKey(space: created)

		activePage?.isHidden = false
		activePage?.endTransition(refresh: false)
		let targetPage = ensureActivePage(for: created)
		targetPage.isHidden = false
		rebuildSpaceBar(activeSpaceID: created.id, palette: palette)
		if canAnimate, let createdIndex = store.spaces.index(id: created.id) {
			spaceBar.animateCreated(at: createdIndex, palette: palette)
		}
		setStandardChromeHidden(false)
		view.layoutSubtreeIfNeeded()
		NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)

		let cleanup: @MainActor () -> Void = { [weak self, weak targetPage] in
			guard let self else { return }
			CATransaction.withoutAnimation {
				targetPage?.endTransition(refresh: true)
				hostView.layer?.removeAnimation(forKey: "newSpaceOpacity")
				hostView.removeFromSuperview()
				self.newSpaceClipView.isHidden = true
				self.resetChromeAnimationLayers()
			}
			self.footerBackdrop.setVisible(self.hasFooterContent, animated: false)
			self.updateBottomBarDivider(animated: false)
			self.host?.transientSidebarUIDidDismiss()
		}
		guard canAnimate else { cleanup(); return }

		draft.isCommitting = true
		hostView.layoutSubtreeIfNeeded()
		targetPage.beginTransition(activeTabID: store.activeTabID)
		newSpaceAnimation.run({
			hostView.layer?.animate("opacity", from: Float(1), to: Float(0), duration: 0.14, timing: .mosaicEaseOut, key: "newSpaceOpacity")
			targetPage.animateFlipIn(from: firstRowRect, in: view, hadCustomEmoji: hadCustomEmoji)
			for v in standardChromeViews where !v.isHidden {
				v.wantsLayer = true
				v.layer?.animate("opacity", from: Float(0), to: Float(1), duration: 0.20, delay: 0.06, timing: .mosaicEaseOut, key: "newSpaceOpacity")
			}
		}, onComplete: cleanup)
	}

	private func slideNewSpace(entering: Bool, pageView: NSView, spacePage: SpacePageView?, direction: CGFloat, animated: Bool) {
		let cleanup: @MainActor () -> Void = { [weak self, weak spacePage] in
			guard let self else { return }
			CATransaction.withoutAnimation {
				pageView.layer?.removeAnimation(forKey: "spaceSlide")
				pageView.layer?.transform = CATransform3DIdentity
				self.resetChromeAnimationLayers()
				if entering {
					self.setStandardChromeHidden(true)
					spacePage?.endTransition(refresh: false)
					spacePage?.isHidden = true
				} else {
					pageView.removeFromSuperview()
					self.newSpaceClipView.isHidden = true
					spacePage?.endTransition(refresh: true)
				}
			}
			if !entering {
				self.host?.transientSidebarUIDidDismiss()
			}
		}
		guard animated else { cleanup(); return }

		let stride = spaceCarouselClipView.bounds.width + Self.spacePageGap
		let (hostFrom, hostTo): (CGFloat, CGFloat) = entering ? (stride, 0) : (0, direction * stride)
		let (spaceFrom, spaceTo): (CGFloat, CGFloat) = entering ? (0, -stride) : (-direction * stride, 0)
		let (alphaFrom, alphaTo): (Float, Float) = entering ? (1, 0) : (0, 1)

		spacePage?.beginTransition(activeTabID: store.activeTabID)
		spacePage?.setSlideOffset(spaceFrom)
		pageView.layer?.transform = CATransform3DMakeTranslation(hostFrom, 0, 0)

		newSpaceAnimation.run({
			pageView.layer?.animateSpaceSlide(from: hostFrom, to: hostTo, keyPath: "transform.translation.x")
			spacePage?.animateSlide(from: spaceFrom, to: spaceTo, initialVelocity: 0)
			addressContainer.layer?.animateSpaceSlide(from: spaceFrom, to: spaceTo, keyPath: "transform.translation.x", key: "newSpaceSlide")
			for v in standardChromeViews where !v.isHidden {
				v.wantsLayer = true
				let duration: CFTimeInterval = entering ? (v === addressContainer ? 0.14 : 0.12) : 0.16
				v.layer?.animate("opacity", from: alphaFrom, to: alphaTo, duration: duration, timing: .mosaicEaseOut, key: "newSpaceOpacity")
			}
		}, onComplete: cleanup)
	}

	private func resetChromeAnimationLayers() {
		addressContainer.layer?.removeAnimation(forKey: "newSpaceSlide")
		addressContainer.layer?.transform = CATransform3DIdentity
		for v in standardChromeViews {
			v.layer?.removeAnimation(forKey: "newSpaceOpacity")
			v.layer?.opacity = 1
		}
	}

	private func setStandardChromeHidden(_ hidden: Bool) {
		for v in standardChromeViews {
			v.isHidden = hidden || (v === addSpaceButton && store.isPrivate)
		}
	}

	func promptNewFolder(in spaceID: UUID? = nil, parentFolderID: UUID? = nil) {
		guard !store.isPrivate else { return }
		NSAlert.promptText(title: "New Folder", placeholder: "Folder name", confirmTitle: "Create", in: view.window) { [weak self] in
			_ = self?.store.createFolder(name: $0, in: spaceID, parentFolderID: parentFolderID)
		}
	}

	private func updateAddressField() {
		let urlString = toolbarWebView?.displayedURL?.absoluteString ?? host?.activePageURL?.absoluteString ?? store.activeTab?.url
		addressBarLabel.setHost(urlString.map { URLResolver.displayHost(for: $0) } ?? "")
		updateAddressOverlay()
	}

	// MARK: - Space Swipe & Real-View Carousel Transitions

	override func scrollWheel(with event: NSEvent) {
		if !handleSidebarScrollWheel(event) {
			super.scrollWheel(with: event)
		}
	}

	override func swipe(with event: NSEvent) {
		guard !store.isPrivate, (store.spaces.count > 1 || isCreatingSpace), event.deltaX != 0 else { super.swipe(with: event); return }
		transitionToAdjacentSpace(delta: event.deltaX > 0 ? -1 : 1)
	}

	@discardableResult
	func handleSidebarScrollWheel(_ event: NSEvent) -> Bool {
		guard !store.isPrivate, store.spaces.count > 1 || isCreatingSpace else { return false }
		if activeTransition?.isDragging == true {
			return true
		}
		switch swipeTracker.process(deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY, phase: event.phase, momentumPhase: event.momentumPhase, timestamp: event.timestamp) {
			case .passThrough: return false
			case .beginFluidSwipe:
				if isCreatingSpace {
					transitionToAdjacentSpace(delta: event.scrollingDeltaX > 0 ? -1 : 1)
					return true
				}
				guard event.hasPreciseScrollingDeltas, event.phase == .began || event.phase == .changed, spaceCarouselClipView.bounds.width > 1 else { return false }
				beginInteractiveSpaceSwipe(with: event)
				return true
			case let .switchSpace(delta):
				transitionToAdjacentSpace(delta: delta)
				return true
		}
	}

	func transitionToSpace(at index: Int, animated: Bool = true) {
		if store.spaces.indices.contains(index) {
			transitionToSpace(store.spaces[index].id, animated: animated)
		}
	}

	func transitionToAdjacentSpace(delta: Int, animated: Bool = true) {
		if let draft = draftState.draft {
			if let targetID = draft.targetSpaceID(stepping: delta, in: store.spaces) {
				cancelNewSpace(to: targetID, animated: animated)
			} else if animated, canAnimateTransitions, let layer = newSpaceHost?.layer {
				layer.animateKeyframes("transform.translation.x", values: [0, -18, 0], keyTimes: [0, 0.35, 1], duration: 0.24, key: "spaceEdgeBounce")
			}
			return
		}
		if let target = store.adjacentSpace(delta: delta) {
			transitionToSpace(target.id, animated: animated)
		} else if animated, canAnimateTransitions, let layer = activePage?.layer {
			layer.animateKeyframes("transform.translation.x", values: [0, (delta > 0 ? -1 : 1) * 18, 0], keyTimes: [0, 0.35, 1], duration: 0.24, key: "spaceEdgeBounce")
		}
	}

	func transitionToSpace(_ targetSpaceID: UUID, animated: Bool = true, pinSharedFavorites: Bool = true, revealTabID: UUID? = nil) {
		if isCreatingSpace {
			cancelNewSpace(to: targetSpaceID, animated: animated)
			if let revealTabID {
				activePage?.scrollTabIntoView(revealTabID)
			}
			return
		}
		guard let current = store.activeSpace, current.id != targetSpaceID,
		      let fromIndex = store.spaces.index(id: current.id),
		      let toIndex = store.spaces.index(id: targetSpaceID),
		      let target = store.spaces[id: targetSpaceID] else { return }
		let canAnimate = animated && canAnimateTransitions && spaceCarouselClipView.bounds.width > 1
		let direction: CGFloat = toIndex > fromIndex ? -1 : 1
		guard canAnimate, let transition = beginSpaceTransition(current: current, candidateNeighbors: [target], pinSharedFavorites: pinSharedFavorites) else {
			cancelSpaceTransition()
			downloadsTray.dismiss(animated: false)
			store.selectSpace(targetSpaceID)
			if let revealTabID {
				activePage?.scrollTabIntoView(revealTabID)
			}
			return
		}
		mountTransitionNeighbor(target, slot: -direction, in: transition, revealTabID: revealTabID)
		commitSpaceSelection(targetSpaceID, themeDuration: 0.18, in: transition)
		settleTransition(transition, committedSpaceID: targetSpaceID, stripFrom: 0, stripTo: direction * transition.stride)
	}

	func cancelSpaceTransition() {
		finishSpaceTransition(committedSpaceID: nil)
		host?.endSpaceThemePreview()
		setSpaceBarAlphas()
	}

	private func beginSpaceTransition(current: Space, candidateNeighbors: [Space], pinSharedFavorites: Bool = true) -> SpaceTransition? {
		cancelSpaceTransition()
		guard let outgoing = activePage else { return nil }
		downloadsTray.dismiss(animated: false)
		let stride = spaceCarouselClipView.bounds.width + Self.spacePageGap
		let splitFavorites = pinSharedFavorites && !outgoing.favoritesGrid.isHidden && outgoing.favoritesGrid.bounds.height > 0
			&& candidateNeighbors.contains { $0.profileID == current.profileID }
		outgoing.beginTransition(activeTabID: store.activeTabID)
		let transition = SpaceTransition(outgoing: outgoing, currentSpace: current, splitFavorites: splitFavorites, stride: stride)
		activeTransition = transition
		return transition
	}

	private func cachedOrCreatePage(for space: Space, selectionOverride: SpacePageView.SelectionOverride = .live) -> SpacePageView {
		if let cached = cachedPages[space.id] {
			switch selectionOverride {
				case .live: cached.applySpace(space)
				case let .frozen(tabID): cached.prepareAsNeighbor(for: space, activeTabID: tabID)
			}
			return cached
		}
		let created = SpacePageView(space: space, store: store, sidebar: self, selectionOverride: selectionOverride)
		cachedPages[space.id] = created
		return created
	}

	private func mountTransitionNeighbor(_ space: Space, slot: CGFloat, in transition: SpaceTransition, revealTabID: UUID? = nil) {
		guard !transition.neighbors.contains(where: { $0.space.id == space.id }) else { return }
		let neighborActiveTab = revealTabID ?? store.resolvedActiveTabID(for: space)
		CATransaction.withoutAnimation {
			let page = cachedOrCreatePage(for: space, selectionOverride: .frozen(neighborActiveTab))
			page.frame = spaceCarouselClipView.bounds
			page.setSlideOffset(slot * transition.stride)
			page.appearance = page.palette.appearance
			page.favoritesGrid.alphaValue = (transition.splitFavorites && space.profileID == transition.currentSpace.profileID) ? 0 : 1
			if page.superview !== spaceCarouselClipView {
				spaceCarouselClipView.addSubview(page)
			}
			page.layoutSubtreeIfNeeded()
			if let neighborActiveTab {
				page.scrollTabIntoView(neighborActiveTab)
			}
			transition.neighbors.append((space, page, slot))
		}
	}

	private func commitSpaceSelection(_ spaceID: UUID, themeDuration: CFTimeInterval, in transition: SpaceTransition) {
		store.selectSpace(spaceID)
		syncEffectivePalette(animatedDuration: themeDuration)
		if transition.splitFavorites, store.spaces[id: spaceID]?.profileID == transition.currentSpace.profileID {
			transition.outgoing.reloadFavorites(selectionOverride: .live)
		}
		NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
	}

	private func settleTransition(
		_ transition: SpaceTransition, committedSpaceID: UUID?,
		stripFrom: CGFloat, stripTo: CGFloat, favFrom: CGFloat = 0, favTo: CGFloat = 0, initialVelocity: CGFloat = 0
	) {
		CATransaction.animate({
			transition.animateSettle(stripFrom: stripFrom, stripTo: stripTo, favFrom: favFrom, favTo: favTo, initialVelocity: initialVelocity)
		}) { [weak self, weak transition] in
			guard let self, let transition, self.activeTransition === transition else { return }
			self.finishSpaceTransition(committedSpaceID: committedSpaceID)
		}
	}

	private func finishSpaceTransition(committedSpaceID: UUID?) {
		guard let transition = activeTransition else { return }
		activeTransition = nil
		CATransaction.withoutAnimation {
			let winner = committedSpaceID.flatMap { id in transition.neighbors.first { $0.space.id == id }?.page }
			let keeper = winner ?? transition.outgoing
			for page in transition.neighbors.map(\.page) + [transition.outgoing] where page !== keeper {
				page.endTransition(refresh: false)
				page.removeFromSuperview()
			}
			if let winner {
				winner.endTransition(refresh: true)
				activePage = winner
			} else {
				let stayingOnOutgoing = store.activeSpace?.id == transition.outgoing.spaceID
				transition.outgoing.endTransition(refresh: stayingOnOutgoing)
				if let space = store.activeSpace, !stayingOnOutgoing {
					_ = ensureActivePage(for: space)
				}
			}
			setSpaceBarAlphas()
			updateBottomBarDivider(animated: false)
		}
	}

	private func beginInteractiveSpaceSwipe(with event: NSEvent) {
		guard let current = store.activeSpace, let index = store.spaces.index(id: current.id) else { return }
		let prev = index > 0 ? store.spaces[index - 1] : nil
		let next = index + 1 < store.spaces.count ? store.spaces[index + 1] : nil
		let candidates = [prev, next].compactMap(\.self)
		guard let transition = beginSpaceTransition(current: current, candidateNeighbors: candidates) else { return }
		let currentPalette = current.palette
		let prevPalette = prev?.palette
		let nextPalette = next?.palette
		let anyCrossesProfile = candidates.contains { $0.profileID != current.profileID }
		transition.isDragging = true
		transition.lastSample = (0, CACurrentMediaTime(), 0)

		event.trackSwipeEvent(options: [.clampGestureAmount], dampenAmountThresholdMin: next != nil ? -1 : 0, max: prev != nil ? 1 : 0) { [weak self, weak transition] amount, phase, isComplete, stop in
			MainActor.assumeIsolated {
				guard let self, let transition, self.activeTransition === transition, transition.isDragging else { stop.pointee = true; return }
				let now = CACurrentMediaTime()
				var velocity = transition.lastSample?.velocity ?? 0
				if let prevSample = transition.lastSample {
					let dt = now - prevSample.time
					velocity = dt > 0.001 && dt < 0.12 ? 0.65 * ((amount - prevSample.amount) / dt) + 0.35 * velocity : (dt >= 0.12 ? 0 : velocity)
				}
				transition.lastSample = (amount, now, velocity)

				let offsetX = amount * transition.stride
				let target: (space: Space, palette: SpacePalette, slot: CGFloat)? = if amount > 0, let prev, let prevPalette {
					(prev, prevPalette, -1)
				} else if amount < 0, let next, let nextPalette {
					(next, nextPalette, 1)
				} else {
					nil
				}
				if let target {
					self.mountTransitionNeighbor(target.space, slot: target.slot, in: transition)
				}
				let slideFav = target.map { $0.space.profileID != current.profileID } ?? anyCrossesProfile

				guard phase.contains(.ended) || phase.contains(.cancelled) || isComplete else {
					CATransaction.withoutAnimation {
						transition.applyOffset(offsetX, slideFavorites: slideFav)
						if let target {
							let p = min(1, abs(amount))
							self.host?.previewSpaceTheme(from: currentPalette, to: target.palette, fraction: p)
							self.setSpaceBarAlphas(source: current.id, target: target.space.id, fraction: p)
						} else {
							self.host?.endSpaceThemePreview()
							self.setSpaceBarAlphas()
						}
					}
					return
				}

				stop.pointee = true
				transition.isDragging = false
				transition.lastSample = nil
				let committed: Space? = phase.contains(.cancelled) ? nil
					: (prev != nil && ((amount > 0.30 && velocity > -0.8) || (amount > 0.06 && velocity > 1.1)) ? prev
						: (next != nil && ((amount < -0.30 && velocity < 0.8) || (amount < -0.06 && velocity < -1.1)) ? next : nil))
				if let committed {
					self.mountTransitionNeighbor(committed, slot: committed.id == prev?.id ? -1 : 1, in: transition)
				}
				let targetAmount: CGFloat = committed.map { $0.id == prev?.id ? 1 : -1 } ?? 0
				let targetOffset = targetAmount * transition.stride
				let remaining = targetAmount - amount

				if let committed {
					self.commitSpaceSelection(committed.id, themeDuration: 0.16, in: transition)
				} else {
					self.host?.endSpaceThemePreview(animatedDuration: 0.16); self.setSpaceBarAlphas()
				}

				guard abs(remaining) > 0.01 else {
					self.finishSpaceTransition(committedSpaceID: committed?.id)
					return
				}
				self.settleTransition(
					transition, committedSpaceID: committed?.id,
					stripFrom: offsetX, stripTo: targetOffset,
					favFrom: slideFav ? offsetX : 0,
					favTo: (committed.map { $0.profileID != current.profileID } ?? false) ? targetOffset : 0,
					initialVelocity: min(12, max(-8, velocity / remaining))
				)
			}
		}
	}

	private func setSpaceBarAlphas(source: UUID? = nil, target: UUID? = nil, fraction: CGFloat = 0) {
		spaceBar.setSwipeProgress(source: source, target: target, fraction: fraction)
	}

	// MARK: - Reactive State & Chrome Updates

	private func markInactivePagesDirty(includeActive: Bool = false) {
		for page in cachedPages.values where includeActive || page !== activePage {
			page.isDirty = true
		}
	}

	private func ensureActivePage(for space: Space) -> SpacePageView {
		if let activePage, activePage.spaceID == space.id {
			activePage.refreshIfNeeded(for: space)
			return activePage
		}
		activePage?.removeFromSuperview()
		let page = cachedOrCreatePage(for: space)
		page.setBottomScrollInset(currentFooterScrollInset)
		page.frame = spaceCarouselClipView.bounds
		spaceCarouselClipView.addSubview(page)
		activePage = page
		page.setSidebarHovered(isSidebarHovered, animated: false)
		updateBottomBarDivider(animated: false)
		return page
	}

	func bindToolbar(to webView: MosaicWebView?) {
		guard toolbarWebView !== webView || (webView != nil && toolbarObservations.isEmpty) else {
			updateAddressField()
			return
		}
		if toolbarWebView !== webView, activePopover?.kind == .translation {
			closeActivePopover()
		}
		toolbarWebView = webView
		toolbarObservations.removeAll()
		addressBarLabel.bindTranslation(to: webView)
		guard let webView else {
			backButton.isEnabled = false
			forwardButton.isEnabled = false
			reloadButton.isEnabled = false
			reloadButton.setReloadIcon(isLoading: false)
			updateAddressField()
			return
		}
		backButton.isEnabled = webView.canGoBack
		forwardButton.isEnabled = webView.canGoForward
		reloadButton.isEnabled = true
		reloadButton.setReloadIcon(isLoading: webView.isLoading)
		updateAddressField()
		toolbarObservations = [
			webView.observeOnMain(\.canGoBack) { [weak self] view, _, _ in self?.backButton.isEnabled = view.canGoBack },
			webView.observeOnMain(\.canGoForward) { [weak self] view, _, _ in self?.forwardButton.isEnabled = view.canGoForward },
			webView.observeOnMain(\.displayedURL) { [weak self] _, _, _ in self?.updateAddressField() },
			webView.observeOnMain(\.isLoading) { [weak self] view, _, _ in self?.reloadButton.setReloadIcon(isLoading: view.isLoading) },
		]
	}

	private func syncEffectivePalette(animatedDuration: CFTimeInterval = 0) {
		let palette = effectivePalette
		guard currentPalette != palette else { return }
		applyChromePalette(palette, animatedDuration: animatedDuration)
		if let page = activePage, !page.isTransitioning, !page.isHidden, let space = store.activeSpace {
			if animatedDuration > 0 {
				page.layer?.animateFadeTransition(duration: animatedDuration)
			}
			page.refreshIfNeeded(for: space)
		}
		host?.applyThemePalette(palette, animatedDuration: animatedDuration)
	}

	private func applyChromePalette(_ palette: SpacePalette, animatedDuration: CFTimeInterval = 0) {
		currentPalette = palette
		if animatedDuration > 0 {
			let fadeViews: [NSView] = [
				sidebarToggleButton, navStack, addressContainer,
				downloadsTray.anchorView, downloadsTray, bottomBarDivider, spaceBar, addSpaceButton,
			]
			for view in fadeViews where !view.isHidden {
				view.wantsLayer = true
				view.layer?.animateFadeTransition(duration: animatedDuration)
			}
		}
		let toolbarTint = palette.primaryText.withAlphaComponent(0.78)
		for btn in [sidebarToggleButton, backButton, forwardButton, reloadButton, moreButton] {
			btn.contentTintColor = toolbarTint
			btn.hoverFill = palette.hoverFill
		}
		addSpaceButton.contentTintColor = palette.secondaryText
		addSpaceButton.hoverFill = palette.hoverFill
		downloadsTray.applyPalette(palette)
		bottomBarDivider.layer?.backgroundColor = palette.hairline.cgColor
		footerBackdrop.applyPalette(palette, animatedDuration: animatedDuration)
		spaceCarouselClipView.appearance = palette.appearance
		newSpaceClipView.appearance = palette.appearance
		agentPopover.appearance = palette.appearance
		footerHost.appearance = palette.appearance
		addressBarLabel.applyPalette(palette)
		for btn in [copyURLButton, siteControlsButton] {
			btn.contentTintColor = toolbarTint
			btn.hoverFill = palette.pillHoverFill
		}
		spaceBar.applyPalette(palette)
		updateAddressOverlay()
	}

	private func startObserving() {
		observe { [weak self] in self?.syncEffectivePalette() }
		observe { [weak self] in
			guard let self, let space = self.store.activeSpace else { return }
			let key = SpaceChromeKey(space: space)
			guard self.lastSpaceChrome != key else { return }
			let previousSpaceID = self.lastSpaceChrome?.id
			self.lastSpaceChrome = key
			if self.isCreatingSpace {
				if previousSpaceID != nil, previousSpaceID != space.id {
					self.cancelNewSpace(to: space.id, animated: false)
				}
				return
			}
			if self.activeTransition == nil {
				self.ensureActivePage(for: space).applySpaceHeader(for: space)
			} else {
				self.markInactivePagesDirty(includeActive: true)
			}
		}
		observe { [weak self] in
			guard let self else { return }
			let url = self.store.activeTab?.url
			guard self.lastAddressURL != url || self.addressBarLabel.hostStringValue.isEmpty != (url == nil) else { return }
			self.lastAddressURL = url
			self.updateAddressField()
		}
		observe { [weak self] in
			guard let self, let space = self.store.activeSpace else { return }
			let hasActiveTab = self.store.activeTabID != nil
			let theme = self.effectiveTheme
			let key = (space.profileID, hasActiveTab, self.extensionManager?.pinnedActionRevision, theme)
			if let last = self.lastPinnedExtensions, last == key { return }
			self.lastPinnedExtensions = key
			let palette = self.effectivePalette
			let wasHidden = self.pinnedExtensionsBar.isHidden
			self.pinnedExtensionsBar.update(
				extensionManager: self.extensionManager, profileID: space.profileID, activeTabID: self.store.activeTabID,
				isVisible: hasActiveTab, buttonSize: CGSize(width: 28, height: 28),
				hoverFill: palette.pillHoverFill,
				fallbackTint: palette.primaryText.withAlphaComponent(0.78),
				onOpenSidebar: { [weak self] in self?.host?.openExtensionSidebar(for: $0) },
				onTrigger: { [weak self] id, _ in self?.triggerExtension(id, profileID: space.profileID) }
			)
			if !wasHidden || !self.pinnedExtensionsBar.isHidden {
				self.updateAddressOverlay()
			}
		}
		observe { [weak self] in
			guard let self, let space = self.store.activeSpace else { return }
			let validSpaceIDs = Set(self.store.spaces.map(\.id))
			self.cachedPages = self.cachedPages.filter { validSpaceIDs.contains($0.key) || $0.value === self.activePage }
			self.rebuildSpaceBar(
				activeSpaceID: self.isCreatingSpace ? nil : space.id,
				palette: self.effectivePalette,
				draftDotAt: self.draftState.draft?.insertIndex
			)
			if self.spaceIconPicker.isActive, self.spaceIconPicker.anchorView?.window == nil {
				self.endPickingSpaceIcon()
			}
		}
		observe { [weak self] in
			guard let self, let space = self.store.activeSpace else { return }
			_ = (self.store.tabs, self.store.folders, self.store.activeTabID)
			let deferred = self.activeTransition != nil || self.isCreatingSpace
			self.markInactivePagesDirty(includeActive: deferred)
			if !deferred {
				self.ensureActivePage(for: space).reloadContent(for: space)
			}
		}
		observe { [weak self] in
			guard let self else { return }
			let current = self.store.tabRowIndicators
			let changed = Set(current.keys).union(self.lastRowIndicators.keys).filter { current[$0] != self.lastRowIndicators[$0] }
			self.lastRowIndicators = current
			if !changed.isEmpty {
				self.markInactivePagesDirty(includeActive: self.activeTransition != nil)
				if self.activeTransition == nil {
					self.activePage?.refreshVisibleTabCells(matching: changed)
				}
			}
		}
		observe { [weak self] in
			guard let self else { return }
			if self.store.sidebarAgentIndicatorLabel == nil, self.agentPopover.isVisible {
				self.agentPopover.dismiss()
			}
		}
		if !store.isPrivate {
			observe { [weak self] in
				let revision = FaviconCache.shared.revision
				guard let self, self.lastFaviconRevision != revision else { return }
				self.lastFaviconRevision = revision
				self.markInactivePagesDirty(includeActive: self.activeTransition != nil)
				if self.activeTransition == nil {
					self.activePage?.refreshVisibleTabCells()
				}
			}
		}
	}

	private func updateAddressOverlay() {
		let hasActivePage = toolbarWebView != nil || store.activeTabID != nil
		let hasURL = (host?.activePageURL ?? store.activeTab.flatMap { URL(string: $0.url) }) != nil
		let hasExtensions = store.activeProfile.map { !(extensionManager?.activeExtensions(for: $0.id).isEmpty ?? true) } ?? false
		let hasSite = host.map { $0.activeTargetSite != nil } ?? (store.activeSite != nil)
		let showSiteControls = hasActivePage && (hasSite || hasExtensions)
		if !showSiteControls, activePopover?.kind == .siteControls {
			closeActivePopover()
		}
		let popoverActive = (activePopover?.kind == .siteControls || activePopover?.kind == .translation) && activePopover?.popover.isShown == true
		let active = addressContainer.isHovered || popoverActive
		let palette = currentPalette ?? .default
		addressContainer.layer?.backgroundColor = (active ? palette.overlay(dark: 0.095, light: 0.08) : palette.pillFill).cgColor
		copyURLButton.isHidden = !hasURL
		siteControlsButton.isHidden = !showSiteControls
		let showOverlay = hasActivePage && active && (hasURL || showSiteControls || !pinnedExtensionsBar.isHidden)
		addressOverlayStack.isHidden = !showOverlay
		if showOverlay {
			addressContainer.layoutSubtreeIfNeeded()
		}
		updateAddressFadeMask()
	}

	private func updateAddressFadeMask() {
		let showOverlay = !addressOverlayStack.isHidden
		let clearTrailing = showOverlay ? max(0, addressBarLabel.frame.maxX - addressOverlayStack.frame.minX + 4) : 0
		addressBarLabel.updateTrailingFade(clearTrailing: clearTrailing)
	}

	private func rebuildSpaceBar(
		activeSpaceID: UUID?, palette: SpacePalette,
		animateSelection: Bool? = nil, draftDotAt insertIndex: Int? = nil
	) {
		addSpaceButton.isHidden = store.isPrivate || isCreatingSpace
		guard !store.isPrivate else {
			spaceBar.clear()
			return
		}
		spaceBar.update(
			spaces: store.spaces.elements,
			activeSpaceID: activeSpaceID,
			palette: palette,
			animateSelection: animateSelection ?? (activeTransition?.isDragging != true),
			draftDotAt: insertIndex
		)
	}

	// MARK: - View Setup & Layout

	private func setupChromeAndLayout() {
		sidebarToggleButton.configureIcon(symbol: "sidebar.left", pointSize: 16, weight: .medium, tooltip: "Toggle Sidebar (⌘S)", size: 32) { MainAction.toggleSidebar.send() }
		backButton.configureIcon(symbol: "arrow.left", pointSize: 16, weight: .medium, tooltip: "Back (⌘[)", size: 32) { PageAction.goBack.send() }
		forwardButton.configureIcon(symbol: "arrow.right", pointSize: 16, weight: .medium, tooltip: "Forward (⌘])", size: 32) { PageAction.goForward.send() }
		reloadButton.configureIcon(symbol: "arrow.clockwise", pointSize: 16, weight: .medium, tooltip: "Reload (⌘R)", size: 32) { [weak self] in self?.host?.activeTargetWebView?.reloadOrStop() }
		moreButton.configureIcon(symbol: "ellipsis", pointSize: 14, weight: .semibold, tooltip: "More", size: 26) { [weak self] in
			guard let self else { return }
			self.popUpSidebarMenu(self.makeToolbarOverflowMenu(), below: self.moreButton)
		}
		moreButton.isHidden = true
		backButton.isEnabled = false
		forwardButton.isEnabled = false
		reloadButton.isEnabled = false
		backButton.pressEffect = .nudgeLeft
		forwardButton.pressEffect = .nudgeRight
		reloadButton.pressEffect = .rotateClockwise
		backButton.onLongPress = { [weak self] in self?.showHistoryMenu(isBack: true) }
		backButton.contextMenuProvider = { [weak self] in self?.makeHistoryMenu(isBack: true) }
		forwardButton.onLongPress = { [weak self] in self?.showHistoryMenu(isBack: false) }
		forwardButton.contextMenuProvider = { [weak self] in self?.makeHistoryMenu(isBack: false) }
		for item in [backButton, forwardButton, reloadButton, moreButton] {
			navStack.addArrangedSubview(item)
		}

		addressContainer.styleRounded(radius: 10, clips: true)
		addressBarLabel.placeholderString = "Search or enter URL"
		addressBarLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
		addressBarLabel.onStatusClick = { [weak self] in self?.toggleTranslationPopover() }
		copyURLButton.configureIcon(symbol: "link", pointSize: 14.5, weight: .medium, tooltip: "Copy URL (⇧⌘C)", size: 28) { [weak self] in
			self?.copyURLButton.playCheckmarkDraw()
			PageAction.copyURL.send()
		}
		copyURLButton.pressEffect = .scaleDown
		copyURLButton.enablesCheckmarkFeedback = true
		siteControlsButton.configureIcon(symbol: "slider.horizontal.2.square", pointSize: 16, weight: .medium, tooltip: "Site Controls", size: 28) { [weak self] in self?.toggleSiteControlsPopover() }
		addressOverlayStack.setHuggingPriority(.required, for: .horizontal)
		for v: NSView in [pinnedExtensionsBar, copyURLButton, siteControlsButton] {
			addressOverlayStack.addArrangedSubview(v)
		}
		addressOverlayStack.isHidden = true
		addressContainer.addSubviews(addressBarLabel, addressOverlayStack)
		addressBarLabel.snp.makeConstraints { $0.leading.equalToSuperview().offset(13); $0.trailing.equalToSuperview().inset(10); $0.top.bottom.equalToSuperview() }
		addressOverlayStack.snp.makeConstraints { $0.trailing.equalToSuperview().inset(4); $0.centerY.equalToSuperview() }
		addressContainer.onClick = { [weak self] in self?.host?.presentCommandPalette(mode: .openLocation) }
		addressContainer.onHoverChanged = { [weak self] _ in self?.updateAddressOverlay() }
		addressContainer.snp.makeConstraints { $0.height.equalTo(36) }

		downloadsTray.onPreviewFile = { [weak self] in self?.host?.previewDownloadedFile($0, sourceScreenRect: $1) }
		downloadsTray.onVisibilityChanged = { [weak self] visible in
			if !visible {
				self?.host?.transientSidebarUIDidDismiss()
			}
		}
		agentPopover.onVisibilityChanged = { [weak self] visible in
			guard let self else { return }
			self.footerHost.rootView = self.makeFooterView()
			if !visible {
				self.host?.transientSidebarUIDidDismiss()
			}
		}
		addSpaceButton.configureIcon(symbol: "plus", pointSize: 16, weight: .medium, tooltip: "New Space", size: 32) { [weak self] in
			self?.presentNewSpace()
		}
		addSpaceButton.pressEffect = .scaleDown

		spaceBar.onSelect = { [weak self] in self?.transitionToSpace($0) }
		spaceBar.onWillBeginDrag = { [weak self] in
			guard let self, !self.store.isPrivate, !self.isCreatingSpace else { return false }
			self.dismissTransientUI()
			return true
		}
		spaceBar.onReorder = { [weak self] spaceID, destination in
			_ = self?.store.moveSpace(spaceID, to: destination)
		}
		spaceBar.onDragEnded = { [weak self] in
			self?.host?.transientSidebarUIDidDismiss()
		}
		spaceBar.makeContextMenu = { [weak self] spaceID, button in
			guard let self, !self.isCreatingSpace, let current = self.store.spaces[id: spaceID] else { return nil }
			return self.makeSpaceMenu(for: current, iconAnchor: button, popoverAnchor: button, preferredEdge: .maxY)
		}

		spaceCarouselClipView.wantsLayer = true
		spaceCarouselClipView.layer?.masksToBounds = true
		newSpaceClipView.wantsLayer = true
		newSpaceClipView.layer?.masksToBounds = true
		newSpaceClipView.isHidden = true
		bottomBarDivider.wantsLayer = true
		bottomBarDivider.layer?.opacity = 0
		spaceIconPicker.onActiveChanged = { [weak self] active in
			guard let self else { return }
			if !active {
				self.activePage?.spaceHeaderRow.syncHover()
				self.host?.transientSidebarUIDidDismiss()
			}
			self.activePage?.updateSpaceHeaderAppearance()
		}
		view.addSubviews(spaceIconPicker, sidebarToggleButton, navStack, downloadsTray.anchorView, spaceBar, addSpaceButton, addressContainer, spaceCarouselClipView, newSpaceClipView, bottomBarDivider, footerBackdrop, footerHost, agentPopover, downloadsTray)

		sidebarToggleButton.snp.makeConstraints {
			toolbarAligner.leadingConstraint = $0.leading.equalToSuperview().offset(toolbarAligner.lastLeading).constraint
			toolbarAligner.topConstraint = $0.top.equalToSuperview().offset(toolbarAligner.lastTop).constraint
		}
		navStack.snp.makeConstraints {
			$0.trailing.equalToSuperview().inset(6).priority(999)
			$0.centerY.equalTo(sidebarToggleButton)
		}
		addressContainer.snp.makeConstraints {
			$0.leading.equalToSuperview().inset(8); $0.trailing.equalToSuperview().inset(8).priority(999)
			$0.top.equalTo(sidebarToggleButton.snp.bottom).offset(8)
		}
		spaceCarouselClipView.snp.makeConstraints {
			$0.leading.trailing.equalToSuperview()
			$0.top.equalTo(addressContainer.snp.bottom).offset(4)
			$0.bottom.equalTo(bottomBarDivider.snp.bottom)
		}
		newSpaceClipView.snp.makeConstraints {
			$0.leading.trailing.equalToSuperview()
			$0.top.equalTo(sidebarToggleButton.snp.bottom)
			$0.bottom.equalTo(bottomBarDivider.snp.bottom)
		}
		bottomBarDivider.snp.makeConstraints {
			$0.leading.trailing.equalToSuperview()
			$0.top.equalTo(spaceBar.snp.top).offset(-9)
			$0.height.equalTo(1)
		}
		footerBackdrop.snp.makeConstraints {
			$0.leading.trailing.equalToSuperview()
			$0.top.equalTo(footerHost.snp.top).offset(-footerBackdrop.fadeHeight)
			$0.bottom.equalTo(bottomBarDivider.snp.bottom)
		}
		footerHost.snp.makeConstraints {
			$0.leading.trailing.equalToSuperview().inset(8)
			$0.bottom.equalTo(bottomBarDivider.snp.top)
		}
		agentPopover.snp.makeConstraints {
			$0.leading.trailing.equalToSuperview().inset(8)
			$0.bottom.equalTo(footerHost.snp.top).offset(-6)
		}
		downloadsTray.snp.makeConstraints { $0.leading.trailing.equalToSuperview(); $0.bottom.equalTo(spaceBar.snp.top) }
		downloadsTray.anchorView.snp.makeConstraints { $0.leading.equalToSuperview().inset(10); $0.centerY.equalTo(spaceBar) }
		spaceBar.snp.makeConstraints {
			$0.centerX.equalToSuperview(); $0.bottom.equalToSuperview().inset(9); $0.height.equalTo(SpaceBarButton.size)
			$0.leading.greaterThanOrEqualTo(downloadsTray.anchorView.snp.trailing).offset(6).priority(999)
			$0.trailing.lessThanOrEqualTo(addSpaceButton.snp.leading).offset(-6).priority(999)
		}
		addSpaceButton.snp.makeConstraints { $0.trailing.equalToSuperview().inset(10).priority(999); $0.centerY.equalTo(spaceBar) }
	}

	// MARK: - Context Menus & Popovers

	func makeTabContextMenu(for tab: TabRecord) -> NSMenu {
		let menu = NSMenu()
		menu.autoenablesItems = false
		let tabID = tab.id
		menu.addAction("Copy Link") { [weak self] in
			guard let url = URL(string: tab.url) else {
				NSPasteboard.copyString(tab.url)
				return
			}
			let toast = tabID == self?.store.activeTabID ? "Copied Current URL" : "Copied Link"
			if let host = self?.host {
				host.copyURL(url, toast: toast)
			} else {
				NSPasteboard.copyURL(url)
			}
		}
		menu.addShareMenuItem(for: URL(string: tab.url).map { [$0] } ?? [tab.url])
		menu.addItem(.separator())
		menu.addAction("Rename…") { [weak self] in
			guard let self, let current = self.store.tabs[id: tabID] else { return }
			NSAlert.promptText(title: "Rename Tab", initial: current.displayTitle, placeholder: current.title, confirmTitle: "Save", in: self.view.window, allowModalFallback: false) {
				self.store.renameTab(tabID, customTitle: $0)
			}
		}
		let playing = store.runtimeState(for: tabID).isAudioPlaying
		menu.addAction(tab.isMuted ? "Unmute" : "Mute") { [weak self] in self?.host?.toggleMute(tabID) }.isEnabled = tab.isMuted || playing
		menu.addItem(.separator())
		menu.addAction("Duplicate") { [weak self] in _ = self?.store.duplicateTab(tabID) }
		let moveItem = NSMenuItem(title: "Move to", action: nil, keyEquivalent: "")
		if store.isPrivate || store.spaces.count <= 1 {
			moveItem.isEnabled = false
		} else {
			let sub = NSMenu()
			sub.autoenablesItems = false
			for space in store.spaces {
				let item = sub.addAction(space.displayLabel) { [weak self] in self?.moveTabToSpace(tabID, spaceID: space.id) }
				if space.id == tab.spaceID {
					item.state = .on; item.isEnabled = false
				}
			}
			moveItem.submenu = sub
		}
		menu.addItem(moveItem)
		menu.addItem(.separator())
		menu.addAction("Archive Tab") { [weak self] in
			if let self, let current = self.store.tabs[id: tabID] {
				self.store.removeTabsAfterConfirmingUnload([current], in: current.spaceID ?? self.store.activeSpaceID)
			}
		}
		menu.addAction("Archive Tabs Below") { [weak self] in
			if let self {
				self.store.removeTabsAfterConfirmingUnload(self.store.tabsBelow(tabID), partial: true, in: self.store.tabs[id: tabID]?.spaceID ?? self.store.activeSpaceID)
			}
		}.isEnabled = !store.tabsBelow(tabID).isEmpty
		return menu
	}

	private func moveTabToSpace(_ tabID: UUID, spaceID targetSpaceID: UUID) {
		guard let tab = store.tabs[id: tabID], let target = store.spaces[id: targetSpaceID], tab.spaceID != targetSpaceID else { return }
		let wasFavorite = tab.kind == .favorite
		let shouldSlide = store.activeSpace?.id != targetSpaceID
		let affected = tab.profileID != target.profileID ? [tabID] : []
		store.guardUnload(of: affected) { [weak self] _ in
			guard let self else { return }
			_ = self.store.moveTabToSpace(tabID, spaceID: targetSpaceID, select: !shouldSlide)
			if shouldSlide {
				self.transitionToSpace(targetSpaceID, pinSharedFavorites: !wasFavorite, revealTabID: tabID)
			} else {
				self.activePage?.scrollTabIntoView(tabID)
			}
		}
	}

	private var hasFooterContent: Bool {
		footerRestingHeight > 0.5
	}

	private var currentFooterScrollInset: CGFloat {
		hasFooterContent ? footerRestingHeight + 12 : 0
	}

	private func makeFooterView() -> SidebarFooterView {
		SidebarFooterView(
			store: store,
			updater: updater,
			isAgentPopoverOpen: agentPopover.isVisible,
			onToggleAgentPopover: { [weak self] in self?.toggleAgentPopover() },
			onTogglePlayPause: { [weak self] id, playing in self?.host?.togglePlayPause(id, isCurrentlyPlaying: playing) },
			onToggleMute: { [weak self] in self?.host?.toggleMute($0) },
			onTogglePiP: { [weak self] in self?.host?.togglePiP($0) },
			onRestartAndUpdate: { [weak self] in
				guard let self, let url = self.updater?.restartAndUpdate() else { return }
				_ = self.store.openTab(url: url, kind: .today, select: true)
			},
			onOpenReleaseNotes: { [weak self] url in
				guard let self else { return }
				_ = self.store.openTab(url: url, kind: .today, select: true)
				self.updater?.dismissUpdatedHint()
			},
			onDismissUpdated: { [weak self] in self?.updater?.dismissUpdatedHint() },
			onUpdateHintInteractingChanged: { [weak self] interacting in
				guard let self else { return }
				self.isUpdateHintInteracting = interacting
				if !interacting {
					self.host?.transientSidebarUIDidDismiss()
				}
			},
			onRestingHeightChanged: { [weak self] height in
				self?.applyFooterRestingHeight(height)
			}
		)
	}

	private func applyFooterRestingHeight(_ height: CGFloat) {
		let clamped = height > 0.5 ? height : 0
		guard abs(clamped - footerRestingHeight) > 0.5 else { return }
		footerRestingHeight = clamped
		footerBackdrop.setVisible(hasFooterContent && !isCreatingSpace, animated: view.window?.isVisible == true)
		let inset = currentFooterScrollInset
		activePage?.setBottomScrollInset(inset)
		for page in cachedPages.values {
			page.setBottomScrollInset(inset)
		}
		updateBottomBarDivider()
	}

	func updateBottomBarDivider(for page: SpacePageView? = nil, animated: Bool = true) {
		if let page, page !== activePage {
			return
		}
		let show = !isCreatingSpace && !hasFooterContent && (activePage?.hasBottomOverflow ?? false)
		guard show != isBottomBarDividerShown else { return }
		isBottomBarDividerShown = show
		bottomBarDivider.layer?.setAnimated("opacity", to: show ? 1 : 0, duration: 0.15, animated: animated && view.canAnimateMotion, key: "bottomDivider")
	}

	private func toggleAgentPopover() {
		if agentPopover.isVisible {
			agentPopover.dismiss(); return
		}
		guard !store.isPrivate else { return }
		closeActivePopover()
		downloadsTray.dismiss(animated: false)
		let content = SidebarAgentPopoverView(
			store: store,
			onSelectTab: { [weak self] id in
				self?.store.selectTab(id)
				self?.agentPopover.dismiss()
			},
			onCloseTab: { [weak self] id in
				self?.host?.closeTab(id, forceDelete: true)
			}
		)
		agentPopover.present(content: content, anchorView: footerHost)
	}

	private func toggleSiteControlsPopover() {
		if activePopover?.kind == .siteControls, activePopover?.popover.isShown == true {
			closeActivePopover(); return
		}
		guard toolbarWebView != nil || store.activeTab != nil else { return }
		closeActivePopover()
		let content = SiteControlsPopoverView(store: store, adblockManager: adblockManager, extensionManager: extensionManager, host: host) { [weak self] work in
			self?.closeActivePopover()
			Task { @MainActor in work() }
		}
		let buttonRect = addressContainer.convert(siteControlsButton.bounds, from: siteControlsButton)
		activePopover = (NSPopover.showSwiftUI(
			content, width: SiteControlsPopoverView.popoverWidth,
			relativeTo: NSRect(x: buttonRect.minX, y: 0, width: buttonRect.width, height: addressContainer.bounds.height),
			of: addressContainer, preferredEdge: .minY, delegate: self
		), .siteControls)
		updateAddressOverlay()
	}

	private func toggleTranslationPopover() {
		if activePopover?.kind == .translation, activePopover?.popover.isShown == true {
			closeActivePopover(); return
		}
		guard let controller = toolbarWebView?.translation, controller.state.isVisibleInAddressBar else { return }
		closeActivePopover()
		let popover = NSPopover.showTranslationPopover(controller: controller, relativeTo: addressBarLabel.statusAnchorView, in: addressContainer, delegate: self)
		activePopover = (popover, .translation)
		updateAddressOverlay()
	}

	private func makeHistoryMenu(isBack: Bool) -> NSMenu? {
		guard let webView = host?.activeTargetWebView else { return nil }
		let entries = webView.backForwardEntries(back: isBack, limit: 15)
		guard !entries.isEmpty else { return nil }
		let menu = NSMenu()
		for entry in entries {
			let hostName = entry.url.host(percentEncoded: false) ?? ""
			let item = menu.addAction(entry.title.count > 48 ? String(entry.title.prefix(47)) + "…" : entry.title) { [weak webView] in
				webView?.navigate(to: entry)
			}
			item.setVisibleImage((store.isPrivate ? nil : FaviconCache.shared.cachedImage(for: hostName)) ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil), size: NSSize(width: 16, height: 16))
		}
		return menu
	}

	func makeToolbarOverflowMenu() -> NSMenu {
		let menu = NSMenu()
		let isLoading = (host?.activeTargetWebView ?? toolbarWebView)?.isLoading == true
		menu.addItem(MainAction.toggleSidebar.makeMenuItem("Hide Sidebar", key: "s", symbol: "sidebar.left", target: host))
		menu.addItem(isLoading
			? PageAction.stopLoading.makeMenuItem("Stop", key: ".", symbol: "xmark", target: host)
			: PageAction.reload.makeMenuItem("Reload", key: "r", symbol: "arrow.clockwise", target: host))
		return menu
	}

	private func popUpSidebarMenu(_ menu: NSMenu, below anchor: NSView, gap: CGFloat = 6, onDismiss: (() -> Void)? = nil) {
		isMenuOpen = true
		menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + gap), in: anchor)
		isMenuOpen = false
		(anchor as? HoverIconButton)?.syncHover()
		onDismiss?()
		setSidebarHovered(rootHoverView.isMouseInside, animated: true)
		host?.transientSidebarUIDidDismiss()
	}

	private func showHistoryMenu(isBack: Bool) {
		guard let menu = makeHistoryMenu(isBack: isBack) else { return }
		popUpSidebarMenu(menu, below: isBack ? backButton : forwardButton)
	}

	func makeSpaceMenu(
		for space: Space,
		iconAnchor: NSView? = nil,
		popoverAnchor: NSView? = nil,
		preferredEdge: NSRectEdge = .minY
	) -> NSMenu {
		let menu = NSMenu()
		menu.addAction("Change Space Icon…") { [weak self, weak iconAnchor] in
			self?.presentSpaceIconPicker(for: space.id, relativeTo: iconAnchor)
		}
		menu.addAction("Rename Space…") { [weak self] in
			guard let self else { return }
			if space.id != self.store.activeSpaceID {
				self.store.selectSpace(space.id)
			}
			if let current = self.store.spaces[id: space.id] {
				self.ensureActivePage(for: current).beginRenamingSpace()
			}
		}
		menu.addAction("Edit Theme Color…") { [weak self, weak popoverAnchor] in
			self?.presentSpaceThemePicker(for: space, relativeTo: popoverAnchor, preferredEdge: preferredEdge)
		}
		let profileItem = NSMenuItem(title: "Set Profile", action: nil, keyEquivalent: "")
		profileItem.submenu = NSMenu.makeProfileMenu(profiles: store.profiles.elements, selectedID: space.profileID) { [weak self] profileID in
			guard let self, let current = self.store.spaces[id: space.id], current.profileID != profileID else { return }
			let affected = self.store.tabs.elements.filter { $0.spaceID == space.id }.map(\.id)
			self.store.guardUnload(of: affected) { _ in self.store.updateSpace(space.id, profileID: profileID) }
		}
		menu.addItem(profileItem)
		menu.addItem(.separator())
		menu.addAction("New Folder") { [weak self] in self?.promptNewFolder(in: space.id) }
		if store.spaces.count > 1 {
			menu.addItem(.separator())
			menu.addAction("Delete Space") { [weak self] in
				guard let self else { return }
				let tabIDs = self.store.tabs.elements.filter { $0.spaceID == space.id }.map(\.id)
				self.store.guardUnload(of: tabIDs) { _ in self.store.deleteSpace(space.id) }
			}
		}
		return menu
	}

	func showSpaceMenu(relativeTo button: NSView, headerRow: ClickableView) {
		guard let space = store.activeSpace else { return }
		popUpSidebarMenu(makeSpaceMenu(for: space), below: button, gap: 4) { headerRow.syncHover() }
	}
}

extension SidebarViewController: NSPopoverDelegate {
	func popoverDidClose(_ notification: Notification) {
		guard let popover = notification.object as? NSPopover, let active = activePopover, popover === active.popover else { return }
		activePopover = nil
		if active.kind == .siteControls || active.kind == .translation {
			addressContainer.syncHover(); updateAddressOverlay()
		}
		setSidebarHovered(rootHoverView.isMouseInside, animated: true)
		host?.transientSidebarUIDidDismiss()
	}
}
