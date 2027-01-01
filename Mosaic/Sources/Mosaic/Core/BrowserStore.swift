import Sharing
import Foundation
import SQLiteData
import Dependencies
import IdentifiedCollections

enum TabCloseOutcome: Equatable, Sendable {
	case none
	case sleepPinned(tabID: UUID, nextActiveTabID: UUID?)
	case closed(tabID: UUID, nextActiveTabID: UUID?)
}

enum TabSlot: Equatable, Sendable {
	case favorite(Profile.ID)
	case pinned(Space.ID, Folder.ID?)
	case today(Space.ID)

	init?(kind: TabKind, profileID: Profile.ID, spaceID: Space.ID?, folderID: Folder.ID?) {
		switch kind {
			case .favorite: self = .favorite(profileID)
			case .pinned: guard let spaceID else { return nil }; self = .pinned(spaceID, folderID)
			case .today: guard let spaceID else { return nil }; self = .today(spaceID)
			case .agent: return nil
		}
	}

	var spaceID: Space.ID? {
		if case let .pinned(s, _) = self { s } else if case let .today(s) = self { s } else { nil }
	}

	@MainActor
	func isValid(in store: BrowserStore, for profileID: Profile.ID? = nil) -> Bool {
		switch self {
			case let .favorite(pid): store.profiles[id: pid] != nil && (profileID == nil || pid == profileID)
			case let .pinned(sid, fid):
				store.spaces[id: sid].map { profileID == nil || $0.profileID == profileID } == true
					&& (fid.map { store.folders[id: $0]?.spaceID == sid } ?? true)
			case let .today(sid): store.spaces[id: sid].map { profileID == nil || $0.profileID == profileID } == true
		}
	}

	func apply(to tab: inout TabRecord, pinnedURL: String? = nil) {
		switch self {
			case .favorite:
				tab.kind = .favorite; tab.spaceID = nil; tab.folderID = nil
				tab.pinnedURL = pinnedURL ?? tab.pinnedURL ?? tab.url
			case let .pinned(spaceID, folderID):
				tab.kind = .pinned; tab.spaceID = spaceID; tab.folderID = folderID
				tab.pinnedURL = pinnedURL ?? tab.pinnedURL ?? tab.url
			case let .today(spaceID):
				tab.kind = .today; tab.spaceID = spaceID; tab.folderID = nil; tab.pinnedURL = nil
		}
	}
}

extension TabRecord {
	var slot: TabSlot? {
		TabSlot(kind: kind, profileID: profileID, spaceID: spaceID, folderID: folderID)
	}
}

enum BrowserUndoAction: Equatable, Sendable {
	case restoreTabs([TabRecord], activeTabID: TabRecord.ID? = nil)
	case closeTabs([TabRecord.ID])
	case moveFolder(id: Folder.ID, parentFolderID: Folder.ID?, index: Int)
	case moveTab(id: TabRecord.ID, slot: TabSlot, index: Int, pinnedURL: String? = nil)

	func menuTitle(isRedo: Bool) -> String {
		let verb = isRedo ? "Redo" : "Undo"
		return switch self {
			case .restoreTabs, .closeTabs: "\(verb) Close Tab"
			case .moveFolder, .moveTab: "\(verb) Reorder"
		}
	}
}

enum PinnedSidebarItem: Equatable, Hashable, Sendable, Identifiable {
	case folder(Folder)
	case tab(TabRecord)

	var id: UUID {
		switch self {
			case let .folder(folder): folder.id
			case let .tab(tab): tab.id
		}
	}

	var sortOrder: Int {
		switch self {
			case let .folder(folder): folder.sortOrder
			case let .tab(tab): tab.sortOrder
		}
	}
}

@MainActor
@Observable
final class BrowserStore {
	@ObservationIgnored let database: (any DatabaseWriter)?
	var isPrivate: Bool {
		database == nil
	}

	@ObservationIgnored @Dependency(\.uuid) var uuid
	@ObservationIgnored @Dependency(\.date.now) var now
	@ObservationIgnored @Shared(.lastActiveSpaceID) var lastActiveSpaceID
	@ObservationIgnored @Shared(.autoPictureInPicture) var autoPictureInPicture

	private struct SpaceFolderKey: Hashable {
		let spaceID: Space.ID
		let folderID: Folder.ID?
	}

	private struct TabIndex {
		var favoritesByProfile: [Profile.ID: [TabRecord]] = [:]
		var pinnedBySpaceAndFolder: [SpaceFolderKey: [TabRecord]] = [:]
		var todayBySpace: [Space.ID: [TabRecord]] = [:]
		var agentTabs: [TabRecord] = []
		var tabsByProfile: [Profile.ID: [TabRecord]] = [:]
	}

	private struct FolderIndex {
		var rootsBySpace: [Space.ID: [Folder]] = [:]
		var childrenByParent: [Folder.ID: [Folder]] = [:]
	}

	var profiles: IdentifiedArrayOf<Profile> = []
	var spaces: IdentifiedArrayOf<Space> = []
	var folders: IdentifiedArrayOf<Folder> = [] {
		didSet { folderIndex = nil }
	}

	var tabs: IdentifiedArrayOf<TabRecord> = [] {
		didSet {
			tabIndex = nil
			if !runtimeStates.isEmpty {
				refreshPrimaryNowPlaying()
			}
		}
	}

	var siteSettings: IdentifiedArrayOf<SiteSetting> = []

