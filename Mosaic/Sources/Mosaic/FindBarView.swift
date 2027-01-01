import AppKit
import WebKit
import WebKitSPI
import SnapKit
import Observation
import SwiftNavigation

@MainActor
@Observable
final class PageFindController {
	private enum SearchState {
		case idle
		case pending(backwards: Bool)
		case active(UInt)
	}

	@ObservationIgnored weak var webView: MosaicWebView?
	@ObservationIgnored private var searchState: SearchState = .idle
	@ObservationIgnored private var searchGeneration: UInt = 0

	private(set) var isVisible = false
	private(set) var query = ""
	private(set) var isCaseSensitive = false
	private(set) var showsNoMatch = false

	var canFind: Bool {
		webView.map { !$0.isClosedPage && $0.pageError == nil } ?? false
	}

	var hasActiveSearch: Bool {
		isVisible && canFind && !query.isEmpty
	}

	func present() {
		guard canFind else { return }
		isVisible = true
		if case .idle = searchState, hasActiveSearch {
			find()
		}
	}

	@discardableResult
	func dismiss() -> Bool {
		guard isVisible else { return false }
		isVisible = false
		endFind()
		return true
	}

	func setQuery(_ newQuery: String) {
		query = newQuery
		find()
	}

	func syncCommittedQuery(_ committed: String) {
		guard query != committed else { return }
		query = committed
		invalidateSearch()
	}

	func toggleCaseSensitive() {
		isCaseSensitive.toggle()
		find()
	}

	func find(backwards: Bool = false) {
		guard hasActiveSearch, let webView else {
			endFind()
			return
		}
		guard webView.isInteractivePage, webView.hasCommittedNavigation else {
			searchState = .pending(backwards: backwards)
			showsNoMatch = false
			return
		}
		let config = WKFindConfiguration()
		config.backwards = backwards
		config.caseSensitive = isCaseSensitive
		config.wraps = true
		searchGeneration &+= 1
		let generation = searchGeneration
		searchState = .active(generation)
		webView.find(query, configuration: config) { [weak self] result in
			guard let self, case .active(generation) = self.searchState else { return }
			self.showsNoMatch = !result.matchFound
		}
	}

	func invalidateSearch() {
		guard case .active = searchState else { return }
		searchState = .idle
		showsNoMatch = false
	}

	func resumePendingSearch() {
		guard case let .pending(backwards) = searchState else { return }
		find(backwards: backwards)
	}

	private func endFind() {
		if case .active = searchState, let webView, webView.isInteractivePage {
			webView.hideFindUI()
		}
		searchState = .idle
		showsNoMatch = false
	}
}

@MainActor
final class FindBarView: NSView, NSTextFieldDelegate {
	private let textField = NSTextField()
	private let statusLabel = NSTextField(labelWithString: "No match")
	private let caseButton = NSButton()
	private weak var controller: PageFindController?
	private var observation: ObserveToken?
	private let visibilityAnimation = LayerAnimationSession()

	private(set) var isVisible = false

	var canFind: Bool {
		controller?.canFind ?? false
	}

	var hasActiveSearch: Bool {
		controller?.hasActiveSearch ?? false
	}

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		isHidden = true
		applyDropShadow(alpha: 0.28, radius: 12, offset: NSSize(width: 0, height: -4))
		let glass = NSGlassEffectView()
		glass.cornerRadius = 11
		glass.effectIsInteractive = true
		addSubview(glass)
		glass.pinEdges(to: self)

		let searchIcon = NSImageView()
		searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Find")
		searchIcon.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
		searchIcon.contentTintColor = .secondaryLabelColor
		searchIcon.snp.makeConstraints { $0.width.equalTo(14) }

		textField.isBordered = false
		textField.drawsBackground = false
		textField.focusRingType = .none
		textField.font = .systemFont(ofSize: 12.5)
		textField.placeholderString = "Find in page…"
		textField.delegate = self

		statusLabel.configureLabel(size: 10.5, weight: .medium, color: .systemRed)
		statusLabel.isHidden = true
		statusLabel.setContentHuggingPriority(.required, for: .horizontal)

		caseButton.title = "Aa"
		caseButton.font = .systemFont(ofSize: 11, weight: .semibold)
		caseButton.isBordered = false
		caseButton.styleRounded(radius: 5, continuous: false)
		caseButton.toolTip = "Match Case"
		caseButton.snp.makeConstraints { $0.width.equalTo(24); $0.height.equalTo(22) }
		caseButton.onAction { [weak self] in
			self?.controller?.toggleCaseSensitive()
		}
		updateCaseButtonStyle()

