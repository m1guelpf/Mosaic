import AppKit
import WebKit
import SwiftUI
import SnapKit
import SwiftNavigation

@MainActor
final class MosaicLiteWindowController: AuxiliaryBrowserWindowController, NSPopoverDelegate {
	private static let barHeight: CGFloat = 32
	private static let barInset: CGFloat = 10
	private static let toolbarSpring = Spring(response: 0.4, dampingRatio: 0.5)
	private static let toolbarOpacityDuration: CFTimeInterval = 0.2
	private static let urlLoadingShiftUp: CGFloat = -4
	private static let indicatorLoadingShiftDown: CGFloat = 8

	private let store: BrowserStore
	private let initialURL: URL?
	private(set) var lastActiveAt: Date = .now
	private(set) var targetSpaceID: UUID?
	var onPromote: ((WebViewHandoff) -> Void)?

	override var activeTargetStore: BrowserStore? {
		store
	}

	override var activePageURL: URL? {
		webView.displayedURL ?? initialURL
	}

	private enum ActivePopoverKind { case extensions, translation }

	private var spacesObservation: ObserveToken?
	private var extensionsObservation: ObserveToken?
	private var appliedIsDark: Bool?
	private var lastOpenButtonKey: (name: String, hasMultiple: Bool, isDark: Bool)?
	private var currentPalette: SpacePalette = .mosaicLite(isDark: true)
	private var needsInitialCommandBar = false
	private var activePopover: (popover: NSPopover, kind: ActivePopoverKind)?
	private var topBarAligner = TrafficLightBarAligner(initialTop: 10, initialLeading: 92)
	private var addressLabelCenterYConstraint: Constraint?
	private var loadingIndicatorCenterYConstraint: Constraint?
	private var isToolbarLoading = false

	private let backButton = HoverIconButton(cornerRadius: 8)
	private let addressPill = ClickableView()
	private let addressBarLabel = AddressBarLabelView(style: .mosaicLite)
	private let pinnedExtensionsBar = PinnedExtensionsBarView()
	private let extensionsButton = HoverIconButton(cornerRadius: 5)
	private let copyButton = HoverIconButton(cornerRadius: 5)
	private let openSplitPill = NSView()
	private let openActionSegment = ClickableView()
	private let openTitleLabel = NSTextField(labelWithString: "")
	private let openShortcutBadge = NSView()
	private let openShortcutLabel = NSTextField(labelWithString: "⌘O")
	private let openSplitDivider = NSView()
	private let spaceMenuButton = HoverIconButton(cornerRadius: 0)

	init(store: BrowserStore, initialURL: URL?, cascadeOffset: CGFloat = 0, runtime: MosaicEngineRuntime) {
		let initialSpace = store.activeSpace ?? store.spaces.first
		let profileID = initialSpace?.profileID ?? store.activeProfile?.id ?? UUID()
		let webView = runtime.makeWebView(profileID: profileID, isPrivate: false, processDisplayName: "Mosaic Lite", url: initialURL)
		let window = NSWindow.makeMosaicWindow(
			contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
			minSize: NSSize(width: 520, height: 380),
			toolbarIdentifier: "MosaicLiteToolbar",
			toolbarStyle: .unified,
			autosaveName: "MosaicLiteWindow",
			cascadeOffset: cascadeOffset
		)
		window.title = "Mosaic Lite"
		self.store = store
		self.initialURL = initialURL
		targetSpaceID = initialSpace?.id
		super.init(
			profileID: profileID, initialHost: initialURL?.normalizedHost, store: store,
			window: window, webView: webView, runtime: runtime
		)
		webDelegate.openBlankInSameView = true
		buildUI()
		if let initialURL {
			addressBarLabel.setHost(URLResolver.displayHost(for: initialURL.absoluteString))
			webView.loadNavigableURL(initialURL)
			window.initialFirstResponder = webView
		} else {
			addressBarLabel.setHost("Search or enter URL…", isPlaceholder: true)
			needsInitialCommandBar = true
		}
	}