	var activeSpaceID: Space.ID?
	var activeTabID: TabRecord.ID? {
		didSet {
			if let prev = oldValue, prev != activeTabID {
				recordTabFocus(prev)
			}
			if let id = activeTabID, id != oldValue {
				recordTabFocus(id)
			}
			if activeTabID != oldValue, !runtimeStates.isEmpty {
				refreshPrimaryNowPlaying()
			}
		}
	}

	@ObservationIgnored private(set) var runtimeStates: [UUID: TabRuntimeState] = [:]
	private(set) var tabRowIndicators: [UUID: TabRowIndicator] = [:]
	private(set) var agentActivities: [UUID: AgentTabActivity] = [:]
	private(set) var primaryNowPlaying: NowPlayingTrack?
	@ObservationIgnored var undoActions: [BrowserUndoAction] = []
	@ObservationIgnored var redoActions: [BrowserUndoAction] = []

	var hasClosedTabsToUndo: Bool {
		undoActions.contains { if case .restoreTabs = $0 { canApply($0) } else { false } }
	}

	func undoMenuTitle(isRedo: Bool) -> String? {
		(isRedo ? redoActions : undoActions).last(where: canApply)?.menuTitle(isRedo: isRedo)
	}

	static func appendCapped(_ action: BrowserUndoAction, to stack: inout [BrowserUndoAction]) {
		stack.append(action)
		if stack.count > 40 {
			stack.removeFirst(stack.count - 40)
		}
	}

	func pushUndo(_ action: BrowserUndoAction) {
		Self.appendCapped(action, to: &undoActions)
		redoActions.removeAll()
	}

	@ObservationIgnored private var tabIndex: TabIndex?
	@ObservationIgnored private var folderIndex: FolderIndex?
	@ObservationIgnored private var recentFocus: [UUID: (date: Date, seq: Int)] = [:]
	@ObservationIgnored private var focusSeq = 0
	@ObservationIgnored var onTabsInvalidated: (([(tabID: UUID, profileID: Profile.ID)]) -> Void)?
	@ObservationIgnored var onProfileDeleted: ((Profile.ID) -> Void)?
	@ObservationIgnored var confirmUnloadTabs: (([UUID], _ partial: Bool, @escaping @MainActor (Set<UUID>) -> Void) -> Void)?

	init(database: (any DatabaseWriter)? = nil) {
		let resolvedDB: any DatabaseWriter = database ?? {
			@Dependency(\.defaultDatabase) var defaultDatabase
			return defaultDatabase
		}()
		self.database = resolvedDB
		withErrorReporting {
			(profiles, spaces, folders, tabs, siteSettings) = try resolvedDB.read { db in
				try (
					IdentifiedArray(uniqueElements: Profile.order(by: \.createdAt).fetchAll(db)),
					IdentifiedArray(uniqueElements: Space.order(by: \.sortOrder).fetchAll(db)),
					IdentifiedArray(uniqueElements: Folder.order(by: \.sortOrder).fetchAll(db)),
					IdentifiedArray(uniqueElements: TabRecord.order(by: \.sortOrder).fetchAll(db)),
					IdentifiedArray(uniqueElements: SiteSetting.fetchAll(db))
				)
			}
		}
		activeSpaceID = UUID(uuidString: lastActiveSpaceID).flatMap { spaces[id: $0]?.id } ?? spaces.first?.id
		if let space = activeSpace {
			activeTabID = resolvedActiveTabID(for: space)
		}
	}

	var isPristineSeeded: Bool {
		guard profiles.count == 1, spaces.count == 1,
		      profiles[0].name == "Personal", spaces[0].name == "Personal",
		      tabs.isEmpty, folders.isEmpty
		else { return false }
		return readDB(default: false) { try HistoryVisit.fetchCount($0) == 0 }
	}