		func navBtn(_ symbol: String, _ tip: String, _ action: @escaping @MainActor () -> Void) -> NSButton {
			let b = NSButton()
			b.configureIcon(symbol: symbol, pointSize: 10.5, weight: .semibold, tint: .secondaryLabelColor, tooltip: tip, size: 22, onAction: action)
			return b
		}
		let stack = NSStackView.make(.horizontal, spacing: 4, views: [
			searchIcon, textField, statusLabel, caseButton,
			navBtn("chevron.up", "Previous Match (⇧⌘G)") { [weak self] in self?.findPrevious() },
			navBtn("chevron.down", "Next Match (⌘G)") { [weak self] in self?.findNext() },
			navBtn("xmark", "Close Find Bar (Esc)") { [weak self] in self?.dismiss() },
		])
		stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 8)
		glass.contentView = stack
		snp.makeConstraints { $0.height.equalTo(36); $0.width.equalTo(336) }
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func hitTest(_ point: NSPoint) -> NSView? {
		isVisible ? super.hitTest(point) : nil
	}

	override func viewWillMove(toWindow newWindow: NSWindow?) {
		super.viewWillMove(toWindow: newWindow)
		if newWindow == nil, !isVisible {
			visibilityAnimation.finishPending()
		}
	}

	override func layout() {
		super.layout()
		updateRoundedShadowPath(radius: 11)
	}

	override func viewDidChangeEffectiveAppearance() {
		super.viewDidChangeEffectiveAppearance()
		updateCaseButtonStyle()
	}

	func present() {
		guard let controller, controller.canFind else { return }
		controller.present()
		sync(animated: true)
		window?.focus(textField)
		textField.currentEditor()?.selectAll(nil)
	}

	func retarget(_ webView: MosaicWebView?) {
		let next = webView?.find
		if controller === next, (next == nil) == (observation == nil) {
			return
		}
		let previous = controller
		controller = nil
		observation?.cancel()
		observation = nil
		if let firstResponder = window?.firstResponder as? NSView, firstResponder.isDescendant(of: self) {
			window?.makeFirstResponder(nil)
		}
		previous?.syncCommittedQuery(textField.stringValue)

		controller = next
		guard let next else {
			sync(animated: false)
			return
		}
		var isInitial = true
		observation = observe { [weak self, weak next] in
			guard let self, let next, self.controller === next else { return }
			self.sync(animated: !isInitial)
			isInitial = false
		}
	}

	func findNext() {
		hasActiveSearch ? controller?.find() : present()
	}

	func findPrevious() {
		hasActiveSearch ? controller?.find(backwards: true) : present()
	}

	@discardableResult
	func dismiss(animated: Bool = true) -> Bool {
		let dismissed = controller?.dismiss() == true
		guard dismissed || isVisible else { return false }
		sync(animated: animated)
		return true
	}

	private func sync(animated: Bool) {
		let visible = controller?.isVisible ?? false
		let query = controller?.query ?? ""
		if textField.stringValue != query {
			textField.stringValue = query
		}
		statusLabel.isHidden = !(controller?.showsNoMatch ?? false)
		updateCaseButtonStyle()
		if !visible, let firstResponder = window?.firstResponder as? NSView, firstResponder.isDescendant(of: self) {
			if !canFind || window?.focus(controller?.webView) != true {
				window?.makeFirstResponder(nil)
			}
		}
		if isVisible != visible || !animated {
			isVisible = visible
			animateSlideFade(visible: visible, offsetY: (8, 6), animated: animated, session: visibilityAnimation, keyPrefix: "findBar")
		}
	}

	private func updateCaseButtonStyle() {
		let isCaseSensitive = controller?.isCaseSensitive ?? false
		caseButton.contentTintColor = isCaseSensitive ? .controlAccentColor : .secondaryLabelColor
		caseButton.layer?.backgroundColor = (isCaseSensitive ? NSColor.controlAccentColor.withAlphaComponent(0.16) : .clear).cgColor
	}

	func controlTextDidChange(_: Notification) {
		controller?.setQuery(textField.stringValue)
	}

	func control(_: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
		if commandSelector == #selector(NSResponder.insertNewline(_:)) {
			controller?.find(backwards: NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
			return true
		}
		if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
			dismiss()
			return true
		}
		return false
	}
}