	private func buildUI() {
		let effectView = NSVisualEffectView()
		effectView.blendingMode = .behindWindow
		effectView.material = .underWindowBackground
		effectView.state = .followsWindowActiveState
		window?.contentView = effectView
		effectView.mountAutoresizing(backgroundView)

		backButton.configureIcon(symbol: "chevron.left", pointSize: 14, weight: .medium, tooltip: "Back (⌘[)", size: 28) { [weak webView] in webView?.goBack() }
		backButton.pressEffect = .nudgeLeft
		backButton.isEnabled = false
		backButton.isHidden = true

		addressPill.styleRounded(radius: 8, borderWidth: 0.5, clips: true)
		addressPill.setContentHuggingPriority(.defaultLow, for: .horizontal)
		addressPill.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		addressPill.onClick = { [weak self] in self?.presentCommandBar() }

		extensionsButton.configureIcon(symbol: "puzzlepiece.extension", pointSize: 14.5, weight: .medium, tooltip: "Extensions", size: nil) { [weak self] in self?.toggleExtensionsPopover() }
		extensionsButton.isHidden = webDelegate.runtime.extensionManager == nil
		copyButton.configureIcon(symbol: "link", pointSize: 14.5, weight: .medium, tooltip: "Copy Link (⇧⌘C)", size: nil) { [weak self] in
			guard let self, self.activePageURL != nil else { return }
			self.copyButton.playCheckmarkDraw()
			self.handlePageAction(.copyURL, sender: nil)
		}
		copyButton.pressEffect = .scaleDown
		copyButton.enablesCheckmarkFeedback = true
		for btn in [extensionsButton, copyButton] {
			btn.snp.makeConstraints { $0.width.equalTo(26); $0.height.equalTo(26) }
		}

		let trailingIconsStack = NSStackView.make(.horizontal, spacing: 2, views: [pinnedExtensionsBar, extensionsButton, copyButton])
		trailingIconsStack.detachesHiddenViews = true

		addressBarLabel.onStatusClick = { [weak self] in self?.toggleTranslationPopover() }

		addressPill.addSubviews(addressBarLabel, loadingIndicator, trailingIconsStack)
		trailingIconsStack.snp.makeConstraints { $0.trailing.equalToSuperview().inset(4); $0.centerY.equalToSuperview() }
		addressBarLabel.snp.makeConstraints {
			$0.height.equalToSuperview()
			addressLabelCenterYConstraint = $0.centerY.equalToSuperview().constraint
			$0.leading.greaterThanOrEqualToSuperview().offset(10)
			$0.trailing.lessThanOrEqualTo(trailingIconsStack.snp.leading).offset(-8)
			$0.centerX.equalToSuperview().priority(.low)
		}
		loadingIndicator.alphaValue = 0
		loadingIndicator.onActiveChanged = { [weak self] in self?.setToolbarLoading($0) }
		loadingIndicator.snp.makeConstraints {
			$0.centerX.equalTo(addressBarLabel)
			loadingIndicatorCenterYConstraint = $0.centerY.equalToSuperview().constraint
		}

		openSplitPill.styleRounded(radius: 8, borderWidth: 0.5, clips: true)
		openSplitPill.setContentHuggingPriority(.required, for: .horizontal)
		openSplitPill.setContentCompressionResistancePriority(.required, for: .horizontal)
		openTitleLabel.setContentHuggingPriority(.required, for: .horizontal)
		openTitleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

		openShortcutBadge.styleRounded(radius: 4.5, continuous: true)
		openShortcutLabel.configureLabel(size: 11, weight: .medium)
		openShortcutBadge.addSubview(openShortcutLabel)
		openShortcutLabel.snp.makeConstraints { $0.leading.trailing.equalToSuperview().inset(4.5); $0.top.bottom.equalToSuperview().inset(2) }

		let openLabelStack = NSStackView.make(.horizontal, spacing: 6, views: [openTitleLabel, openShortcutBadge])
		openActionSegment.wantsLayer = true
		openActionSegment.absorbsChildClicks = true
		openActionSegment.onClick = { [weak self] in self?.handlePageAction(.expandToTab, sender: nil) }
		openActionSegment.addSubview(openLabelStack)
		openLabelStack.snp.makeConstraints { $0.leading.equalToSuperview().offset(11); $0.trailing.equalToSuperview().inset(9); $0.centerY.equalToSuperview() }

		openSplitDivider.wantsLayer = true
		openSplitDivider.snp.makeConstraints { $0.width.equalTo(1); $0.height.equalTo(Self.barHeight) }
		spaceMenuButton.configureIcon(symbol: "chevron.down", pointSize: 10.5, weight: .semibold, tooltip: "Choose Space", size: nil) { [weak self] in self?.showSpaceMenu() }
		spaceMenuButton.snp.makeConstraints { $0.width.equalTo(28); $0.height.equalTo(Self.barHeight) }

		let splitStack = NSStackView.make(.horizontal, spacing: 0, views: [openActionSegment, openSplitDivider, spaceMenuButton])
		splitStack.detachesHiddenViews = true
		openSplitPill.addSubview(splitStack)
		splitStack.pinEdges(to: openSplitPill)
		openActionSegment.snp.makeConstraints { $0.height.equalTo(Self.barHeight) }

		let topBarStack = NSStackView.make(.horizontal, spacing: 8, views: [backButton, addressPill, openSplitPill])
		topBarStack.detachesHiddenViews = true
		backgroundView.addSubview(topBarStack)
		topBarStack.snp.makeConstraints {
			topBarAligner.topConstraint = $0.top.equalToSuperview().offset(topBarAligner.lastTop).constraint
			topBarAligner.leadingConstraint = $0.leading.equalToSuperview().offset(topBarAligner.lastLeading).constraint
			$0.trailing.equalToSuperview().inset(Self.barInset)
			$0.height.equalTo(Self.barHeight)
		}
		addressPill.snp.makeConstraints { $0.height.equalTo(Self.barHeight) }
		openSplitPill.snp.makeConstraints { $0.height.equalTo(Self.barHeight) }

		mountViewport(below: topBarStack.snp.bottom, topOffset: Self.barInset, edgeInset: 0)
		backgroundView.onLayout = { [weak self] in self?.alignTopBarToTrafficLights() }
		backgroundView.onAppearanceChanged = { [weak self] in self?.applyAppearanceTheme() }
		applyAppearanceTheme()
		spacesObservation = observe { [weak self] in self?.updateOpenInSpaceButton() }
		extensionsObservation = observe { [weak self] in
			guard let self else { return }
			_ = self.webDelegate.runtime.extensionManager?.pinnedActionRevision
			self.updatePinnedExtensions()
		}
		addressBarLabel.bindTranslation(to: webView)

		observations = [
			webView.observeOnMain(\.displayedURL) { [weak self] view, _, _ in
				guard let self, let url = view.displayedURL else { return }
				lastActiveAt = .now
				addressBarLabel.setHost(URLResolver.displayHost(for: url.absoluteString))
			},
			webView.observeOnMain(\.title) { [weak self] view, _, _ in self?.window?.title = view.title ?? "Mosaic Lite" },
			webView.observeOnMain(\.canGoBack) { [weak self] view, _, _ in
				self?.backButton.isEnabled = view.canGoBack
				self?.backButton.isHidden = !view.canGoBack
			},
		]
	}

