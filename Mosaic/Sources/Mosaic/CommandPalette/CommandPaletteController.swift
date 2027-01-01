import AppKit
import SwiftUI
import Foundation
import Observation
import IdentifiedCollections

enum CommandBarMode: Equatable, Hashable, Sendable {
	case openLocation, newTab, command, history

	var placeholder: String {
		switch self {
			case .openLocation, .newTab: "Search or Enter URL..."
			case .command: "Run a command…"
			case .history: "Search history…"
		}
	}

	var rankerMode: RankerMode? {
		switch self {
			case .openLocation: .openLocation
			case .newTab: .newTab
			case .command: .command
			case .history: nil
		}
	}
}

@MainActor
@Observable
final class CommandPaletteModel {
	var isHistoryMode = false
	var items: IdentifiedArrayOf<PaletteItem> = []
	var selectedItemID: PaletteItem.ID?
	var selectedItem: PaletteItem? {
		selectedItemID.flatMap { items[id: $0] }
	}

	@ObservationIgnored var onSelectRow: ((PaletteItem) -> Void)?
}

@MainActor
final class CommandPaletteController {
	var onSelect: ((PaletteItemKind, _ openInNewTab: Bool) -> Void)?
	var onPreconnect: ((URL) -> Void)?
	var onCancel: (() -> Void)?
	var externalAppOpener: ExternalAppOpener = .live

	var isVisible: Bool {
		panel.isVisible
	}

	var panelFrame: NSRect {
		panel.cardScreenFrame
	}

	private(set) var activeMode: CommandBarMode = .openLocation
	var fieldText: String {
		panel.fieldText
	}

	let paletteModel = CommandPaletteModel()
	let historyModel = HistoryBrowserModel()
	private let panel: FloatingGlassPanel
	private let suggester: SearchSuggester

	private weak var store: BrowserStore?
	private var profileID: UUID?
	private var context = PaletteContext(mode: .openLocation, query: "", searchEngine: .google)
	private var userMovedSelection = false
	private var suggestTask: Task<Void, Never>?
	private var preconnectTask: Task<Void, Never>?
	private var preconnectedOrigin: URL?

	private static let rowHeight: CGFloat = 44
	private static let rowSpacing: CGFloat = 2
	private static let maxVisibleRows = 5
	static let defaultPanelHeight: CGFloat = FloatingGlassPanel.headerHeight
		+ 18
		+ CGFloat(maxVisibleRows) * rowHeight
		+ CGFloat(maxVisibleRows - 1) * rowSpacing

	init(suggester: SearchSuggester = SearchSuggester()) {
		self.suggester = suggester
		panel = FloatingGlassPanel(body: PalettePanelBodyView(paletteModel: paletteModel, historyModel: historyModel))
		paletteModel.onSelectRow = { [weak self] item in
			self?.paletteModel.selectedItemID = item.id
			self?.activateSelected(forceNewTab: NSEvent.modifierFlags.contains(.command))
		}
		historyModel.onOpenURLs = { [weak self] urls in
			self?.dismiss()
			for url in urls {
				self?.onSelect?(.openURL(url), true)
			}
		}
		historyModel.onQueryRewrite = { [weak self] updated in
			self?.panel.setFieldText(updated, moveCaretToEnd: true)
			self?.handleUserEdit(updated)
		}
		historyModel.onHeightChanged = { [weak self] in
			if let self {
				self.panel.layout(height: self.historyModel.targetPanelHeight)
			}
		}
		historyModel.onSelectionChanged = { [weak self] in self?.schedulePreconnectForSelection() }
		historyModel.onDismiss = { [weak self] in self?.dismiss() }

		panel.onTextChanged = { [weak self] in self?.handleUserEdit($0) }
		panel.onKeyCommand = { [weak self] sel, forceNew in self?.handleKeyCommand(sel, forceNewTab: forceNew) ?? false }
		panel.onDismiss = { [weak self] in self?.dismiss(restoreFocus: $0) }
	}

