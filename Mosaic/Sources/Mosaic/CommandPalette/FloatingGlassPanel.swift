import AppKit
import SnapKit
import SwiftUI

@MainActor
final class FloatingGlassPanel: NSView, NSTextFieldDelegate {
	static let panelWidth: CGFloat = 660
	static let headerHeight: CGFloat = 56

	var onTextChanged: ((String) -> Void)?
	var onKeyCommand: ((Selector, _ forceNewTab: Bool) -> Bool)?
	var onDismiss: ((_ restoreFocus: Bool) -> Void)?

	var isVisible: Bool {
		superview != nil
	}

	var fieldText: String {
		textField.stringValue
	}

	var cardScreenFrame: NSRect {
		guard let window else { return .zero }
		layoutSubtreeIfNeeded()
		return window.convertToScreen(cardView.convert(cardView.bounds, to: nil))
	}

	private let cardView = NSView()
	private let modeIcon = NSImageView()
	private let textField = NSTextField()
	private weak var anchorView: NSView?
	private weak var swallowView: NSView?
	private weak var previousFirstResponder: NSResponder?
	private var heightConstraint: Constraint?
	private var mouseMonitor: Any?

	init(body: some View) {
		super.init(frame: .zero)
		let bodyHost = NSHostingView(rootView: body)
		bodyHost.sizingOptions = []
		configure(bodyHost: bodyHost)
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	isolated deinit { removeMouseMonitor() }

	override var mouseDownCanMoveWindow: Bool {
		false
	}

	override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
		true
	}