	private func setToolbarLoading(_ active: Bool) {
		guard isToolbarLoading != active else { return }
		isToolbarLoading = active
		let items: [(view: NSView, constraint: Constraint?, offset: CGFloat)] = [
			(addressBarLabel, addressLabelCenterYConstraint, active ? Self.urlLoadingShiftUp : 0),
			(loadingIndicator, loadingIndicatorCenterYConstraint, active ? Self.indicatorLoadingShiftDown : 0),
		]
		let oldMidY = items.map { $0.view.frame.midY + ($0.view.layer?.liveTranslation.y ?? 0) }
		for item in items {
			item.constraint?.update(offset: item.offset)
		}
		addressPill.layoutSubtreeIfNeeded()

		let targetAlpha: CGFloat = active ? 1 : 0
		guard addressPill.canAnimateMotion else {
			loadingIndicator.alphaValue = targetAlpha
			return
		}
		for (item, oldY) in zip(items, oldMidY) where abs(oldY - item.view.frame.midY) > 0.25 {
			item.view.layer?.animateSpring("transform.translation.y", from: oldY - item.view.frame.midY, to: CGFloat(0), spring: Self.toolbarSpring, key: "liteToolbarSlide")
		}
		NSAnimationContext.runAnimationGroup { ctx in
			ctx.duration = Self.toolbarOpacityDuration
			ctx.timingFunction = .init(name: .easeOut)
			loadingIndicator.animator().alphaValue = targetAlpha
		}
	}

	private func alignTopBarToTrafficLights() {
		topBarAligner.align(in: backgroundView, barHeight: Self.barHeight, minTop: 8, leadingGap: 13, fullScreenLeading: Self.barInset)
	}

	private var targetSpace: Space? {
		store.resolvedSpace(for: targetSpaceID) ?? store.spaces.first
	}