	func present(
		mode: CommandBarMode, relativeTo parentWindow: NSWindow, anchorView: NSView? = nil, swallowView: NSView? = nil,
		store: BrowserStore? = nil, profileID: UUID? = nil,
		originTabID: UUID? = nil, activeURLString: String? = nil, activeTitle: String? = nil,
		liveTabIDs: Set<UUID> = [], includeOpenTabs: Bool = true
	) {
		var span = PerformanceMonitor.shared.beginMain("palette.open")
		defer { span.end() }
		cancelPendingTasks()
		self.store = store
		let resolvedProfileID = profileID ?? store?.activeProfile?.id
		self.profileID = resolvedProfileID
		let isPrivate = store?.isPrivate ?? true
		let allowHistory = includeOpenTabs && !isPrivate
		let effectiveMode: CommandBarMode = (mode == .history && !allowHistory) ? .openLocation : mode
		activeMode = effectiveMode
		preconnectedOrigin = nil
		userMovedSelection = false

		if effectiveMode == .history {
			configureHistoryMode()
			panel.present(relativeTo: parentWindow, anchorView: anchorView, swallowView: swallowView, height: historyModel.targetPanelHeight, selectAll: false)
			span.finish(minMs: 15, tally: true) { [
				"mode": "history",
				"tabs": 0,
				"visits": historyModel.visits.count,
			] }
			return
		}

		let originURL = activeURLString?.nonEmptyTrimmed ?? (includeOpenTabs ? store?.activeTab?.url.nonEmptyTrimmed : nil)
		let prefilled = effectiveMode == .openLocation && originURL != nil
		let profileTabs: [TabRecord] = if includeOpenTabs, let store {
			(resolvedProfileID.map { store.tabs(for: $0) } ?? store.tabs.elements).filter { $0.kind != .agent }
		} else {
			[]
		}
		let mostVisited = isPrivate ? [] : (store?.mostVisitedHistory(limit: 20, profileID: resolvedProfileID) ?? [])
		context = PaletteContext(
			mode: effectiveMode.rankerMode ?? .openLocation,
			query: "",
			searchEngine: store?.searchEngine(for: resolvedProfileID) ?? .google,
			now: store?.now ?? .now,
			isPrivate: isPrivate,
			allowHistory: allowHistory,
			includeReload: prefilled,
			originTabID: originTabID ?? (activeURLString == nil && includeOpenTabs ? store?.activeTabID : nil),
			originURL: originURL,
			originTitle: activeTitle?.nonEmptyTrimmed ?? (includeOpenTabs ? store?.activeTab?.displayTitle : nil),
			tabs: profileTabs,
			liveTabIDs: liveTabIDs,
			mostVisited: mostVisited,
			commands: effectiveMode == .command ? CommandRegistry.paletteCommands(isPrivate: isPrivate) : []
		)

		paletteModel.isHistoryMode = false
		panel.setHeader(placeholder: effectiveMode.placeholder, text: prefilled ? (originURL ?? "") : "")
		rerankAndUpdateUI(preserveSelection: false)
		panel.present(relativeTo: parentWindow, anchorView: anchorView, swallowView: swallowView, height: Self.defaultPanelHeight, selectAll: prefilled)
		span.finish(minMs: 15, tally: true) { [
			"mode": "\(effectiveMode)",
			"tabs": profileTabs.count,
			"most_visited": mostVisited.count,
		] }
	}

	func dismiss(restoreFocus: Bool = true) {
		cancelPendingTasks()
		panel.dismiss(restoreFocus: restoreFocus)
	}

	private func cancelPendingTasks() {
		suggestTask?.cancel(); suggestTask = nil
		preconnectTask?.cancel(); preconnectTask = nil
	}

	private func refreshQueryData() {
		if !context.isPrivate, !context.query.isEmpty,
		   let result = store?.paletteQueryData(for: context.query, limit: 40, profileID: profileID, includeSelection: context.mode != .command)
		{
			context.history = result.history
			context.previousSelection = result.selection
		} else {
			context.history = []
			context.previousSelection = nil
		}
	}

	private func rerankAndUpdateUI(preserveSelection: Bool) {
		let previousID = preserveSelection ? paletteModel.selectedItemID : nil
		let hasQuery = !context.query.isEmpty
		context.now = store?.now ?? .now
		let ranked = IdentifiedArray(uniqueElements: PaletteRanker.rank(context, limit: 8))
		paletteModel.items = ranked
		if preserveSelection, let previousID, let match = ranked[id: previousID] {
			paletteModel.selectedItemID = match.id
		} else if context.mode == .command || context.includeReload || hasQuery {
			paletteModel.selectedItemID = ranked.first?.id
		} else {
			paletteModel.selectedItemID = nil
		}
		updatePaletteHeaderIcon()
		schedulePreconnectForSelection()
	}

	private func configureHistoryMode() {
		paletteModel.isHistoryMode = true
		panel.setHeader(placeholder: CommandBarMode.history.placeholder, text: "")
		panel.setHeaderSymbol(CommandRegistry.showHistory.symbolName, tint: .secondaryLabelColor)
		historyModel.reset(store: store, profileID: profileID)
	}

