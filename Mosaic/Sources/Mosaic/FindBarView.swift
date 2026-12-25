import AppKit
import WebKit
import WebKitSPI
import SnapKit

@MainActor
final class FindBarView: NSView, NSTextFieldDelegate {
	private let textField = NSTextField()
	private let statusLabel = NSTextField(labelWithString: "No match")
	private let caseButton = NSButton()
	private enum SearchState {
		case idle
		case pending(backwards: Bool)
		case active(UInt)
	}

	private weak var targetWebView: MosaicWebView?
	private var isCaseSensitive = false
	private var searchState: SearchState = .idle
	private var searchGeneration: UInt = 0
	private let visibilityAnimation = LayerAnimationSession()

	private(set) var isVisible = false

	var canFind: Bool {
		targetWebView.map { !$0.isClosedPage && $0.pageError == nil } ?? false
	}

	var hasActiveSearch: Bool {
		isVisible && canFind && !textField.stringValue.isEmpty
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
			guard let self else { return }
			self.isCaseSensitive.toggle()
			self.updateCaseButtonStyle()
			self.find()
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
		guard canFind else { return }
		if !isVisible {
			setVisible(true)
		}
		if case .idle = searchState, hasActiveSearch {
			find()
		}
		window?.focus(textField)
		textField.currentEditor()?.selectAll(nil)
	}

	func retarget(_ webView: MosaicWebView?) {
		endFind()
		targetWebView = webView
		if !canFind {
			dismiss()
		} else if hasActiveSearch {
			find()
		}
	}

	func findNext() {
		hasActiveSearch ? find() : present()
	}

	func findPrevious() {
		hasActiveSearch ? find(backwards: true) : present()
	}

	@discardableResult
	func dismiss() -> Bool {
		guard isVisible else { return false }
		endFind()
		setVisible(false)
		if let firstResponder = window?.firstResponder as? NSView, firstResponder.isDescendant(of: self) {
			if !canFind || window?.focus(targetWebView) != true {
				window?.makeFirstResponder(nil)
			}
		}
		return true
	}

	private func setVisible(_ visible: Bool) {
		isVisible = visible
		animateSlideFade(visible: visible, offsetY: (8, 6), session: visibilityAnimation, keyPrefix: "findBar")
	}

	func invalidateSearch() {
		guard case .active = searchState else { return }
		searchState = .idle
		statusLabel.isHidden = true
	}

	func resumePendingSearch() {
		guard case let .pending(backwards) = searchState else { return }
		find(backwards: backwards)
	}

	private func endFind() {
		if case .active = searchState, let webView = targetWebView, webView.isInteractivePage {
			webView.hideFindUI()
		}
		searchState = .idle
		statusLabel.isHidden = true
	}

	private func updateCaseButtonStyle() {
		caseButton.contentTintColor = isCaseSensitive ? .controlAccentColor : .secondaryLabelColor
		caseButton.layer?.backgroundColor = (isCaseSensitive ? NSColor.controlAccentColor.withAlphaComponent(0.16) : .clear).cgColor
	}

	private func find(backwards: Bool = false) {
		guard hasActiveSearch, let webView = targetWebView else {
			endFind()
			return
		}
		guard webView.isInteractivePage, webView.hasCommittedNavigation else {
			searchState = .pending(backwards: backwards)
			statusLabel.isHidden = true
			return
		}
		let config = WKFindConfiguration()
		config.backwards = backwards
		config.caseSensitive = isCaseSensitive
		config.wraps = true
		searchGeneration &+= 1
		let generation = searchGeneration
		searchState = .active(generation)
		webView.find(textField.stringValue, configuration: config) { [weak self] result in
			guard let self, case .active(generation) = self.searchState else { return }
			self.statusLabel.isHidden = result.matchFound
		}
	}

	func controlTextDidChange(_: Notification) {
		find()
	}

	func control(_: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
		if commandSelector == #selector(NSResponder.insertNewline(_:)) {
			find(backwards: NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
			return true
		}
		if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
			dismiss()
			return true
		}
		return false
	}
}