	private func applyAppearanceTheme() {
		let isDark = backgroundView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
		guard appliedIsDark != isDark else { return }
		appliedIsDark = isDark
		let palette = SpacePalette.mosaicLite(isDark: isDark)
		currentPalette = palette
		applyWindowTheme(palette)
		loadingIndicator.applyPalette(palette)
		for btn in [backButton, extensionsButton, copyButton, spaceMenuButton] {
			btn.contentTintColor = palette.secondaryText
			btn.hoverFill = palette.hoverFill
		}
		updatePinnedExtensions()

		addressPill.baseFill = palette.pillFill
		addressPill.hoverFill = palette.pillHoverFill
		addressPill.layer?.borderColor = palette.hairline.cgColor
		addressBarLabel.applyPalette(palette)

		openShortcutLabel.textColor = palette.secondaryText
		openShortcutBadge.layer?.backgroundColor = palette.overlay(dark: 0.09, light: 0.08).cgColor

		let splitBorder = palette.overlay(dark: 0.16, light: 0.14)
		openSplitPill.layer?.backgroundColor = palette.overlay(dark: 0.09, light: 0.07).cgColor
		openSplitPill.layer?.borderColor = splitBorder.cgColor
		openActionSegment.hoverFill = palette.hoverFill
		openSplitDivider.layer?.backgroundColor = splitBorder.cgColor

		updateOpenInSpaceButton()
	}