	override func cancelOperation(_: Any?) {
		_ = onKeyCommand?(#selector(NSResponder.cancelOperation(_:)), false)
	}

	override func mouseDown(with _: NSEvent) {
		onDismiss?(true)
	}

	override func rightMouseDown(with _: NSEvent) {
		onDismiss?(true)
	}

	override func otherMouseDown(with _: NSEvent) {
		onDismiss?(true)
	}

	override func scrollWheel(with _: NSEvent) {}

	override func layout() {
		super.layout()
		cardView.updateRoundedShadowPath(radius: 18)
	}

	override func hitTest(_ point: NSPoint) -> NSView? {
		guard frame.contains(point) else { return nil }
		if let hit = cardView.hitTest(convert(point, from: superview)) {
			return hit
		}
		return isPointInWebsite(point) ? self : nil
	}

	override func performKeyEquivalent(with event: NSEvent) -> Bool {
		if event.shortcutModifiers == .command, event.shortcutKey == "w" {
			cancelOperation(nil)
			return true
		}
		return super.performKeyEquivalent(with: event)
	}

	private func configure(bodyHost: NSView) {
		cardView.applyDropShadow(alpha: 0.28, radius: 22, offset: NSSize(width: 0, height: -8))
		let glassView = NSGlassEffectView()
		glassView.cornerRadius = 18
		glassView.effectIsInteractive = true
		cardView.addSubview(glassView)
		glassView.pinEdges(to: cardView)
		addSubview(cardView)

		let content = NonDraggableView()
		glassView.contentView = content

		modeIcon.imageScaling = .scaleProportionallyDown
		modeIcon.styleRounded(radius: 4, clips: true)
		textField.isBordered = false
		textField.drawsBackground = false
		textField.focusRingType = .none
		textField.configureLabel(size: 17, weight: .regular, color: .labelColor, lineBreak: .byTruncatingMiddle, compressible: true)
		textField.delegate = self

		let divider = NSView.makeSeparator()
		content.addSubviews(modeIcon, textField, divider, bodyHost)
		modeIcon.snp.makeConstraints {
			$0.leading.equalToSuperview().offset(20)
			$0.centerY.equalTo(content.snp.top).offset(Self.headerHeight / 2)
			$0.size.equalTo(18)
		}
		textField.snp.makeConstraints {
			$0.leading.equalTo(modeIcon.snp.trailing).offset(14)
			$0.trailing.equalToSuperview().inset(18)
			$0.centerY.equalTo(modeIcon)
		}
		divider.snp.makeConstraints {
			$0.leading.trailing.equalToSuperview().inset(14)
			$0.top.equalToSuperview().offset(Self.headerHeight)
			$0.height.equalTo(0.5)
		}
		bodyHost.snp.makeConstraints {
			$0.leading.trailing.equalToSuperview().inset(10)
			$0.top.equalTo(divider.snp.bottom).offset(8)
			$0.bottom.equalToSuperview().inset(10)
		}
	}

	func setHeader(placeholder: String, text: String) {
		textField.placeholderString = placeholder
		textField.stringValue = text
	}

	func setFieldText(_ text: String, moveCaretToEnd: Bool = false) {
		textField.stringValue = text
		if moveCaretToEnd, let editor = textField.currentEditor() {
			editor.selectedRange = NSRange(location: text.utf16.count, length: 0)
		}
	}

	func setHeaderImage(_ image: NSImage) {
		modeIcon.symbolConfiguration = nil
		modeIcon.contentTintColor = nil
		modeIcon.image = image
	}

	func setHeaderSymbol(_ name: String, tint: NSColor) {
		modeIcon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
		modeIcon.contentTintColor = tint
		modeIcon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
	}

	func present(relativeTo parent: NSWindow, anchorView: NSView?, swallowView: NSView? = nil, height: CGFloat, selectAll: Bool) {
		guard let contentView = parent.contentView else { return }
		if !isVisible {
			previousFirstResponder = Self.restorableResponder(from: parent.firstResponder)
		}

		self.anchorView = anchorView?.window === parent ? anchorView : nil
		self.swallowView = swallowView?.window === parent ? swallowView : nil
		if superview !== contentView {
			removeFromSuperview()
			contentView.addSubview(self)
			pinEdges(to: contentView)
		} else {
			contentView.addSubview(self, positioned: .above, relativeTo: nil)
		}

		let anchor = self.anchorView ?? contentView
		cardView.snp.remakeConstraints {
			$0.centerX.equalTo(anchor).priority(490)
			$0.leading.greaterThanOrEqualToSuperview().offset(16)
			$0.trailing.lessThanOrEqualToSuperview().inset(16)
			$0.width.lessThanOrEqualTo(Self.panelWidth)
			$0.width.greaterThanOrEqualTo(360).priority(480)
			$0.width.equalTo(anchor).offset(-40).priority(450)
			$0.top.equalTo(anchor.snp.centerY).offset(-round(height / 2)).priority(450)
			$0.top.greaterThanOrEqualToSuperview().offset(20)
			$0.bottom.lessThanOrEqualToSuperview().inset(16)
			heightConstraint = $0.height.equalTo(height).priority(490).constraint
		}
		contentView.layoutSubtreeIfNeeded()

		installMouseMonitor()
		parent.focus(textField)
		if selectAll {
			textField.currentEditor()?.selectAll(nil)
		}
	}

	func focusField() {
		window?.focus(textField)
	}

	func dismiss(restoreFocus: Bool = true) {
		guard isVisible else { return }
		removeMouseMonitor()
		let hostWindow = window
		let target = previousFirstResponder
		previousFirstResponder = nil
		removeFromSuperview()
		if restoreFocus, let hostWindow {
			if let view = target as? NSView {
				hostWindow.focus(view)
			} else if let target {
				hostWindow.makeFirstResponder(target)
			}
		}
	}

	func layout(height: CGFloat) {
		heightConstraint?.update(offset: height)
		layoutSubtreeIfNeeded()
	}

	func controlTextDidChange(_: Notification) {
		onTextChanged?(textField.stringValue)
	}

	func control(_: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
		onKeyCommand?(commandSelector, NSEvent.modifierFlags.contains(.command)) ?? false
	}

	private func isPointInWebsite(_ pointInSuperview: NSPoint) -> Bool {
		let target = (swallowView?.window === window ? swallowView : nil) ?? (anchorView?.window === window ? anchorView : nil)
		guard let target else { return true }
		guard let superview else { return false }
		for sibling in superview.subviews.reversed() where sibling !== self {
			if let hit = sibling.hitTest(pointInSuperview) {
				return hit.isDescendant(of: target)
			}
		}
		return false
	}

	private func installMouseMonitor() {
		guard mouseMonitor == nil else { return }
		mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
			guard let self, let window = self.window, event.window === window,
			      let contentView = window.contentView else { return event }
			if self.hitTest(contentView.convert(event.locationInWindow, from: nil)) == nil {
				self.onDismiss?(false)
			}
			return event
		}
	}

	private func removeMouseMonitor() {
		if let mouseMonitor {
			NSEvent.removeMonitor(mouseMonitor); self.mouseMonitor = nil
		}
	}

	private static func restorableResponder(from responder: NSResponder?) -> NSResponder? {
		if let textView = responder as? NSTextView, textView.isFieldEditor, let delegate = textView.delegate as? NSResponder {
			return delegate
		}
		return responder
	}
}

@MainActor
private final class NonDraggableView: NSView {
	override var mouseDownCanMoveWindow: Bool {
		false
	}
}