	func commitImport(
		reusedProfile: (id: Profile.ID, name: String)? = nil,
		replaceSeededSpace: Bool = false,
		profiles newProfiles: [Profile],
		spaces newSpaces: [Space],
		folders newFolders: [Folder],
		tabs newTabs: [TabRecord],
		selectingSpaceID: Space.ID? = nil
	) throws {
		guard let database else { return }
		let spaceToDelete = replaceSeededSpace && isPristineSeeded ? spaces.first?.id : nil
		let spaceOrderOffset = spaceToDelete != nil ? 0 : nextSortOrder(in: spaces.map(\.sortOrder))
		let adjustedSpaces = newSpaces.enumerated().map { idx, space in
			var copy = space
			copy.sortOrder = spaceOrderOffset + idx
			return copy
		}

		try database.write { db in
			if let reused = reusedProfile, profiles[id: reused.id]?.name != reused.name {
				try Profile.find(reused.id).update { $0.name = #bind(reused.name) }.execute(db)
			}
			for profile in newProfiles {
				try Profile.insert { profile }.execute(db)
			}
			if let spaceToDelete {
				try Space.find(spaceToDelete).delete().execute(db)
			}
			for space in adjustedSpaces {
				try Space.insert { space }.execute(db)
			}
			for folder in newFolders {
				try Folder.insert { folder }.execute(db)
			}
			for tab in newTabs {
				try TabRecord.insert { tab }.execute(db)
			}
		}

		if let reused = reusedProfile {
			profiles[id: reused.id]?.name = reused.name
		}
		for profile in newProfiles {
			profiles[id: profile.id] = profile
		}
		if let spaceToDelete {
			spaces.remove(id: spaceToDelete)
		}
		for space in adjustedSpaces {
			spaces[id: space.id] = space
		}
		Self.mergeSorted(newFolders, into: &folders, sortOrder: \.sortOrder)
		Self.mergeSorted(newTabs, into: &tabs, sortOrder: \.sortOrder)
		if let selectingSpaceID, spaces[id: selectingSpaceID] != nil {
			selectSpace(selectingSpaceID)
		}
	}

	private init(inMemoryProfile profile: Profile, space: Space) {
		database = nil
		profiles = [profile]; spaces = [space]
		activeSpaceID = space.id
	}

	static func makePrivate(initialURL: URL? = nil, searchEngine: SearchEngine? = nil) -> BrowserStore {
		@Dependency(\.uuid) var uuid
		@Dependency(\.date.now) var now
		let (profileID, spaceID) = (uuid(), uuid())
		let store = BrowserStore(
			inMemoryProfile: Profile(id: profileID, name: "Incognito", createdAt: now, searchEngineID: (searchEngine ?? .google).id, liveSearchSuggestions: false, autoArchiveHours: 0),
			space: Space(
				id: spaceID, profileID: profileID, name: "Incognito", iconName: "",
				tintHex: SpaceTheme.incognito.tintHex, accentHex: SpaceTheme.incognito.accentHex
			)
		)
		if let initialURL {
			_ = store.openTab(url: initialURL, kind: .today, select: true)
		}
		return store
	}

	// MARK: - Queries & Derived State

	var activeSpace: Space? {
		activeSpaceID.flatMap { spaces[id: $0] } ?? spaces.first
	}

	var activeProfile: Profile? {
		activeSpace.flatMap { profiles[id: $0.profileID] } ?? profiles.first
	}

	var activeTab: TabRecord? {
		activeTabID.flatMap { tabs[id: $0] }
	}

	var activeSite: (tab: TabRecord, url: URL, host: String)? {
		guard let tab = activeTab, let url = URL(string: tab.url), url.isHTTPOrHTTPS, let host = url.normalizedHost else { return nil }
		return (tab, url, host)
	}

	func resolvedSpace(for id: Space.ID?) -> Space? {
		id.flatMap { spaces[id: $0] } ?? activeSpace
	}

	func resolvedProfile(for id: Profile.ID?) -> Profile? {
		id.flatMap { profiles[id: $0] } ?? activeProfile
	}

	func preferredSpace(for profileID: Profile.ID) -> Space? {
		activeSpace?.profileID == profileID ? activeSpace : (spaces.first { $0.profileID == profileID } ?? activeSpace)
	}

	var searchEngine: SearchEngine {
		searchEngine(for: activeProfile?.id)
	}

	func searchEngine(for profileID: Profile.ID?) -> SearchEngine {
		SearchEngine.byID(resolvedProfile(for: profileID)?.searchEngineID ?? SearchEngine.google.id)
	}

	var liveSearchSuggestions: Bool {
		liveSearchSuggestions(for: activeProfile?.id)
	}

	func liveSearchSuggestions(for profileID: Profile.ID?) -> Bool {
		!isPrivate && (resolvedProfile(for: profileID)?.liveSearchSuggestions ?? true)
	}

	private func refreshPrimaryNowPlaying() {
		let next = runtimeStates.compactMap { tabID, state -> NowPlayingTrack? in
			guard tabID != activeTabID, state.sleepState != .hibernated, let tab = tabs[id: tabID] else { return nil }
			let title = state.nowPlaying?.title.nonEmptyTrimmed
			guard state.isAudioPlaying || title != nil else { return nil }
			return NowPlayingTrack(
				tabID: tabID, title: title ?? tab.title,
				artist: state.nowPlaying?.artist ?? URLResolver.displayHost(for: tab.url),
				album: state.nowPlaying?.album, isPlaying: state.isAudioPlaying, isMuted: tab.isMuted,
				canTogglePictureInPicture: state.canTogglePictureInPicture, isPictureInPicture: state.isPictureInPicture
			)
		}
		.min { $0.isPlaying != $1.isPlaying ? $0.isPlaying : $0.title < $1.title }
		if primaryNowPlaying != next {
			primaryNowPlaying = next
		}
	}

	private func currentTabIndex() -> TabIndex {
		let currentTabs = tabs
		if let tabIndex {
			return tabIndex
		}
		var index = TabIndex()
		for tab in currentTabs {
			index.tabsByProfile[tab.profileID, default: []].append(tab)
			switch tab.kind {
				case .favorite: index.favoritesByProfile[tab.profileID, default: []].append(tab)
				case .pinned: if let sid = tab.spaceID {
						index.pinnedBySpaceAndFolder[SpaceFolderKey(spaceID: sid, folderID: tab.folderID), default: []].append(tab)
					}
				case .today: if let sid = tab.spaceID {
						index.todayBySpace[sid, default: []].append(tab)
					}
				case .agent: index.agentTabs.append(tab)
			}
		}
		tabIndex = index
		return index
	}

	private func currentFolderIndex() -> FolderIndex {
		let currentFolders = folders
		if let folderIndex {
			return folderIndex
		}
		var index = FolderIndex()
		for folder in currentFolders {
			if let parentID = folder.parentFolderID {
				index.childrenByParent[parentID, default: []].append(folder)
			} else {
				index.rootsBySpace[folder.spaceID, default: []].append(folder)
			}
		}
		folderIndex = index
		return index
	}

	func tabs(for profileID: Profile.ID) -> [TabRecord] {
		currentTabIndex().tabsByProfile[profileID] ?? []
	}

	func favorites(for profileID: Profile.ID) -> [TabRecord] {
		currentTabIndex().favoritesByProfile[profileID] ?? []
	}

	func rootFolders(in spaceID: Space.ID) -> [Folder] {
		currentFolderIndex().rootsBySpace[spaceID] ?? []
	}

	func childFolders(of folderID: Folder.ID) -> [Folder] {
		currentFolderIndex().childrenByParent[folderID] ?? []
	}

	func pinnedTabs(in spaceID: Space.ID, folderID: Folder.ID?) -> [TabRecord] {
		currentTabIndex().pinnedBySpaceAndFolder[SpaceFolderKey(spaceID: spaceID, folderID: folderID)] ?? []
	}

	func pinnedItems(in spaceID: Space.ID, folderID: Folder.ID? = nil) -> [PinnedSidebarItem] {
		let folderList = folderID.map(childFolders(of:)) ?? rootFolders(in: spaceID)
		let tabList = pinnedTabs(in: spaceID, folderID: folderID)
		return (folderList.map(PinnedSidebarItem.folder) + tabList.map(PinnedSidebarItem.tab))
			.sorted { $0.sortOrder < $1.sortOrder }
	}

	func folderAncestors(of startID: Folder.ID?) -> [Folder.ID] {
		var result: [Folder.ID] = [], seen: Set<Folder.ID> = [], cursor = startID
		while let id = cursor, seen.insert(id).inserted {
			result.append(id); cursor = folders[id: id]?.parentFolderID
		}
		return result
	}

	func canMoveFolder(_ folderID: Folder.ID, toParent parentFolderID: Folder.ID?, in spaceID: Space.ID) -> Bool {
		guard !isPrivate, folders[id: folderID]?.spaceID == spaceID else { return false }
		guard let parentFolderID else { return true }
		return folders[id: parentFolderID]?.spaceID == spaceID
			&& !folderAncestors(of: parentFolderID).contains(folderID)
	}

	func todayTabs(in spaceID: Space.ID) -> [TabRecord] {
		currentTabIndex().todayBySpace[spaceID] ?? []
	}

	var agentTabs: [TabRecord] {
		currentTabIndex().agentTabs
	}

	func orderedNavigableTabs(in spaceID: Space.ID) -> [TabRecord] {
		guard let space = spaces[id: spaceID] else { return [] }
		var result = favorites(for: space.profileID)
		func appendPinned(in folderID: Folder.ID?) {
			for item in pinnedItems(in: spaceID, folderID: folderID) {
				switch item {
					case let .tab(tab):
						result.append(tab)
					case let .folder(folder):
						appendPinned(in: folder.id)
				}
			}
		}
		appendPinned(in: nil)
		return result + todayTabs(in: spaceID)
	}

	func recentTabs(in spaceID: Space.ID, limit: Int = 5) -> [TabRecord] {
		func rank(_ entry: (offset: Int, element: TabRecord)) -> (Int, Date, Int, Int) {
			let focus = recentFocus[entry.element.id]
			return (entry.element.id == activeTabID ? 1 : 0, max(entry.element.lastActiveAt, focus?.date ?? .distantPast), focus?.seq ?? 0, -entry.offset)
		}
		return orderedNavigableTabs(in: spaceID).enumerated().sorted { rank($0) > rank($1) }.prefix(max(0, limit)).map(\.element)
	}

	private func recordTabFocus(_ tabID: UUID) {
		guard tabs[id: tabID] != nil else { return }
		focusSeq &+= 1
		recentFocus[tabID] = (now, focusSeq)
	}

	func runtimeState(for tabID: UUID) -> TabRuntimeState {
		runtimeStates[tabID] ?? TabRuntimeState()
	}

	func setRuntimeState(_ state: TabRuntimeState, for tabID: UUID) {
		guard runtimeStates[tabID] != state else { return }
		runtimeStates[tabID] = state
		let indicator = state.rowIndicator
		if tabRowIndicators[tabID] != indicator {
			tabRowIndicators[tabID] = indicator
		}
		refreshPrimaryNowPlaying()
	}

	func updateRuntimeState(for tabID: UUID, _ mutate: (inout TabRuntimeState) -> Void) {
		var state = runtimeStates[tabID] ?? TabRuntimeState()
		mutate(&state)
		setRuntimeState(state, for: tabID)
	}

	func beginAgentActivity(tabID: UUID, status: String, agentName: String?) {
		guard tabs[id: tabID]?.kind == .agent else { return }
		var entry = agentActivities[tabID] ?? AgentTabActivity(status: status, updatedAt: now, inFlightCount: 0, agentName: agentName)
		entry.status = status; entry.updatedAt = now; entry.inFlightCount += 1
		if let agentName {
			entry.agentName = agentName
		}
		agentActivities[tabID] = entry
	}

	func endAgentActivity(tabID: UUID) {
		guard var entry = agentActivities[tabID] else { return }
		entry.inFlightCount = max(0, entry.inFlightCount - 1)
		entry.updatedAt = now
		agentActivities[tabID] = entry
	}

	func clearAgentActivity(tabID: UUID) {
		agentActivities.removeValue(forKey: tabID)
	}

	func isFallbackTab(_ tab: TabRecord) -> Bool {
		tab.kind == .today || runtimeState(for: tab.id).sleepState.isLive
	}

	func resolvedActiveTabID(for space: Space) -> UUID? {
		if let saved = space.activeTabID, let tab = tabs[id: saved], tab.belongs(to: space) {
			return saved
		}
		return orderedNavigableTabs(in: space.id).first(where: isFallbackTab)?.id
	}

	func setActiveSpaceID(_ spaceID: Space.ID) {
		activeSpaceID = spaceID
		if !isPrivate {
			$lastActiveSpaceID.withLock { $0 = spaceID.uuidString }
		}
	}

	func selectSpace(_ spaceID: Space.ID) {
		guard let space = spaces[id: spaceID] else { return }
		setActiveSpaceID(spaceID)
		activeTabID = resolvedActiveTabID(for: space)
	}

	func adjacentSpace(delta: Int) -> Space? {
		guard let current = activeSpaceID, let index = spaces.index(id: current), spaces.count > 1 else { return nil }
		let next = index + delta
		return spaces.indices.contains(next) ? spaces[next] : nil
	}

	// MARK: - Profiles & Spaces

	@discardableResult
	func createProfile(name: String) -> Profile {
		let profile = Profile(id: uuid(), name: name.nonEmptyTrimmed ?? "Profile", createdAt: now)
		profiles.append(profile)
		writeDB { try Profile.insert { profile }.execute($0) }
		return profile
	}

	func updateProfile(
		_ profileID: Profile.ID, name: String? = nil, searchEngineID: String? = nil,
		liveSearchSuggestions: Bool? = nil, autoArchiveHours: Int? = nil
	) {
		guard let original = profiles[id: profileID] else { return }
		var profile = original
		if let trimmed = name?.nonEmptyTrimmed {
			profile.name = trimmed
		}
		if let searchEngineID {
			profile.searchEngineID = SearchEngine.byID(searchEngineID).id
		}
		if let liveSearchSuggestions {
			profile.liveSearchSuggestions = liveSearchSuggestions
		}
		if let autoArchiveHours {
			profile.autoArchiveHours = max(0, autoArchiveHours)
		}
		guard profile != original else { return }
		profiles[id: profileID] = profile
		writeDB { try Profile.upsert { profile }.execute($0) }
	}

	func canDeleteProfile(_ profileID: Profile.ID) -> Bool {
		profiles.count > 1 && profiles[id: profileID] != nil && !spaces.contains { $0.profileID == profileID }
	}

	@discardableResult
	func deleteProfile(_ profileID: Profile.ID) -> Bool {
		guard canDeleteProfile(profileID) else { return false }
		let removedTabs = tabs.elements.filter { $0.profileID == profileID }.map { ($0.id, profileID) }
		evictTabs(removedTabs) {
			profiles.remove(id: profileID)
			tabs.removeAll { $0.profileID == profileID }
			siteSettings.removeAll { $0.id.profileID == profileID }
		} dbWrites: {
			try Profile.find(profileID).delete().execute($0)
		}
		onProfileDeleted?(profileID)
		return true
	}

	@discardableResult
	func createSpace(
		name: String, iconName: String = "🌐", theme: SpaceTheme = .default,
		profileID: Profile.ID? = nil, insertAfter afterSpaceID: Space.ID? = nil
	) -> Space? {
		guard let targetProfileID = profileID ?? activeProfile?.id else { return nil }
		let insertIndex = afterSpaceID.flatMap { spaces.index(id: $0).map { $0 + 1 } } ?? spaces.count
		let space = Space(
			id: uuid(), profileID: targetProfileID, name: name.nonEmptyTrimmed ?? "Space", iconName: iconName,
			tintHex: theme.tintHex, accentHex: theme.accentHex, gradientHexes: theme.encodedGradientHexes,
			sortOrder: insertIndex
		)
		spaces.insert(space, at: insertIndex)
		let shifted = normalizeSpaceSortOrders(excluding: space.id)
		writeDB { db in
			try Space.insert { space }.execute(db)
			try Self.persistSpaceSortOrders(shifted, in: db)
		}
		selectSpace(space.id)
		return space
	}

	func updateSpace(
		_ spaceID: Space.ID, name: String? = nil, iconName: String? = nil,
		theme: SpaceTheme? = nil, profileID: Profile.ID? = nil
	) {
		guard var space = spaces[id: spaceID] else { return }
		let oldProfileID = space.profileID
		var profileChanged = false
		if let trimmed = name?.nonEmptyTrimmed {
			space.name = trimmed
		}
		if let iconName {
			space.iconName = iconName
		}
		if let theme {
			space.tintHex = theme.tintHex
			space.accentHex = theme.accentHex
			space.gradientHexes = theme.encodedGradientHexes
		}
		if let profileID, profiles[id: profileID] != nil, profileID != oldProfileID {
			space.profileID = profileID
			profileChanged = true
			if let saved = space.activeTabID, let savedTab = tabs[id: saved], savedTab.kind == .favorite, savedTab.profileID == oldProfileID {
				space.activeTabID = nil
			}
		}
		if profileChanged {
			let migrated = tabs.elements.filter { $0.spaceID == spaceID }.map { ($0.id, oldProfileID) }
			evictTabs(migrated) {
				spaces[id: spaceID] = space
				for i in tabs.indices where tabs[i].spaceID == spaceID {
					tabs[i].profileID = space.profileID
				}
			} dbWrites: { db in
				try Space.upsert { space }.execute(db)
				try TabRecord.where { $0.spaceID.eq(spaceID) }.update { $0.profileID = space.profileID }.execute(db)
			}
		} else {
			spaces[id: spaceID] = space
			writeDB { try Space.upsert { space }.execute($0) }
		}
	}

	func setPinnedExpanded(_ isExpanded: Bool, for spaceID: Space.ID) {
		guard !isPrivate, var space = spaces[id: spaceID], space.isPinnedExpanded != isExpanded else { return }
		space.isPinnedExpanded = isExpanded
		spaces[id: spaceID] = space
		writeDB { try Space.find(spaceID).update { $0.isPinnedExpanded = #bind(isExpanded) }.execute($0) }
	}

	@discardableResult
	func moveSpace(_ spaceID: Space.ID, to destinationIndex: Int) -> Bool {
		guard !isPrivate, let fromIndex = spaces.index(id: spaceID) else { return false }
		let clamped = min(max(0, destinationIndex), spaces.count - 1)
		guard fromIndex != clamped else { return false }
		let moved = spaces.remove(at: fromIndex)
		spaces.insert(moved, at: clamped)
		let changed = normalizeSpaceSortOrders()
		writeDB { try Self.persistSpaceSortOrders(changed, in: $0) }
		return true
	}

	private func normalizeSpaceSortOrders(excluding excludedID: Space.ID? = nil) -> [(Space.ID, Int)] {
		spaces.indices.compactMap { i in
			guard spaces[i].sortOrder != i else { return nil }
			spaces[i].sortOrder = i
			return spaces[i].id == excludedID ? nil : (spaces[i].id, i)
		}
	}

	private static func persistSpaceSortOrders(_ updates: [(Space.ID, Int)], in db: Database) throws {
		for (id, order) in updates {
			try Space.find(id).update { $0.sortOrder = #bind(order) }.execute(db)
		}
	}

	func deleteSpace(_ spaceID: Space.ID) {
		guard spaces.count > 1, spaces[id: spaceID] != nil else { return }
		let removedTabs = tabs.elements.filter { $0.spaceID == spaceID }.map { ($0.id, $0.profileID) }
		evictTabs(removedTabs) {
			spaces.remove(id: spaceID)
			folders.removeAll { $0.spaceID == spaceID }
			tabs.removeAll { $0.spaceID == spaceID }
		} dbWrites: {
			try Space.find(spaceID).delete().execute($0)
		}
	}

	// MARK: - Write-Through Persistence Primitives

	func writeDB(_ updates: (Database) throws -> Void) {
		guard let database else { return }
		PerformanceMonitor.shared.traceMain("db.write", minMs: 10, tally: true) {
			withErrorReporting { try database.write(updates) }
		}
	}

	func readDB<T>(default fallback: @autoclosure () -> T, _ body: (Database) throws -> T) -> T {
		guard let database else { return fallback() }
		return PerformanceMonitor.shared.traceMain("db.read", minMs: 10, tally: true) {
			withErrorReporting { try database.read(body) } ?? fallback()
		}
	}

	@discardableResult
	func updateTab(_ id: TabRecord.ID, _ mutate: (inout TabRecord) -> Void) -> TabRecord? {
		guard let original = tabs[id: id] else { return nil }
		var tab = original
		mutate(&tab)
		guard tab != original else { return original }
		tabs[id: id] = tab
		if tab.kind != .agent {
			writeDB { try TabRecord.upsert { tab }.execute($0) }
		}
		return tab
	}

	func updateFolder(_ id: Folder.ID, _ mutate: (inout Folder) -> Void) {
		guard let original = folders[id: id] else { return }
		var folder = original
		mutate(&folder)
		guard folder != original else { return }
		saveRecords(folders: [folder])
	}

	private func persistedSpaceActiveTabs(_ updates: [(Space.ID, UUID?)]) -> [(Space.ID, UUID?)] {
		updates.filter { $0.1.flatMap { tabs[id: $0]?.kind != .agent } ?? true }
	}

	static func mergeSorted<T: Identifiable>(
		_ updated: [T], into target: inout IdentifiedArrayOf<T>, sortOrder: (T) -> Int
	) {
		guard !updated.isEmpty else { return }
		var next = target
		var needsSort = false
		for item in updated {
			if let existing = next[id: item.id] {
				if sortOrder(existing) != sortOrder(item) { needsSort = true }
			} else if let last = next.last, sortOrder(item) < sortOrder(last) {
				needsSort = true
			}
			next[id: item.id] = item
		}
		if needsSort { next.sort { sortOrder($0) < sortOrder($1) } }
		target = next
	}

	func saveTabs(_ updated: [TabRecord], spaceActiveTabs: [(Space.ID, UUID?)] = []) {
		saveRecords(tabs: updated, spaceActiveTabs: spaceActiveTabs)
	}

	func saveRecords(
		folders updatedFolders: [Folder] = [],
		tabs updatedTabs: [TabRecord] = [],
		spaceActiveTabs: [(Space.ID, UUID?)] = [],
		beforeUpsert: ((Database) throws -> Void)? = nil
	) {
		Self.mergeSorted(updatedFolders, into: &folders, sortOrder: \.sortOrder)
		Self.mergeSorted(updatedTabs, into: &tabs, sortOrder: \.sortOrder)
		let changedSpaces = spaceActiveTabs.filter { spaces[id: $0.0]?.activeTabID != $0.1 }
		if !changedSpaces.isEmpty {
			var nextSpaces = spaces
			for (spaceID, tabID) in changedSpaces {
				nextSpaces[id: spaceID]?.activeTabID = tabID
			}
			spaces = nextSpaces
		}
		let persistedTabs = updatedTabs.filter { $0.kind != .agent }
		let persistedSpaces = persistedSpaceActiveTabs(changedSpaces)
		guard beforeUpsert != nil || !updatedFolders.isEmpty || !persistedTabs.isEmpty || !persistedSpaces.isEmpty else { return }
		writeDB { db in
			try beforeUpsert?(db)
			if !updatedFolders.isEmpty {
				try Folder.upsert { updatedFolders }.execute(db)
			}
			if !persistedTabs.isEmpty {
				try TabRecord.upsert { persistedTabs }.execute(db)
			}
			for (spaceID, tabID) in persistedSpaces {
				try Space.find(spaceID).update { $0.activeTabID = tabID }.execute(db)
			}
		}
	}

	func pruneHistory(evictedTabIDs: Set<TabRecord.ID> = []) {
		let isDead: (BrowserUndoAction) -> Bool = { action in
			switch action {
				case let .restoreTabs(batch, _):
					!batch.contains { $0.spaceID.map { self.spaces[id: $0] != nil } ?? (self.profiles[id: $0.profileID] != nil) }
				case let .closeTabs(ids):
					!evictedTabIDs.isEmpty && ids.allSatisfy(evictedTabIDs.contains)
				case let .moveTab(id, slot, _, _):
					evictedTabIDs.contains(id) || !slot.isValid(in: self)
				case let .moveFolder(id, parentID, _):
					self.folders[id: id] == nil || (parentID.map { self.folders[id: $0] == nil } ?? false)
			}
		}
		undoActions.removeAll(where: isDead)
		redoActions.removeAll(where: isDead)
	}

	private func evictTabs(
		_ invalidated: [(tabID: UUID, profileID: Profile.ID)],
		mutateMemory: () -> Void,
		dbWrites: (Database) throws -> Void
	) {
		clearTransientState(for: invalidated.map(\.tabID))
		mutateMemory()
		pruneHistory(evictedTabIDs: Set(invalidated.map(\.tabID)))
		writeDB(dbWrites)
		if let currentSpaceID = activeSpaceID, spaces[id: currentSpaceID] == nil, let first = spaces.first {
			selectSpace(first.id)
		} else if let space = activeSpace, let current = activeTabID, tabs[id: current]?.belongs(to: space) != true {
			activeTabID = resolvedActiveTabID(for: space)
		}
		if !invalidated.isEmpty {
			onTabsInvalidated?(invalidated)
		}
	}

	func nextSortOrder(in orders: some Sequence<Int>) -> Int {
		(orders.max() ?? -1) + 1
	}

	func clearTransientState(for ids: some Sequence<UUID>) {
		var removedAnyRuntime = false
		var removedAnyIndicator = false
		for id in ids {
			if runtimeStates.removeValue(forKey: id) != nil {
				removedAnyRuntime = true
			}
			if tabRowIndicators.removeValue(forKey: id) != nil {
				removedAnyIndicator = true
			}
			agentActivities.removeValue(forKey: id)
			recentFocus.removeValue(forKey: id)
		}
		if removedAnyRuntime || removedAnyIndicator {
			refreshPrimaryNowPlaying()
		}
	}

	func setSleepState(_ state: TabSleepState, for tabID: UUID, deactivateIfActive: Bool = false) {
		updateRuntimeState(for: tabID) {
			$0.sleepState = state
			if state == .hibernated {
				$0.clearMediaState()
			}
		}
		if deactivateIfActive, activeTabID == tabID {
			let nextID = nextActiveTabID(excluding: [tabID], anchorID: tabID)
			activeTabID = nextID
			if let spaceID = activeSpaceID {
				saveTabs([], spaceActiveTabs: [(spaceID, nextID)])
			}
		}
	}

	func spaceActiveTabUpdates(
		removing idSet: Set<TabRecord.ID>, targetSpaceID: Space.ID?,
		fallback: (shouldReplace: Bool, nextID: TabRecord.ID?), excludingSpaceID: Space.ID? = nil
	) -> [(Space.ID, UUID?)] {
		var updates: [(Space.ID, UUID?)] = spaces
			.filter { $0.id != excludingSpaceID && $0.activeTabID.map(idSet.contains) == true && !(fallback.shouldReplace && $0.id == targetSpaceID) }
			.map { ($0.id, nil) }
		if fallback.shouldReplace, let targetSpaceID {
			updates.append((targetSpaceID, fallback.nextID))
		}
		return updates
	}

	func guardUnload(of tabIDs: [UUID], partial: Bool = false, commit: @escaping @MainActor (Set<UUID>) -> Void) {
		guard !tabIDs.isEmpty, let confirmUnloadTabs else { commit(Set(tabIDs)); return }
		confirmUnloadTabs(tabIDs, partial, commit)
	}

	func removeTabsAfterConfirmingUnload(
		_ records: [TabRecord], partial: Bool = false, in spaceID: Space.ID? = nil,
		willRemove: (@MainActor ([TabRecord]) -> Void)? = nil,
		didRemove: (@MainActor ([UUID]) -> Void)? = nil
	) {
		let ids = records.map(\.id)
		guardUnload(of: ids, partial: partial) { [weak self] allowed in
			guard let self else { return }
			let targets = ids.filter(allowed.contains).compactMap { self.tabs[id: $0] }
			guard !targets.isEmpty else { return }
			willRemove?(targets)
			let removed = self.removeTabs(targets, pushUndo: true, in: spaceID)
			didRemove?(removed)
		}
	}

	func removeTabs(_ records: [TabRecord], pushUndo shouldPushUndo: Bool, in spaceID: Space.ID? = nil, anchorID: TabRecord.ID? = nil) -> [UUID] {
		guard !records.isEmpty else { return [] }
		let ids = records.map(\.id)
		let idSet = Set(ids)
		let fallback = computeActiveTabReplacement(removing: idSet, anchorID: anchorID)
		let spaceUpdates = spaceActiveTabUpdates(removing: idSet, targetSpaceID: spaceID ?? activeSpaceID, fallback: fallback)

		if shouldPushUndo {
			let closedActiveTabID = activeTabID.flatMap { idSet.contains($0) ? $0 : nil }
			pushUndo(.restoreTabs(records, activeTabID: closedActiveTabID))
		}
		clearTransientState(for: ids)
		tabs.removeAll { idSet.contains($0.id) }
		for (sid, tid) in spaceUpdates {
			spaces[id: sid]?.activeTabID = tid
		}
		let persistedIDs = records.filter { $0.kind != .agent }.map(\.id)
		let persistedSpaces = persistedSpaceActiveTabs(spaceUpdates)
		if !persistedIDs.isEmpty || !persistedSpaces.isEmpty {
			writeDB { db in
				if !persistedIDs.isEmpty {
					try TabRecord.where { $0.id.in(persistedIDs) }.delete().execute(db)
				}
				for (sid, tid) in persistedSpaces {
					try Space.find(sid).update { $0.activeTabID = tid }.execute(db)
				}
			}
		}
		if fallback.shouldReplace {
			activeTabID = fallback.nextID
		}
		onTabsInvalidated?(records.map { ($0.id, $0.profileID) })
		return ids
	}

	func expiredTodayTabs(exemptIDs: Set<UUID> = []) -> [TabRecord] {
		tabs.elements.filter { tab in
			let hours = profiles[id: tab.profileID]?.autoArchiveHours ?? 12
			return hours > 0 && tab.kind == .today && tab.id != activeTabID && !exemptIDs.contains(tab.id)
				&& tab.lastActiveAt < now.addingTimeInterval(-Double(hours) * 3600)
		}
	}

	@discardableResult
	func archiveExpiredTodayTabs(exemptIDs: Set<UUID> = []) -> [UUID] {
		removeTabs(expiredTodayTabs(exemptIDs: exemptIDs), pushUndo: false)
	}

	// MARK: - Per-Site Settings

	func siteSetting(for host: String, profileID: Profile.ID) -> SiteSetting? {
		let normalized = host.lowercased()
		return normalized.isEmpty ? nil : siteSettings[id: SiteSetting.ID(profileID: profileID, host: normalized)]
	}

	func upsertSiteSetting(for host: String, profileID: Profile.ID, _ mutate: (inout SiteSetting) -> Void) {
		let normalized = host.lowercased()
		guard !normalized.isEmpty else { return }
		let key = SiteSetting.ID(profileID: profileID, host: normalized)
		let baseline = siteSettings[id: key] ?? SiteSetting(id: key)
		var setting = baseline
		mutate(&setting)
		guard setting != baseline else { return }
		siteSettings[id: key] = setting
		writeDB { try SiteSetting.upsert { setting }.execute($0) }
	}

	func isAdblockEnabled(for host: String, profileID: Profile.ID) -> Bool {
		siteSetting(for: host, profileID: profileID)?.adblockEnabled ?? true
	}

	@discardableResult
	func toggleAdblock(for host: String, profileID: Profile.ID) -> Bool {
		toggleSiteFlag(\.adblockEnabled, fallback: true, for: host, profileID: profileID)
	}

	func isAutoPictureInPictureEnabled(for host: String, profileID: Profile.ID) -> Bool {
		autoPictureInPicture && (siteSetting(for: host, profileID: profileID)?.autoPictureInPicture ?? true)
	}

	@discardableResult
	func toggleAutoPictureInPicture(for host: String, profileID: Profile.ID) -> Bool {
		toggleSiteFlag(\.autoPictureInPicture, fallback: autoPictureInPicture, for: host, profileID: profileID)
	}

	func isTranslationSuppressed(for host: String, profileID: Profile.ID) -> Bool {
		siteSetting(for: host, profileID: profileID)?.neverTranslate ?? false
	}

	func setTranslationSuppressed(_ suppressed: Bool, for host: String, profileID: Profile.ID) {
		upsertSiteSetting(for: host, profileID: profileID) { $0.neverTranslate = suppressed }
	}

	func sitePermission(_ kind: SitePermissionKind, for host: String, profileID: Profile.ID) -> SitePermissionState {
		siteSetting(for: host, profileID: profileID)?[keyPath: kind.keyPath] ?? .default
	}

	func setSitePermission(_ kind: SitePermissionKind, to permission: SitePermissionState, for host: String, profileID: Profile.ID) {
		upsertSiteSetting(for: host, profileID: profileID) { $0[keyPath: kind.keyPath] = permission }
	}

	func requestedSitePermissions(for host: String, profileID: Profile.ID) -> [(kind: SitePermissionKind, permission: SitePermissionState)] {
		guard let setting = siteSetting(for: host, profileID: profileID) else { return [] }
		return SitePermissionKind.allCases.compactMap { let p = setting[keyPath: $0.keyPath]; return p == .default ? nil : ($0, p) }
	}

	func pageZoom(for host: String, profileID: Profile.ID) -> Double {
		siteSetting(for: host, profileID: profileID)?.pageZoom ?? 1.0
	}

	func setPageZoom(_ zoom: Double, for host: String, profileID: Profile.ID) {
		upsertSiteSetting(for: host, profileID: profileID) { $0.pageZoom = max(0.5, min(3.0, zoom)) }
	}

	private func toggleSiteFlag(_ keyPath: WritableKeyPath<SiteSetting, Bool>, fallback: Bool, for host: String, profileID: Profile.ID) -> Bool {
		guard !host.isEmpty else { return fallback }
		var next = true
		upsertSiteSetting(for: host, profileID: profileID) { $0[keyPath: keyPath].toggle(); next = $0[keyPath: keyPath] }
		return next
	}
}