	private func enterHistoryMode() {
		cancelPendingTasks()
		activeMode = .history
		paletteModel.items = []
		paletteModel.selectedItemID = nil
		userMovedSelection = false
		configureHistoryMode()
		panel.focusField()
	}

	private func updatePaletteHeaderIcon() {
		if !panel.fieldText.trimmed.isEmpty, let selected = paletteModel.selectedItem {
			if let host = selected.faviconHost, let favicon = FaviconCache.shared.cachedImage(for: host) {
				panel.setHeaderImage(favicon)
			} else {
				panel.setHeaderSymbol(selected.symbolName, tint: selected.symbolName == "globe" ? .labelColor : .secondaryLabelColor)
			}
		} else {
			panel.setHeaderSymbol(activeMode == .command ? "command" : "magnifyingglass", tint: .secondaryLabelColor)
		}
	}

	private func debounce(_ slot: inout Task<Void, Never>?, ms: Int, action: @escaping @MainActor () async -> Void) {
		slot?.cancel()
		slot = Task {
			try? await Task.sleep(for: .milliseconds(ms))
			guard !Task.isCancelled else { return }
			await action()
		}
	}

	private func scheduleSuggestions() {
		suggestTask?.cancel()
		let liveEnabled = store?.liveSearchSuggestions(for: profileID) ?? false
		let activeQuery = context.query
		guard SearchSuggester.shouldFetchSuggestions(for: activeQuery, isPrivate: context.isPrivate, isEnabled: liveEnabled) else { return }
		let (suggester, engine, priv) = (self.suggester, context.searchEngine, context.isPrivate)
		debounce(&suggestTask, ms: 120) { [weak self] in
			let fetched = await suggester.suggestions(for: activeQuery, engine: engine, isPrivate: priv, isEnabled: liveEnabled)
			guard !Task.isCancelled, let self, self.activeMode != .history, self.context.query == activeQuery, self.context.liveSuggestions != fetched else { return }
			self.context.liveSuggestions = fetched
			self.rerankAndUpdateUI(preserveSelection: self.userMovedSelection)
		}
	}

	private func schedulePreconnectForSelection() {
		preconnectTask?.cancel()
		guard !context.isPrivate else { return }
		let origin: URL? = activeMode == .history
			? historyModel.selectedVisit.flatMap { URL(string: $0.url)?.httpOriginURL }
			: paletteModel.selectedItem?.preconnectURL
		guard let origin, origin != preconnectedOrigin else { return }
		debounce(&preconnectTask, ms: 150) { [weak self] in
			self?.preconnectedOrigin = origin
			self?.onPreconnect?(origin)
		}
	}

	private func activateSelected(forceNewTab: Bool) {
		if activeMode == .history {
			historyModel.activateSelected(); return
		}
		guard let kind = paletteModel.selectedItem?.kind ?? PaletteRanker.literalAction(for: context.query, searchEngine: context.searchEngine) else {
			dismiss(); onCancel?(); return
		}
		if case let .command(cmd) = kind, cmd.id == CommandRegistry.showHistory.id, context.allowHistory {
			enterHistoryMode(); return
		}
		if !context.query.isEmpty, let targetKey = kind.targetKey(searchEngineID: context.searchEngine.id) {
			store?.recordPaletteSelection(query: context.query, targetKey: targetKey, profileID: profileID)
		}
		if case let .openURL(url) = kind {
			store?.recordTypedVisit(url: url, profileID: profileID)
		}
		dismiss()
		onSelect?(kind, forceNewTab || activeMode == .newTab)
	}

	private func handleUserEdit(_ rawText: String) {
		if activeMode == .history {
			historyModel.reload(rawQuery: rawText, preserveSelection: false)
			return
		}
		context.includeReload = false
		context.query = rawText.trimmed
		context.liveSuggestions = []
		context.externalAppTarget = URLResolver.externalSchemeURL(for: context.query)
			.flatMap { url in externalAppOpener.resolveAppName(url).map { (url, $0) } }
		userMovedSelection = false
		if context.externalAppTarget == nil {
			refreshQueryData()
		}
		rerankAndUpdateUI(preserveSelection: false)
		scheduleSuggestions()
	}

	// MARK: - Keyboard Forwarding

	func applyUserEdit(_ text: String) {
		panel.setFieldText(text)
		handleUserEdit(text)
	}