	private func updateOpenInSpaceButton() {
		let space = targetSpace
		if let space, targetSpaceID != space.id {
			targetSpaceID = space.id
		}
		let name = space?.name ?? "Mosaic"
		let hasMultipleSpaces = store.spaces.count > 1
		let key = (name, hasMultipleSpaces, currentPalette.isDark)
		if let last = lastOpenButtonKey, last == key { return }
		lastOpenButtonKey = key
		let attributed = NSMutableAttributedString(
			string: "Open in ",
			attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .regular), .foregroundColor: currentPalette.primaryText.withAlphaComponent(0.74)]
		)
		attributed.append(NSAttributedString(
			string: name,
			attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: currentPalette.primaryText]
		))
		openTitleLabel.attributedStringValue = attributed
		openActionSegment.toolTip = "Open in \(name) (⌘O)"
		openSplitDivider.isHidden = !hasMultipleSpaces
		spaceMenuButton.isHidden = !hasMultipleSpaces
	}

	private func updatePinnedExtensions() {
		let manager = webDelegate.runtime.extensionManager
		pinnedExtensionsBar.update(
			extensionManager: manager, profileID: profileID, activeTabID: tabID,
			cornerRadius: 5, buttonSize: CGSize(width: 26, height: 26),
			hoverFill: currentPalette.hoverFill, fallbackTint: currentPalette.secondaryText
		) { [weak self] id, anchor in
			guard let self else { return }
			manager?.triggerAction(for: id, profileID: profileID, activeTabID: tabID, relativeTo: anchor)
		}
	}

	func makeSpaceMenu() -> NSMenu? {
		guard store.spaces.count > 1 else { return nil }
		let menu = NSMenu()
		menu.autoenablesItems = false
		let canOpen = activePageURL != nil
		for space in store.spaces {
			let item = menu.addAction("Open in \(space.displayLabel)") { [weak self] in self?.promote(to: space) }
			item.isEnabled = canOpen
		}
		menu.minimumWidth = openSplitPill.bounds.width
		return menu
	}

	private func showSpaceMenu() {
		guard let menu = makeSpaceMenu() else { return }
		let menuWidth = max(openSplitPill.bounds.width, menu.size.width)
		menu.popUp(positioning: nil, at: NSPoint(x: openSplitPill.bounds.width - menuWidth, y: -4), in: openSplitPill)
	}

	private func promote(to space: Space) {
		guard let url = activePageURL else { return }
		let canTransfer = space.profileID == profileID
		if !canTransfer, !webDelegate.canSkipBeforeUnloadCheck {
			Task { @MainActor [weak self] in
				guard let self, await self.webDelegate.confirmBeforeUnload() else { return }
				self.completePromote(to: space, url: url, canTransfer: false)
			}
			return
		}
		completePromote(to: space, url: url, canTransfer: canTransfer)
	}

	private func closeActivePopover() {
		guard let current = activePopover else { return }
		activePopover = nil
		current.popover.close()
	}

	private func completePromote(to space: Space, url: URL, canTransfer: Bool) {
		closeActivePopover()
		addressBarLabel.bindTranslation(to: nil)
		dismissCommandPalette(restoreFocus: false)
		findBar.dismiss()
		observations.removeAll()
		detachDelegateOnce(closing: !canTransfer)
		if canTransfer {
			webView.removeFromSuperview()
		}
		let handoff = WebViewHandoff(webView: canTransfer ? webView : nil, url: url, title: webView.title, sourceProfileID: profileID, targetSpaceID: space.id)
		close()
		onPromote?(handoff)
	}

	private func toggleExtensionsPopover() {
		if activePopover?.kind == .extensions, activePopover?.popover.isShown == true {
			closeActivePopover(); return
		}
		guard let extensionManager = webDelegate.runtime.extensionManager else { return }
		closeActivePopover()
		let dismissThen: (@escaping @MainActor () -> Void) -> Void = { [weak self] action in
			self?.closeActivePopover()
			Task { @MainActor in action() }
		}
		let content = ExtensionsGridSection(
			extensionManager: extensionManager, profileID: profileID, activeTabID: tabID, dismissThen: dismissThen,
			onTrigger: { [weak self] extID in
				guard let self else { return }
				extensionManager.triggerAction(for: extID, profileID: profileID, activeTabID: tabID, relativeTo: extensionsButton)
			}
		)
		.padding(12)
		.frame(width: SiteControlsPopoverView.popoverWidth)
		.fixedSize(horizontal: false, vertical: true)
		let buttonRect = addressPill.convert(extensionsButton.bounds, from: extensionsButton)
		activePopover = (NSPopover.showSwiftUI(
			content, width: SiteControlsPopoverView.popoverWidth,
			relativeTo: NSRect(x: buttonRect.minX, y: 0, width: buttonRect.width, height: addressPill.bounds.height),
			of: addressPill, delegate: self
		), .extensions)
	}

	private func toggleTranslationPopover() {
		if activePopover?.kind == .translation, activePopover?.popover.isShown == true {
			closeActivePopover(); return
		}
		let controller = webView.translation
		guard controller.state.isVisibleInAddressBar else { return }
		closeActivePopover()
		let popover = NSPopover.showTranslationPopover(controller: controller, relativeTo: addressBarLabel.statusAnchorView, in: addressPill, delegate: self)
		activePopover = (popover, .translation)
	}

	func popoverDidClose(_ notification: Notification) {
		if let current = activePopover, (notification.object as? NSPopover) === current.popover {
			activePopover = nil
		}
	}

	private func presentCommandBar() {
		guard let window else { return }
		closeActivePopover()
		commandPalette.present(
			mode: .openLocation, relativeTo: window, anchorView: viewportView, store: store, profileID: profileID,
			activeURLString: activePageURL?.absoluteString, activeTitle: webView.title?.nonEmptyTrimmed, includeOpenTabs: false
		)
	}

	override func navigatePaletteURL(_ url: URL, openInNewTab _: Bool) {
		if activePageURL == nil {
			addressBarLabel.setHost(URLResolver.displayHost(for: url.absoluteString))
		}
		webView.loadNavigableURL(url)
	}

	override func openExternalAppURL(_ url: URL) {
		super.openExternalAppURL(url)
		if activePageURL == nil, !webView.isLoading {
			window?.performClose(nil)
		}
	}

	override func handlePaletteCancel() {
		if activePageURL == nil {
			window?.performClose(nil)
		}
	}

	func windowDidBecomeKey(_: Notification) {
		lastActiveAt = .now
		alignTopBarToTrafficLights()
		if needsInitialCommandBar {
			needsInitialCommandBar = false; presentCommandBar()
		}
	}

	override func windowWillClose(_ notification: Notification) {
		closeActivePopover()
		spacesObservation?.cancel(); spacesObservation = nil
		extensionsObservation?.cancel(); extensionsObservation = nil
		addressBarLabel.bindTranslation(to: nil)
		super.windowWillClose(notification)
	}

	override func cancelOperation(_ sender: Any?) {
		if isCommandPaletteVisible {
			cancelCommandPalette()
		} else if findBar.isVisible {
			findBar.dismiss()
		} else {
			window?.performClose(sender)
		}
	}

	override func handlePageAction(_ action: PageAction, sender: Any?) {
		switch action {
			case .focusAddress: presentCommandBar()
			case .expandToTab: if let space = targetSpace {
					promote(to: space)
				}
			default: super.handlePageAction(action, sender: sender)
		}
	}

	override func validatePageAction(_ action: PageAction) -> Bool {
		switch action {
			case .focusAddress, .expandToTab: true
			default: super.validatePageAction(action)
		}
	}
}
