import AppKit
import SnapKit
import SwiftUI

extension BrowserStore {
	var sidebarAgentIndicatorLabel: String? {
		guard !isPrivate, !agentTabs.isEmpty else { return nil }
		var names: [String] = []
		for tab in agentTabs {
			if let name = agentActivities[tab.id]?.agentName, !names.contains(name) {
				names.append(name)
			}
		}
		if names.count == 1 {
			return names[0]
		}
		if names.count > 1 {
			return "\(names.count) agents"
		}
		return "Agent"
	}
}

struct AgentGlyph: View {
	var size: CGFloat = 16

	var body: some View {
		ZStack {
			Circle().strokeBorder(lineWidth: size * 0.095)
			HStack(spacing: size * 0.14) {
				Capsule().frame(width: size * 0.105, height: size * 0.27)
				Capsule().frame(width: size * 0.105, height: size * 0.27)
			}
		}
		.frame(width: size, height: size)
	}
}

struct SidebarAgentIndicatorPill: View {
	let label: String
	let palette: SpacePalette
	let isActive: Bool
	let onTap: () -> Void

	@State private var isHovered = false

	var body: some View {
		let primary = Color(nsColor: palette.primaryText)
		let fill = isActive ? palette.selectedFill : (isHovered ? palette.pillHoverFill : palette.pillFill)
		let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
		Button(action: onTap) {
			HStack(spacing: 10) {
				AgentGlyph(size: 16).foregroundStyle(primary.opacity(isActive ? 0.92 : 0.78))
				Text(label).font(.system(size: 13.5, weight: .medium)).foregroundStyle(primary.opacity(isActive ? 0.96 : 0.86)).lineLimit(1)
				Spacer(minLength: 0)
			}
			.padding(.horizontal, 11).frame(height: 37)
			.background(shape.fill(Color(nsColor: fill)).stroke(primary.opacity(isActive || isHovered ? 0.18 : 0.11), lineWidth: 0.5))
			.contentShape(shape)
		}
		.buttonStyle(.plain)
		.onHover { isHovered = $0 }
	}
}

struct SidebarAgentPopoverView: View {
	static let maxHeight: CGFloat = 320

	let store: BrowserStore
	let onSelectTab: (UUID) -> Void
	let onCloseTab: (UUID) -> Void

	var body: some View {
		let palette = store.activeSpace.palette
		TimelineView(.periodic(from: .now, by: 5)) { context in
			let now = context.date
			let _ = FaviconCache.shared.revision
			let tabs = store.agentTabs
			let atWork = tabs.filter { store.agentActivities[$0.id]?.isAtWork(at: now) == true }.sorted { tabSortDate($0) > tabSortDate($1) }
			let atWorkIDs = Set(atWork.map(\.id))
			let earlier = tabs.filter { !atWorkIDs.contains($0.id) }.sorted { tabSortDate($0) > tabSortDate($1) }
			let content = VStack(alignment: .leading, spacing: 12) {
				if !atWork.isEmpty {
					section("At Work", tabs: atWork, isAtWork: true, palette: palette, now: now)
				}
				if !earlier.isEmpty {
					section("Earlier", tabs: earlier, isAtWork: false, palette: palette, now: now)
				}
			}
			.padding(10)
			.frame(maxWidth: .infinity, alignment: .leading)

			ViewThatFits(in: .vertical) {
				content
				ScrollView(.vertical) { content }
					.frame(height: Self.maxHeight)
					.scrollBounceBehavior(.basedOnSize)
			}
		}
		.frame(maxWidth: .infinity, alignment: .topLeading)
		.glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16))
	}

	private func section(_ title: String, tabs: [TabRecord], isAtWork: Bool, palette: SpacePalette, now: Date) -> some View {
		VStack(alignment: .leading, spacing: 4) {
			Text(title)
				.font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Color(nsColor: palette.secondaryText))
				.padding(.leading, 8).padding(.bottom, 1)
			VStack(spacing: 2) {
				ForEach(tabs) { tab in
					AgentTabPopoverRow(
						tab: tab, subtitle: rowSubtitle(for: tab, isAtWork: isAtWork, now: now),
						isAtWork: isAtWork, isSelected: store.activeTabID == tab.id, palette: palette,
						onSelect: { onSelectTab(tab.id) }, onClose: { onCloseTab(tab.id) }
					)
				}
			}
		}
	}

	private func tabSortDate(_ tab: TabRecord) -> Date {
		max(store.agentActivities[tab.id]?.updatedAt ?? .distantPast, max(tab.lastActiveAt, tab.createdAt))
	}

	private func rowSubtitle(for tab: TabRecord, isAtWork: Bool, now: Date) -> String {
		if isAtWork, let status = store.agentActivities[tab.id]?.status {
			return status
		}
		let elapsed = max(0, Int(now.timeIntervalSince(tabSortDate(tab))))
		if elapsed < 45 {
			return "Just now"
		}
		if elapsed < 3600 {
			return "\(elapsed / 60)m ago"
		}
		if elapsed < 86400 {
			return "\(elapsed / 3600)h ago"
		}
		return "\(elapsed / 86400)d ago"
	}
}

private struct AgentTabPopoverRow: View {
	let tab: TabRecord
	let subtitle: String
	let isAtWork: Bool
	let isSelected: Bool
	let palette: SpacePalette
	let onSelect: () -> Void
	let onClose: () -> Void

	@State private var isHovered = false
	@State private var isCloseHovered = false