	@discardableResult
	func handleKeyCommand(_ commandSelector: Selector, forceNewTab: Bool = false) -> Bool {
		switch commandSelector {
			case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertTab(_:)): moveSelection(delta: 1)
			case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertBacktab(_:)): moveSelection(delta: -1)
			case #selector(NSResponder.insertNewline(_:)): activateSelected(forceNewTab: forceNewTab)
			case #selector(NSResponder.cancelOperation(_:)): dismiss(); onCancel?()
			default: return false
		}
		return true
	}

	private func moveSelection(delta: Int) {
		if activeMode == .history {
			historyModel.moveSelection(delta: delta); return
		}
		guard let next = paletteModel.items.stepping(selectedID: paletteModel.selectedItemID, by: delta) else { return }
		paletteModel.selectedItemID = next
		userMovedSelection = true
		updatePaletteHeaderIcon()
		schedulePreconnectForSelection()
	}
}

private struct PalettePanelBodyView: View {
	let paletteModel: CommandPaletteModel
	let historyModel: HistoryBrowserModel

	var body: some View {
		if paletteModel.isHistoryMode {
			HistoryBrowserView(model: historyModel)
		} else {
			CommandPaletteResultsView(model: paletteModel)
		}
	}
}

struct PaletteFavicon: View {
	let host: String?
	let fallbackSymbol: String
	let symbolSize: CGFloat
	let isSelected: Bool

	var body: some View {
		let _ = FaviconCache.shared.revision
		if let host, !host.isEmpty, let favicon = FaviconCache.shared.cachedImage(for: host) {
			Image(nsImage: favicon).resizable().scaledToFit()
				.frame(width: 16, height: 16)
				.clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
		} else {
			Image(systemName: fallbackSymbol)
				.font(.system(size: symbolSize, weight: .regular))
				.foregroundStyle(isSelected ? .primary : .secondary)
				.frame(width: 16, height: 16)
		}
	}
}

struct PaletteTitleSubtitle: View {
	let title: String
	let subtitle: String
	var titleSize: CGFloat = 14
	var subtitleSize: CGFloat = 14

	var body: some View {
		HStack(spacing: 0) {
			Text(title)
				.font(.system(size: titleSize, weight: .medium)).foregroundStyle(.primary)
				.lineLimit(1).truncationMode(.tail).layoutPriority(0.6)
			if !subtitle.isEmpty {
				Text(" — ").font(.system(size: titleSize)).foregroundStyle(.tertiary).fixedSize()
				Text(subtitle)
					.font(.system(size: subtitleSize)).foregroundStyle(.secondary)
					.lineLimit(1).truncationMode(.middle).layoutPriority(0.4)
			}
		}
		.frame(maxWidth: .infinity, alignment: .leading)
	}
}

private struct CommandPaletteResultsView: View {
	let model: CommandPaletteModel

	var body: some View {
		ScrollViewReader { proxy in
			ScrollView(.vertical) {
				LazyVStack(spacing: 2) {
					ForEach(model.items) { item in
						let isSelected = item.id == model.selectedItemID
						HStack(spacing: 12) {
							PaletteFavicon(host: item.faviconHost, fallbackSymbol: item.symbolName, symbolSize: 14.5, isSelected: isSelected)
							PaletteTitleSubtitle(title: item.title, subtitle: item.subtitle)
							if item.kind.isSwitchToTab {
								HStack(spacing: 7) {
									Text("Switch to Tab")
										.font(.system(size: 13, weight: .medium))
										.foregroundStyle(isSelected ? .primary : .secondary)
									Image(systemName: "arrow.right")
										.font(.system(size: 11, weight: .semibold))
										.foregroundStyle(isSelected ? Color(nsColor: .windowBackgroundColor) : .secondary)
										.frame(width: 24, height: 24)
										.background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isSelected ? Color.primary : Color.primary.opacity(0.08)))
								}
								.fixedSize()
							} else if case let .command(cmd) = item.kind, !cmd.shortcutDisplay.isEmpty {
								Text(cmd.shortcutDisplay).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary).fixedSize()
							}
						}
						.padding(.horizontal, 12)
						.frame(height: 44)
						.background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(isSelected ? Color.primary.opacity(0.14) : .clear))
						.contentShape(Rectangle())
						.id(item.id)
						.onTapGesture { model.onSelectRow?(item) }
					}
				}
			}
			.scrollIndicators(.hidden)
			.onChange(of: model.selectedItemID) {
				_, id in if let id {
					proxy.scrollTo(id)
				}
			}
		}
	}
}