	var body: some View {
		let primary = Color(nsColor: palette.primaryText)
		let secondary = Color(nsColor: palette.secondaryText)
		let favicon = FaviconCache.shared.cachedImage(for: tab, isPrivate: false)
		let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

		HStack(spacing: 10) {
			ZStack {
				RoundedRectangle(cornerRadius: 6, style: .continuous).fill(primary.opacity(0.09))
				if let favicon {
					Image(nsImage: favicon).resizable().interpolation(.high)
						.frame(width: 15, height: 15).clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
				} else {
					Text(monogram).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(secondary)
				}
			}
			.frame(width: 24, height: 24)

			VStack(alignment: .leading, spacing: 2) {
				Text(tab.displayTitle).font(.system(size: 13, weight: .medium)).foregroundStyle(primary).lineLimit(1)
				Text(subtitle).font(.system(size: 11.5)).foregroundStyle(secondary).lineLimit(1)
			}

			Spacer(minLength: 4)

			Group {
				if isHovered {
					Button(action: onClose) {
						Image(systemName: "xmark")
							.font(.system(size: 9.5, weight: .semibold))
							.foregroundStyle(primary.opacity(isCloseHovered ? 0.95 : 0.65))
							.frame(width: 22, height: 22)
							.background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isCloseHovered ? primary.opacity(0.14) : .clear))
							.contentShape(Rectangle())
					}
					.buttonStyle(.plain)
					.onHover { isCloseHovered = $0 }
					.help("Close Agent Tab")
				} else if isAtWork {
					AgentGlyph(size: 15).foregroundStyle(primary.opacity(0.75))
				}
			}
			.frame(width: 22, height: 22)
		}
		.padding(.horizontal, 8).padding(.vertical, 7)
		.background(shape.fill(isSelected ? Color(nsColor: palette.selectedFill) : (isHovered ? Color(nsColor: palette.hoverFill) : .clear)))
		.contentShape(shape)
		.onTapGesture(perform: onSelect)
		.onHover { isHovered = $0 }
	}

	private var monogram: String {
		URLResolver.monogram(for: tab.url, title: tab.displayTitle) ?? "·"
	}
}

@MainActor
final class SidebarAgentPopoverOverlay: NSView {
	private var hostingView: NSHostingView<SidebarAgentPopoverView>?
	private var eventMonitor: Any?
	private let visibilityAnimation = LayerAnimationSession()
	private weak var anchorView: NSView?

	private(set) var isVisible = false
	var onVisibilityChanged: ((Bool) -> Void)?

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		wantsLayer = true
		isHidden = true
		applyDropShadow(alpha: 0.32, radius: 14, offset: NSSize(width: 0, height: -5))
		snp.makeConstraints { $0.height.lessThanOrEqualTo(SidebarAgentPopoverView.maxHeight) }
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override var mouseDownCanMoveWindow: Bool {
		false
	}

	override func mouseDown(with _: NSEvent) {}

	override func viewWillMove(toWindow newWindow: NSWindow?) {
		super.viewWillMove(toWindow: newWindow)
		if newWindow == nil {
			dismiss(animated: false)
		}
	}

	override func layout() {
		super.layout()
		updateRoundedShadowPath(radius: 16)
	}

	func present(content: SidebarAgentPopoverView, anchorView: NSView) {
		self.anchorView = anchorView
		hostingView?.removeFromSuperview()
		let hosting = NSHostingView(rootView: content)
		hosting.sizingOptions = .intrinsicContentSize
		hosting.setContentHuggingPriority(.defaultHigh, for: .vertical)
		hosting.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
		addSubview(hosting)
		hosting.pinEdges(to: self)
		hostingView = hosting

		let wasVisible = isVisible
		isVisible = true
		animateSlideFade(
			visible: true,
			offsetY: (-8, -6),
			durations: (0.16, 0.20, 0.11),
			session: visibilityAnimation,
			keyPrefix: "agentPopover"
		)
		layoutSubtreeIfNeeded()
		installEventMonitor()
		if !wasVisible {
			onVisibilityChanged?(true)
		}
	}

	func dismiss(animated: Bool = true) {
		removeEventMonitor()
		guard isVisible || !isHidden else { return }
		let wasVisible = isVisible
		isVisible = false
		if wasVisible {
			onVisibilityChanged?(false)
		}
		animateSlideFade(
			visible: false,
			offsetY: (-8, -6),
			durations: (0.16, 0.20, 0.11),
			animated: animated,
			session: visibilityAnimation,
			keyPrefix: "agentPopover"
		) { [weak self] in
			self?.hostingView?.removeFromSuperview()
			self?.hostingView = nil
		}
	}

	private func installEventMonitor() {
		removeEventMonitor()
		eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
			guard let self, self.isVisible else { return event }
			if event.type == .keyDown {
				if event.keyCode == 53 {
					self.dismiss(); return nil
				}
				return event
			}
			if event.window === self.window {
				let inPopover = self.bounds.contains(self.convert(event.locationInWindow, from: nil))
				let inAnchor = self.anchorView.map { $0.bounds.contains($0.convert(event.locationInWindow, from: nil)) } ?? false
				if inPopover || inAnchor {
					return event
				}
			}
			self.dismiss()
			return event
		}
	}

	private func removeEventMonitor() {
		if let monitor = eventMonitor {
			NSEvent.removeMonitor(monitor); eventMonitor = nil
		}
	}
}
