import AppKit
@testable import Mosaic
import SwiftUI
import Testing
import CustomDump
import Foundation
import SQLiteData
import Dependencies

extension CoreSuite.Store {
	@Suite("BrowserStore")
	@MainActor
	struct BrowserStoreTests {
		@Test func `Seeds default Personal profile and Personal space with no initial tabs`() {
			let store = BrowserStore()
			#expect(store.profiles.map(\.name) == ["Personal"] && store.spaces.map(\.name) == ["Personal"])
			#expect(store.tabs.isEmpty && store.activeTabID == nil)
		}

		@Test(arguments: [TabKind.pinned, TabKind.favorite])
		func `Closing pinned or favorite tab resets drifted URL and sleeps without deleting`(kind: TabKind) throws {
			let store = BrowserStore()
			let initialTabID = try #require(store.openTab(url: URL(string: "https://example.com")!, title: "Example", kind: .today)).id
			let rootURL = try #require(URL(string: "https://github.com"))
			let tab = try #require(store.openTab(url: rootURL, title: "GitHub", kind: kind))
			#expect(store.tabs[id: tab.id]?.isPinnedURLDrifted == false)

			// Same host/path with different casing or trailing slash is not drifted.
			try store.recordNavigation(tabID: tab.id, url: #require(URL(string: "https://GITHUB.com/")), title: "GitHub")
			#expect(store.tabs[id: tab.id]?.isPinnedURLDrifted == false)

			let driftedURL = try #require(URL(string: "https://github.com/trending"))
			store.recordNavigation(tabID: tab.id, url: driftedURL, title: "Trending")
			#expect(store.tabs[id: tab.id]?.isPinnedURLDrifted == (kind == .pinned))

			let outcome = store.closeTab(tab.id)
			expectNoDifference(outcome, .sleepPinned(tabID: tab.id, nextActiveTabID: initialTabID))
			#expect(store.tabs[id: tab.id]?.url == rootURL.absoluteString)
			#expect(store.tabs[id: tab.id]?.isPinnedURLDrifted == false)
			#expect(store.runtimeState(for: tab.id).sleepState == .hibernated)
		}

		@Test func `Closing favorites with no Today tabs skips unloaded siblings and lands on empty window`() throws {
			let store = BrowserStore()
			let spaceID = try #require(store.activeSpaceID)

			let favA = try #require(store.openTab(url: URL(string: "https://x.com")!, title: "X", kind: .favorite))
			let favB = try #require(store.openTab(url: URL(string: "https://chatgpt.com")!, title: "ChatGPT", kind: .favorite, select: false))
			store.updateRuntimeState(for: favA.id) { $0.sleepState = .active }

			_ = store.closeTab(favA.id)
			#expect(store.activeTabID == nil)

			// Loaded sibling is visited once, then closing it lands on empty window without cycling back.
			store.selectTab(favA.id)
			store.updateRuntimeState(for: favA.id) { $0.sleepState = .active }
			store.updateRuntimeState(for: favB.id) { $0.sleepState = .warm }
			_ = store.closeTab(favA.id)
			#expect(store.activeTabID == favB.id)
			store.updateRuntimeState(for: favB.id) { $0.sleepState = .active }
			_ = store.closeTab(favB.id)
			#expect(store.activeTabID == nil)

			// Returning to the emptied space keeps it empty instead of waking a hibernated favorite.
			let otherSpace = try #require(store.createSpace(name: "Work"))
			store.selectSpace(otherSpace.id)
			store.selectSpace(spaceID)
			#expect(store.activeTabID == nil)
		}

		@Test func `Clear Today archives unpinned tabs, honors partial unload guard, and supports batch undo`() throws {
			let store = BrowserStore()
			let spaceID = try #require(store.activeSpaceID)
			let pinned = try #require(store.openTab(url: URL(string: "https://apple.com")!, kind: .pinned))
			_ = try #require(store.openTab(url: URL(string: "https://example.com")!, kind: .today))
			let dirty = try #require(store.openTab(url: URL(string: "https://draft.example.com")!, kind: .today))
			let clean = try #require(store.openTab(url: URL(string: "https://swift.org")!, kind: .today))
			#expect(store.todayTabs(in: spaceID).count == 3)

			// Partial unload guard blocks only `dirty`: clean tabs close & enter undo, dirty stays open.
			store.confirmUnloadTabs = { ids, partial, commit in
				#expect(partial)
				commit(Set(ids).subtracting([dirty.id]))
			}
			store.removeTabsAfterConfirmingUnload(store.todayTabs(in: spaceID), partial: true, in: spaceID)
			#expect(store.todayTabs(in: spaceID).map(\.id) == [dirty.id])
			#expect(store.tabs[id: pinned.id] != nil && store.tabs[id: clean.id] == nil)
			if case let .restoreTabs(batch, _) = store.undoActions.last {
				#expect(!batch.map(\.id).contains(dirty.id))
				#expect(batch.map(\.id).contains(clean.id))
			} else {
				Issue.record("Expected restoreTabs entry in undoActions")
			}

			// Undo restores closed Today tabs; ungated Clear Today archives all Today tabs while keeping pinned.
			#expect(store.undoLastClose().count == 2)
			#expect(store.todayTabs(in: spaceID).count == 3)
			store.confirmUnloadTabs = nil
			#expect(store.clearToday(in: spaceID).count == 3)
			#expect(store.todayTabs(in: spaceID).isEmpty && store.pinnedTabs(in: spaceID, folderID: nil).count == 1)
			#expect(store.undoLastClose().count == 3)
		}

		@Test func `Profiles share favorites across spaces, isolate across profiles, and guard deletion while in use`() throws {
			let store = BrowserStore()
			let personalID = try #require(store.activeProfile?.id)
			_ = try store.openTab(url: #require(URL(string: "https://mail.example.com")), kind: .favorite)
			let sideSpace = try #require(store.createSpace(name: "Side", profileID: personalID))
			#expect(store.favorites(for: sideSpace.profileID).count == 1)

			let work = store.createProfile(name: "Work")
			let workSpace = try #require(store.createSpace(name: "Work", theme: SpaceTheme.presetPages[3].presets[7], profileID: work.id))
			#expect(store.favorites(for: workSpace.profileID).isEmpty)
			#expect(!store.canDeleteProfile(work.id) && !store.deleteProfile(work.id))

			let unused = store.createProfile(name: "Temp")
			#expect(store.canDeleteProfile(unused.id) && store.deleteProfile(unused.id))
			#expect(store.profiles[id: unused.id] == nil)
		}

		@Test func `Nested folders, profile migration, and space deletion maintain tab hierarchy and undo integrity`() throws {
			let store = BrowserStore()
			let personal = try #require(store.activeProfile)
			let work = store.createProfile(name: "Work")
			let homeSpace = try #require(store.activeSpace)
			let workSpace = try #require(store.createSpace(name: "Work", profileID: work.id))

			var invalidated: [(UUID, UUID)] = []
			var deletedProfiles: [UUID] = []
			store.onTabsInvalidated = { invalidated.append(contentsOf: $0) }
			store.onProfileDeleted = { deletedProfiles.append($0) }

			// Dragging a Today tab into a nested folder promotes it to pinned with pinnedURL; undo survives folder deletion.
			let parent = try #require(store.createFolder(name: "Docs", in: workSpace.id))
			let child = try #require(store.createFolder(name: "Swift", in: workSpace.id, parentFolderID: parent.id))
			let tab = try #require(store.openTab(url: URL(string: "https://swift.org")!, kind: .today, in: workSpace.id))
			store.moveTab(tab.id, toKind: .pinned, spaceID: workSpace.id, folderID: child.id, at: 0)
			#expect(store.tabs[id: tab.id]?.kind == .pinned && store.tabs[id: tab.id]?.folderID == child.id && store.tabs[id: tab.id]?.pinnedURL == "https://swift.org")

			_ = store.closeTab(tab.id, forceDelete: true)
			store.deleteFolder(child.id)
			#expect(store.undoLastClose().count == 1 && store.tabs[id: tab.id]?.folderID == nil)

			// Migrating space profile updates its tabs and emits old profile IDs for WebView invalidation.
			let spaceTab = try #require(store.openTab(url: URL(string: "https://work.example.com")!, in: workSpace.id))
			invalidated.removeAll()
			store.updateSpace(workSpace.id, profileID: personal.id)
			#expect(store.tabs[id: spaceTab.id]?.profileID == personal.id && store.tabs[id: tab.id]?.profileID == personal.id)
			#expect(invalidated.contains { $0.0 == spaceTab.id && $0.1 == work.id })

			// Deleting a space prunes its undo entries and invalidates remaining tabs.
			_ = store.closeTab(spaceTab.id, forceDelete: true)
			invalidated.removeAll()
			store.deleteSpace(workSpace.id)
			#expect(!store.hasClosedTabsToUndo && invalidated.contains { $0.0 == tab.id } && store.activeSpaceID == homeSpace.id)
			#expect(store.deleteProfile(work.id))
			expectNoDifference(deletedProfiles, [work.id])
		}

		@Test func `History indexes FTS5 and substrings, syncs titles without clobbering, and scopes deletion per profile`() throws {
			let clock = LockIsolated(testBaseDate)
			try withDependencies {
				$0.date = .init { clock.value }
			} operation: {
				let store = BrowserStore()
				let personal = try #require(store.activeProfile)
				let personalTab = try #require(store.openTab(url: URL(string: "https://example.com")!))
				let work = store.createProfile(name: "Work")
				let workSpace = try #require(store.createSpace(name: "Work", profileID: work.id))
				let workTab = try #require(store.openTab(url: URL(string: "https://linear.app")!, in: workSpace.id))

				let perfURL = URL(string: "https://webkit.org/blog/internal-endpoint")!
				store.recordNavigation(tabID: personalTab.id, url: perfURL, title: "WebKit Speedometer Tuning")
				store.recordNavigation(tabID: personalTab.id, url: perfURL, title: "WebKit Speedometer Tuning")
				let ftsHits = store.searchHistory("speedo", profileID: personal.id)
				#expect(ftsHits.count == 1 && ftsHits.first?.visitCount == 2)
				#expect(store.searchHistory("dpoint", profileID: personal.id).contains { $0.url == perfURL.absoluteString })

				// Title update syncs without bumping visitCount/visitedAt; nil-title reload preserves title.
				let commitTime = testBaseDate.addingTimeInterval(120)
				let exampleURL = URL(string: "https://example.com/")!
				clock.setValue(commitTime)
				store.recordNavigation(tabID: personalTab.id, url: exampleURL, title: "", recordHistory: true)
				#expect(store.searchHistory("example.com", profileID: personal.id).first?.title == "example.com")

				clock.setValue(testBaseDate.addingTimeInterval(125))
				store.updateTabTitle(personalTab.id, title: "Example Domain")
				let afterTitle = try #require(store.searchHistory("Example Domain", profileID: personal.id).first)
				#expect(afterTitle.visitCount == 1 && afterTitle.visitedAt == commitTime && store.tabs[id: personalTab.id]?.lastNavigatedAt == commitTime)

				let reloadTime = testBaseDate.addingTimeInterval(200)
				clock.setValue(reloadTime)
				store.recordNavigation(tabID: personalTab.id, url: exampleURL, title: nil, recordHistory: true)
				let afterReload = try #require(store.searchHistory("Example Domain", profileID: personal.id).first)
				#expect(afterReload.title == "Example Domain" && afterReload.visitCount == 2 && afterReload.visitedAt == reloadTime)

				// Deletion stays strictly scoped to one profile.
				store.recordNavigation(tabID: workTab.id, url: URL(string: "https://linear.app/issues")!, title: "Linear")
				store.deleteHistoryVisit(afterReload.id)
				#expect(store.searchHistory("", profileID: personal.id).count == 1)
				store.clearHistory(for: personal.id)
				#expect(store.searchHistory("", profileID: personal.id).isEmpty && store.searchHistory("", profileID: work.id).count == 1)
			}
		}

		@Test func `Auto-archive respects per-profile hours, exemptions, and zero-hour disable`() throws {
			let clock = LockIsolated(testBaseDate)
			try withDependencies {
				$0.date = .init { clock.value }
			} operation: {
				let store = BrowserStore()
				let personalID = try #require(store.activeProfile?.id)
				let personalSpaceID = try #require(store.activeSpaceID)
				let activeOld = try #require(store.openTab(url: URL(string: "https://active.example.com")!, kind: .today, select: true))
				let work = store.createProfile(name: "Work")
				let workSpace = try #require(store.createSpace(name: "Work", profileID: work.id))

				store.updateProfile(personalID, autoArchiveHours: 12)
				store.updateProfile(work.id, autoArchiveHours: 48)
				store.selectSpace(personalSpaceID)

				let oldToday = try #require(store.openTab(url: URL(string: "https://old.example.com")!, kind: .today, select: false))
				let exemptToday = try #require(store.openTab(url: URL(string: "https://audio.example.com")!, kind: .today, select: false))
				let pinned = try #require(store.openTab(url: URL(string: "https://pin.example.com")!, kind: .pinned, select: false))
				let favorite = try #require(store.openTab(url: URL(string: "https://fav.example.com")!, kind: .favorite, select: false))
				let workOld = try #require(store.openTab(url: URL(string: "https://work.example.com")!, kind: .today, in: workSpace.id, select: false))

				clock.setValue(testBaseDate.addingTimeInterval(15 * 3600))
				let freshToday = try #require(store.openTab(url: URL(string: "https://fresh.example.com")!, kind: .today, select: false))

				expectNoDifference(store.archiveExpiredTodayTabs(exemptIDs: [exemptToday.id]), [oldToday.id])
				for kept in [activeOld.id, exemptToday.id, pinned.id, favorite.id, freshToday.id, workOld.id] {
					#expect(store.tabs[id: kept] != nil)
				}
				#expect(try store.database?.read { try TabRecord.find(oldToday.id).fetchOne($0) } == nil)

				// Zero autoArchiveHours disables archiving completely.
				store.updateProfile(personalID, autoArchiveHours: 0)
				store.updateProfile(work.id, autoArchiveHours: 0)
				clock.setValue(testBaseDate.addingTimeInterval(100 * 3600))
				#expect(store.archiveExpiredTodayTabs().isEmpty)
			}
		}

		@Test func `Per-site settings normalize host case, isolate per profile, and track requested permissions`() throws {
			let store = BrowserStore()
			let personalID = try #require(store.activeProfile?.id)
			let workID = store.createProfile(name: "Work").id

			#expect(store.isAdblockEnabled(for: "example.com", profileID: personalID))
			#expect(!store.toggleAdblock(for: "Example.COM", profileID: personalID))
			#expect(!store.isAdblockEnabled(for: "example.com", profileID: personalID))
			#expect(store.isAdblockEnabled(for: "example.com", profileID: workID))

			store.setSitePermission(.camera, to: .granted, for: "MEET.example.com", profileID: personalID)
			store.setSitePermission(.microphone, to: .denied, for: "meet.example.com", profileID: personalID)
			let requested = store.requestedSitePermissions(for: "meet.example.com", profileID: personalID)
			expectNoDifference(requested.map(\.kind), [.camera, .microphone])
			expectNoDifference(requested.map(\.permission), [.granted, .denied])
			#expect(store.requestedSitePermissions(for: "meet.example.com", profileID: workID).isEmpty)

			#expect(!store.toggleAutoPictureInPicture(for: "meet.example.com", profileID: personalID))
			#expect(store.isAutoPictureInPictureEnabled(for: "meet.example.com", profileID: workID))

			store.setTranslationSuppressed(true, for: "APPLE.COM", profileID: personalID)
			#expect(store.isTranslationSuppressed(for: "apple.com", profileID: personalID))
			#expect(!store.isTranslationSuppressed(for: "apple.com", profileID: workID))
		}

		@Test func `primaryNowPlaying excludes active tab, prefers playing background tabs, and clears on close`() throws {
			let store = BrowserStore()
			let first = try #require(store.openTab(url: URL(string: "https://music.example.com")!, title: "Music"))
			let second = try #require(store.openTab(url: URL(string: "https://video.example.com")!, title: "Video"))
			let third = try #require(store.openTab(url: URL(string: "https://docs.example.com")!, title: "Docs"))

			store.updateRuntimeState(for: first.id) { $0.nowPlaying = MediaMetadata(title: "A"); $0.isAudioPlaying = false }
			#expect(store.primaryNowPlaying?.tabID == first.id)

			store.updateRuntimeState(for: second.id) { $0.nowPlaying = MediaMetadata(title: "B"); $0.isAudioPlaying = true }
			#expect(store.primaryNowPlaying?.tabID == second.id)

			store.selectTab(second.id)
			#expect(store.primaryNowPlaying?.tabID == first.id)

			store.selectTab(third.id)
			_ = store.closeTab(second.id)
			#expect(store.runtimeStates[second.id] == nil && store.primaryNowPlaying?.tabID == first.id)

			store.selectTab(first.id)
			#expect(store.primaryNowPlaying == nil)
		}

		@Test func `Private BrowserStore stays in memory, skips history, supports undo, and preserves main lastActiveSpaceID`() throws {
			let mainStore = BrowserStore()
			try mainStore.selectSpace(#require(mainStore.activeSpaceID))
			let savedSpaceBefore = mainStore.lastActiveSpaceID

			let emptyPrivate = BrowserStore.makePrivate()
			#expect(emptyPrivate.isPrivate && emptyPrivate.tabs.isEmpty && emptyPrivate.activeTabID == nil)

			let privateStore = try BrowserStore.makePrivate(initialURL: #require(URL(string: "https://private.example.com")))
			let pid = try #require(privateStore.activeProfile?.id)
			let second = try #require(privateStore.openTab(url: URL(string: "https://secret.example.org")!, kind: .today, select: true))
			try privateStore.recordNavigation(tabID: second.id, url: #require(URL(string: "https://secret.example.org/docs")), title: "Secret")
			privateStore.setTranslationSuppressed(true, for: "lemonde.fr", profileID: pid)

			#expect(privateStore.isTranslationSuppressed(for: "lemonde.fr", profileID: pid))
			#expect(privateStore.searchHistory("secret").isEmpty && mainStore.searchHistory("secret").isEmpty)
			#expect(mainStore.tabs.isEmpty && mainStore.lastActiveSpaceID == savedSpaceBefore)

			_ = privateStore.closeTab(second.id)
			#expect(privateStore.tabs.count == 1 && privateStore.undoLastClose().count == 1 && privateStore.tabs.count == 2)
		}

		@Test func `Tab actions handle custom rename, duplicate, archive below, and cross-profile moveToSpace`() throws {
			let store = BrowserStore()
			let homeSpace = try #require(store.activeSpace)
			let workProfile = store.createProfile(name: "Work")
			let sameProfileSpace = try #require(store.createSpace(name: "Research", profileID: homeSpace.profileID))
			let otherProfileSpace = try #require(store.createSpace(name: "Work", profileID: workProfile.id))
			store.selectSpace(homeSpace.id)

			let first = try #require(store.openTab(url: URL(string: "https://example.com")!, title: "Example"))
			let second = try #require(store.openTab(url: URL(string: "https://apple.com")!, title: "Apple"))
			let third = try #require(store.openTab(url: URL(string: "https://swift.org")!, title: "Swift"))

			store.renameTab(second.id, customTitle: "  My Apple Tab  ")
			try store.recordNavigation(tabID: second.id, url: #require(URL(string: "https://apple.com/mac")), title: "Mac - Apple")
			#expect(store.tabs[id: second.id]?.displayTitle == "My Apple Tab")
			store.renameTab(second.id, customTitle: "   ")
			#expect(store.tabs[id: second.id]?.displayTitle == "Mac - Apple")

			let dup = try #require(store.duplicateTab(second.id))
			expectNoDifference(store.todayTabs(in: homeSpace.id).map(\.id), [third.id, second.id, dup.id, first.id])

			#expect(store.tabsBelow(first.id).isEmpty)
			expectNoDifference(store.archiveTabsBelow(second.id), [dup.id, first.id])
			_ = store.undoLastClose()
			expectNoDifference(store.todayTabs(in: homeSpace.id).map(\.id), [third.id, second.id, dup.id, first.id])

			// Opening a standalone Today tab inserts at the top, opening from a Today tab inserts right below it, and CMD+Z restores to original position.
			_ = store.closeTab(second.id)
			let fourth = try #require(store.openTab(url: URL(string: "https://webkit.org")!, title: "WebKit"))
			expectNoDifference(store.todayTabs(in: homeSpace.id).map(\.id), [fourth.id, third.id, dup.id, first.id])
			let fromThird = try #require(store.openTab(url: URL(string: "https://swift.org/blog")!, title: "Swift Blog", insertAfter: third.id, select: false))
			expectNoDifference(store.todayTabs(in: homeSpace.id).map(\.id), [fourth.id, third.id, fromThird.id, dup.id, first.id])
			_ = store.closeTab(fromThird.id)
			_ = store.undoLastClose() // restores fromThird
			_ = store.undoLastClose() // restores second
			expectNoDifference(store.todayTabs(in: homeSpace.id).map(\.id), [fourth.id, third.id, second.id, fromThird.id, dup.id, first.id])
			_ = store.closeTab(fromThird.id)

			// Same-profile vs cross-profile moveToSpace; moving a background tab preserves source activeTabID.
			store.selectTab(dup.id)
			#expect(!store.moveTabToSpace(dup.id, spaceID: sameProfileSpace.id))
			#expect(store.activeSpaceID == sameProfileSpace.id && store.activeTabID == dup.id && store.spaces[id: homeSpace.id]?.activeTabID == first.id)

			#expect(store.moveTabToSpace(dup.id, spaceID: otherProfileSpace.id))
			#expect(store.tabs[id: dup.id]?.profileID == workProfile.id && store.spaces[id: sameProfileSpace.id]?.activeTabID == nil)

			store.selectSpace(homeSpace.id)
			_ = store.moveTabToSpace(third.id, spaceID: sameProfileSpace.id)
			#expect(store.activeSpaceID == sameProfileSpace.id && store.activeTabID == third.id && store.spaces[id: homeSpace.id]?.activeTabID == first.id)
		}

		@Test func `recentTabs returns up to 5 MRU tabs in space with active first`() throws {
			let store = BrowserStore()
			let homeSpace = try #require(store.activeSpace)
			let otherSpace = try #require(store.createSpace(name: "Other"))
			_ = try #require(store.openTab(url: URL(string: "https://other.example")!, in: otherSpace.id))
			store.selectSpace(homeSpace.id)

			let first = try #require(store.openTab(url: URL(string: "https://first.example")!, kind: .today, in: homeSpace.id))
			let fav = try #require(store.openTab(url: URL(string: "https://fav.example")!, kind: .favorite, in: homeSpace.id))
			let folder = try #require(store.createFolder(name: "Docs", in: homeSpace.id))
			let pinnedInFolder = try #require(store.openTab(url: URL(string: "https://docs.example")!, kind: .pinned, in: homeSpace.id, folderID: folder.id))
			let pinnedRoot = try #require(store.openTab(url: URL(string: "https://pin.example")!, kind: .pinned, in: homeSpace.id))
			let todayA = try #require(store.openTab(url: URL(string: "https://a.example")!, kind: .today, in: homeSpace.id))
			let todayB = try #require(store.openTab(url: URL(string: "https://b.example")!, kind: .today, in: homeSpace.id))

			for id in [first.id, fav.id, pinnedInFolder.id, todayA.id, pinnedRoot.id, todayB.id] {
				store.selectTab(id)
			}
			expectNoDifference(store.recentTabs(in: homeSpace.id, limit: 5).map(\.id), [todayB.id, pinnedRoot.id, todayA.id, pinnedInFolder.id, fav.id])

			store.selectTab(pinnedRoot.id)
			let bgTab = try #require(store.openTab(url: URL(string: "https://bg.example")!, kind: .today, in: homeSpace.id, select: false))
			#expect(store.recentTabs(in: homeSpace.id, limit: 5).first?.id == pinnedRoot.id)
			#expect(!store.recentTabs(in: otherSpace.id, limit: 5).contains { $0.id == bgTab.id })
		}

		@Test func `Agent tabs stay ephemeral, excluded from user lists and history, and drive sidebar indicator`() throws {
			let store = BrowserStore()
			let spaceID = try #require(store.activeSpaceID)
			let profileID = try #require(store.activeProfile?.id)
			let userTab = try #require(store.openTab(url: URL(string: "https://user.example/")!, title: "User Tab"))
			let agentTab = try #require(store.openTab(url: URL(string: "https://example.com/")!, title: "Agent 1", kind: .agent, select: true))

			#expect(store.activeTabID == userTab.id && store.activeSpace?.activeTabID == userTab.id)
			#expect(!store.todayTabs(in: spaceID).contains { $0.id == agentTab.id })
			#expect(!store.orderedNavigableTabs(in: spaceID).contains { $0.id == agentTab.id })
			expectNoDifference(store.agentTabs.map(\.id), [agentTab.id])

			try store.recordNavigation(tabID: agentTab.id, url: #require(URL(string: "https://agent-only.example/secret")), title: "Secret", recordHistory: true)
			#expect(store.searchHistory("agent-only", limit: 10, profileID: profileID).isEmpty)

			store.selectTab(agentTab.id)
			#expect(store.activeTabID == agentTab.id && store.activeSpace?.activeTabID == userTab.id)

			// Reloading from SQLite drops ephemeral agent tabs while keeping user tabs.
			let reloaded = BrowserStore(database: store.database)
			#expect(reloaded.tabs[id: userTab.id] != nil && reloaded.tabs[id: agentTab.id] == nil && reloaded.agentTabs.isEmpty)

			_ = store.clearToday(in: spaceID)
			#expect(store.tabs[id: agentTab.id] != nil)

			store.beginAgentActivity(tabID: agentTab.id, status: "Opening…", agentName: "Codex")
			#expect(store.sidebarAgentIndicatorLabel == "Codex" && store.agentActivities[agentTab.id]?.isAtWork(at: testBaseDate) == true)

			let agentTab2 = try #require(store.openTab(url: URL(string: "https://docs.example.org/")!, kind: .agent, select: false))
			store.beginAgentActivity(tabID: agentTab2.id, status: "Reading…", agentName: "Claude")
			#expect(store.sidebarAgentIndicatorLabel == "2 agents")

			_ = store.closeTab(agentTab.id, forceDelete: true)
			#expect(store.agentActivities[agentTab.id] == nil && store.sidebarAgentIndicatorLabel == "Claude")
			_ = store.closeTab(agentTab2.id, forceDelete: true)
			#expect(store.sidebarAgentIndicatorLabel == nil)
		}

		@Test func `createSpace insertAfter places new space immediately after anchor and persists order`() throws {
			let store = BrowserStore()
			let first = try #require(store.activeSpace)
			let last = try #require(store.createSpace(name: "Last"))
			expectNoDifference(store.spaces.map(\.id), [first.id, last.id])

			let middle = try #require(store.createSpace(name: "Middle", theme: SpaceTheme.presetPages[0].presets[7], insertAfter: first.id))
			#expect(middle.iconName == "🌐")
			#expect(store.activeSpaceID == middle.id)
			expectNoDifference(store.spaces.map(\.id), [first.id, middle.id, last.id])
			expectNoDifference(store.spaces.map(\.sortOrder), [0, 1, 2])

			let reloaded = BrowserStore(database: store.database)
			expectNoDifference(reloaded.spaces.map(\.id), [first.id, middle.id, last.id])
			expectNoDifference(reloaded.spaces.map(\.sortOrder), [0, 1, 2])
		}

		@Test func `SidebarViewController New Space lifecycle manages draft palette, profile list, and cancel state`() throws {
			let store = BrowserStore()
			let first = try #require(store.activeSpace)
			let second = try #require(store.createSpace(name: "Second", theme: SpaceTheme.presetPages[3].presets[7]))
			store.selectSpace(first.id)

			let sidebar = SidebarViewController(store: store, adblockManager: AdblockManager())
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 228, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()

			#expect(!sidebar.isCreatingSpace)
			#expect(sidebar.effectivePalette == first.palette)

			sidebar.presentNewSpace()
			#expect(sidebar.isCreatingSpace)
			#expect(sidebar.preventsHoverSidebarCollapse)
			#expect(sidebar.effectivePalette != first.palette)
			#expect(sidebar.canStepFromNewSpace(delta: -1))
			#expect(sidebar.canStepFromNewSpace(delta: 1))

			// Adding a profile does not auto-select it in the open New Space form.
			let initialProfileID = try #require(store.activeProfile?.id)
			let addedProfile = store.createProfile(name: "Work")
			#expect(store.profiles[id: addedProfile.id] != nil)
			let newSpaceDraft = try #require(sidebar.activeNewSpaceDraft)
			#expect(newSpaceDraft.selectedProfileID == initialProfileID)
			let profileRow = try #require(newSpaceDraft.profileRowAnchor)
			let profilePill = try #require(newSpaceDraft.profilePillAnchor)
			#expect(abs(profileRow.bounds.height - 36) <= 1)
			#expect(profileRow.bounds.width >= 200)
			#expect(abs(profilePill.bounds.height - 24) <= 1)
			#expect(profilePill.bounds.width > 30 && profilePill.bounds.width < profileRow.bounds.width)

			// Canceling to the second space exits New Space and selects that space cleanly.
			sidebar.cancelNewSpace(to: second.id, animated: false)
			#expect(!sidebar.isCreatingSpace)
			#expect(!sidebar.preventsHoverSidebarCollapse)
			#expect(store.activeSpaceID == second.id)
			#expect(sidebar.effectivePalette == second.palette)

			// Re-entering from first space and committing creates a space at index 1 with 🌐 default icon.
			store.selectSpace(first.id)
			sidebar.presentNewSpace()
			let secondDraft = try #require(sidebar.activeNewSpaceDraft)
			#expect(secondDraft.trimmedName == nil)
			secondDraft.name = "Projects"
			secondDraft.submitCreate()
			#expect(!sidebar.isCreatingSpace)
			#expect(store.spaces.map(\.name) == ["Personal", "Projects", "Second"])
			#expect(store.activeSpace?.name == "Projects")
			#expect(store.activeSpace?.iconName == "🌐")
		}

		@Test(.dependency(\.continuousClock, ContinuousClock()))
		func `SidebarViewController switches to compact toolbar with overflow menu when narrow`() async throws {
			#expect(SidebarContainerController.minSidebarWidth == 164)
			#expect(SidebarContainerController.defaultSidebarWidth == 228)
			#expect(SidebarContainerController.maxSidebarWidth == 500)

			let store = BrowserStore()
			let sidebar = SidebarViewController(store: store, adblockManager: AdblockManager())
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 222, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()

			let buttons = sidebar.view.recursiveSubviews.compactMap { $0 as? HoverIconButton }
			let toggleButton = try #require(buttons.first { $0.toolTip == "Toggle Sidebar (⌘S)" })
			let backButton = try #require(buttons.first { $0.toolTip == "Back (⌘[)" })
			let forwardButton = try #require(buttons.first { $0.toolTip == "Forward (⌘])" })
			let reloadButton = try #require(buttons.first { $0.toolTip == "Reload (⌘R)" })
			let moreButton = try #require(buttons.first { $0.toolTip == "More" })

			#expect(!sidebar.isCompactToolbar)
			#expect(!toggleButton.isHidden && !reloadButton.isHidden && moreButton.isHidden)
			#expect(backButton.bounds.size == NSSize(width: 32, height: 32))
			#expect(forwardButton.bounds.size == NSSize(width: 32, height: 32))
			#expect(sidebar.view.convert(backButton.bounds, from: backButton).minX >= sidebar.view.convert(toggleButton.bounds, from: toggleButton).maxX)

			// One point narrower, backButton would touch sidebarToggleButton — switch to compact toolbar.
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 221, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()
			#expect(sidebar.isCompactToolbar)

			// At minimum 164pt width, back/forward/more shrink to 26pt and stay within bounds.
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 164, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()
			#expect(sidebar.isCompactToolbar)
			#expect(toggleButton.isHidden && reloadButton.isHidden && !moreButton.isHidden)
			#expect(backButton.bounds.size == NSSize(width: 26, height: 26))
			#expect(forwardButton.bounds.size == NSSize(width: 26, height: 26))
			#expect(moreButton.bounds.size == NSSize(width: 26, height: 26))
			#expect(sidebar.view.convert(moreButton.bounds, from: moreButton).maxX <= 164)

			// Widening back restores regular toolbar controls and sizing.
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 228, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()
			#expect(!sidebar.isCompactToolbar)
			#expect(!toggleButton.isHidden && !reloadButton.isHidden && moreButton.isHidden)
			#expect(backButton.bounds.size == NSSize(width: 32, height: 32))
			#expect(forwardButton.bounds.size == NSSize(width: 32, height: 32))

			// Verify real window traffic-light alignment and MainWindowController menu validation.
			try await withMainWindow(store: BrowserStore.makePrivate()) { controller, _, window in
				let openMenu = controller.sidebarController.makeToolbarOverflowMenu()
				openMenu.update()
				#expect(openMenu.items.map(\.title) == ["Hide Sidebar", "Reload"])
				#expect(openMenu.items[0].isEnabled && openMenu.items[0].keyEquivalent == "s")
				#expect(!openMenu.items[1].isEnabled && openMenu.items[1].keyEquivalent == "r")

				controller.sidebarLayout.toggle(canAnimate: false)
				let collapsedMenu = controller.sidebarController.makeToolbarOverflowMenu()
				collapsedMenu.update()
				#expect(collapsedMenu.items[0].title == "Show Sidebar")

				controller.sidebarLayout.toggle(canAnimate: false)
				let zoom = try #require(window.standardWindowButton(.zoomButton))
				let zoomMaxX = controller.sidebarController.view.convert(zoom.bounds, from: zoom).maxX
				#expect(!controller.sidebarController.isCompactToolbar)
				#expect(zoomMaxX + 82 + 6 <= SidebarContainerController.minSidebarWidth)

				// Dragging resizeHandle resizes & clamps width; double-clicking restores default width and ignores post-click drag jitter.
				let handle = controller.sidebarLayout.resizeHandle
				let handleCenter = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
				let dragStart = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: handleCenter, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
				let dragToNarrow = try #require(NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 100, y: handleCenter.y), modifierFlags: [], timestamp: 0.01, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
				let dragEnd = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 100, y: handleCenter.y), modifierFlags: [], timestamp: 0.02, windowNumber: window.windowNumber, context: nil, eventNumber: 3, clickCount: 1, pressure: 0))
				handle.mouseDown(with: dragStart)
				handle.mouseDragged(with: dragToNarrow)
				handle.mouseUp(with: dragEnd)
				controller.backgroundView.layoutSubtreeIfNeeded()
				#expect(controller.sidebarController.view.bounds.width == SidebarContainerController.minSidebarWidth)
				#expect(controller.sidebarController.isCompactToolbar)

				let doubleClick = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 164, y: handleCenter.y), modifierFlags: [], timestamp: 0.1, windowNumber: window.windowNumber, context: nil, eventNumber: 4, clickCount: 2, pressure: 1))
				let jitter = try #require(NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 170, y: handleCenter.y), modifierFlags: [], timestamp: 0.11, windowNumber: window.windowNumber, context: nil, eventNumber: 5, clickCount: 2, pressure: 1))
				let release = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 170, y: handleCenter.y), modifierFlags: [], timestamp: 0.12, windowNumber: window.windowNumber, context: nil, eventNumber: 6, clickCount: 2, pressure: 0))
				handle.mouseDown(with: doubleClick)
				handle.mouseDragged(with: jitter)
				handle.mouseUp(with: release)
				controller.backgroundView.layoutSubtreeIfNeeded()
				#expect(controller.sidebarController.view.bounds.width == SidebarContainerController.defaultSidebarWidth)
				#expect(!controller.sidebarController.isCompactToolbar)
			}
		}

		@Test(.dependency(\.continuousClock, ContinuousClock()))
		func `TrafficLightBarAligner and sidebar fullscreen lifecycle handle reparented titlebar buttons without layout loops`() async throws {
			final class ReparentableTrafficLightWindow: NSWindow {
				var overrideStyleMask: NSWindow.StyleMask?
				var reparentedButtons: [NSWindow.ButtonType: NSButton] = [:]

				override var styleMask: NSWindow.StyleMask {
					get { overrideStyleMask ?? super.styleMask }
					set { super.styleMask = newValue }
				}

				override func standardWindowButton(_ b: NSWindow.ButtonType) -> NSButton? {
					reparentedButtons[b] ?? super.standardWindowButton(b)
				}
			}

			let initialFrame = NSRect(x: 40, y: 40, width: 900, height: 600)
			let window = ReparentableTrafficLightWindow(
				contentRect: initialFrame,
				styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
				backing: .buffered,
				defer: false
			)
			let toolbar = NSToolbar(identifier: "MosaicFullScreenTestToolbar")
			toolbar.displayMode = .iconOnly
			window.toolbar = toolbar
			window.toolbarStyle = .unifiedCompact

			let store = BrowserStore.makePrivate()
			let sidebar = SidebarViewController(store: store, adblockManager: AdblockManager())
			let bg = SpaceTintBackgroundView(frame: NSRect(origin: .zero, size: initialFrame.size))
			window.contentView = bg
			let contentHost = NSView()
			let layout = SidebarContainerController(isPrivate: true)
			layout.install(in: bg, window: window, contentHost: contentHost, sidebarView: sidebar.view)
			let overlay = PageOverlayView()
			contentHost.mountAutoresizing(overlay)
			hideTestWindow(window)
			defer { window.orderOut(nil) }
			let initialSize = window.frame.size

			window.layoutIfNeeded()
			let toggleButton = try #require(sidebar.view.recursiveSubviews.compactMap { $0 as? HoverIconButton }.first { $0.toolTip == "Toggle Sidebar (⌘S)" })
			let windowedLeading = sidebar.view.convert(toggleButton.bounds, from: toggleButton).minX
			#expect(windowedLeading >= 78)
			#expect(window.frame.size == initialSize)

			// Simulate macOS full screen moving traffic lights into NSToolbarFullScreenWindow (a different NSWindow).
			let fsTitlebarWindow = NSWindow(contentRect: NSRect(x: 0, y: 1400, width: 900, height: 38), styleMask: [.borderless], backing: .buffered, defer: false)
			let fsClose = NSButton(frame: NSRect(x: 14, y: 12, width: 14, height: 14))
			let fsZoom = NSButton(frame: NSRect(x: 54, y: 12, width: 14, height: 14))
			fsTitlebarWindow.contentView?.addSubviews(fsClose, fsZoom)
			window.reparentedButtons = [.closeButton: fsClose, .zoomButton: fsZoom]

			sidebar.view.needsLayout = true
			window.layoutIfNeeded()
			let fsFrame = sidebar.view.convert(toggleButton.bounds, from: toggleButton)
			#expect(abs(fsFrame.minX - 6) < 1)
			#expect(abs((sidebar.view.bounds.maxY - fsFrame.maxY) - 7) < 1)
			#expect(window.frame.size == initialSize)

			// Full-screen styleMask also uses fullscreen offsets even if buttons are still reported inside the window.
			window.reparentedButtons = [:]
			window.overrideStyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView, .fullScreen]
			sidebar.view.needsLayout = true
			window.layoutIfNeeded()
			#expect(abs(sidebar.view.convert(toggleButton.bounds, from: toggleButton).minX - 6) < 1)
			#expect(window.frame.size == initialSize)

			// Transiently mispositioned close button near y = 0 inside the same window is ignored instead of looping.
			let bottomClose = NSButton(frame: NSRect(x: 14, y: 0, width: 14, height: 14))
			bg.addSubview(bottomClose)
			window.overrideStyleMask = nil
			window.reparentedButtons = [.closeButton: bottomClose]
			sidebar.view.needsLayout = true
			window.layoutIfNeeded()
			#expect(window.frame.size == initialSize)
			bottomClose.removeFromSuperview()

			// Exiting full screen restores windowed traffic-light alignment.
			window.reparentedButtons = [:]
			sidebar.view.needsLayout = true
			window.layoutIfNeeded()
			#expect(abs(sidebar.view.convert(toggleButton.bounds, from: toggleButton).minX - windowedLeading) < 1)
			#expect(window.frame.size == initialSize)

			// A zero-height close button inside the same window is ignored instead of snapping to fullscreen leading.
			let zeroClose = NSButton(frame: .zero)
			bg.addSubview(zeroClose)
			window.reparentedButtons = [.closeButton: zeroClose]
			sidebar.view.needsLayout = true
			window.layoutIfNeeded()
			#expect(abs(sidebar.view.convert(toggleButton.bounds, from: toggleButton).minX - windowedLeading) < 1)
			zeroClose.removeFromSuperview()
			window.reparentedButtons = [:]

			// Fullscreen transitions keep system traffic lights visible even when the sidebar is collapsed.
			try await withMainWindow(store: BrowserStore.makePrivate()) { controller, _, mainWindow in
				controller.sidebarLayout.toggle(canAnimate: false)
				#expect(controller.sidebarLayout.isSidebarCollapsed)
				#expect(mainWindow.trafficLightButtons.allSatisfy { $0.isHidden })

				controller.windowWillEnterFullScreen(Notification(name: NSWindow.willEnterFullScreenNotification, object: mainWindow))
				#expect(mainWindow.trafficLightButtons.allSatisfy { !$0.isHidden && $0.alphaValue == 1 && $0.appearance == nil })

				// Toggling sidebar while entering/in full screen never re-hides the fullscreen titlebar buttons.
				controller.sidebarLayout.toggle(canAnimate: false)
				controller.sidebarLayout.toggle(canAnimate: false)
				#expect(mainWindow.trafficLightButtons.allSatisfy { !$0.isHidden && $0.alphaValue == 1 })

				controller.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification, object: mainWindow))
				#expect(mainWindow.trafficLightButtons.allSatisfy { $0.isHidden })
				#expect(mainWindow.trafficLightButtons.allSatisfy { $0.appearance != nil })
			}
		}

		@Test func `Collapsed sidebar hover uses expanding edge zone, dual 80ms/150ms timers, fullscreen guard, and 75pt exit tolerance`() async {
			let clock = TestClock()
			let size = NSSize(width: 1200, height: 800)

			// Activation geometry expands from [0, 6] to [-20, 15] once armed; keep-open adds 5pt margin + 75pt tolerance.
			#expect(SidebarHoverTracker.isInActivationRegion(NSPoint(x: 6, y: 400), windowSize: size, isArmed: false))
			#expect(!SidebarHoverTracker.isInActivationRegion(NSPoint(x: 7, y: 400), windowSize: size, isArmed: false))
			#expect(!SidebarHoverTracker.isInActivationRegion(NSPoint(x: -5, y: 400), windowSize: size, isArmed: false))
			#expect(SidebarHoverTracker.isInActivationRegion(NSPoint(x: 15, y: 400), windowSize: size, isArmed: true))
			#expect(SidebarHoverTracker.isInActivationRegion(NSPoint(x: -20, y: 400), windowSize: size, isArmed: true))
			#expect(!SidebarHoverTracker.isInActivationRegion(NSPoint(x: 16, y: 400), windowSize: size, isArmed: true))
			#expect(!SidebarHoverTracker.isInActivationRegion(NSPoint(x: -21, y: 400), windowSize: size, isArmed: true))
			#expect(SidebarHoverTracker.isInKeepOpenRegion(NSPoint(x: 308, y: 400), windowSize: size, sidebarWidth: 228))
			#expect(!SidebarHoverTracker.isInKeepOpenRegion(NSPoint(x: 309, y: 400), windowSize: size, sidebarWidth: 228))

			await withDependencies { $0.continuousClock = clock } operation: {
				let bg = NSView(frame: NSRect(origin: .zero, size: size))
				let content = NSView()
				let sidebarView = NSView()
				let layout = SidebarContainerController(isPrivate: true)
				var preventCollapse = false
				layout.preventsHoverCollapse = { preventCollapse }
				layout.install(in: bg, window: nil, contentHost: content, sidebarView: sidebarView)
				layout.toggle(canAnimate: false)
				#expect(layout.isSidebarCollapsed && !layout.isHoverSidebarVisible)

				// 1. Stationary pointer opens after 80 ms.
				layout.handlePointerMove(NSPoint(x: 3, y: 400), windowSize: size, isWindowActive: true, isFullScreen: false)
				await clock.advance(by: .milliseconds(79))
				#expect(!layout.isHoverSidebarVisible)
				await clock.advance(by: .milliseconds(1))
				#expect(layout.isHoverSidebarVisible)
				#expect(layout.sidebarContainer.frame.minX == 5 && layout.sidebarContainer.frame.minY == 5)
				#expect(layout.sidebarContainer.layer?.cornerRadius == 12 && layout.sidebarContainer.layer?.borderWidth == 1)

				// 2. 75 pt exit tolerance keeps it open up to x = 308, closes immediately at x = 309 unless locked by UI interaction.
				layout.handlePointerMove(NSPoint(x: 308, y: 400), windowSize: size, isWindowActive: true, isFullScreen: false)
				#expect(layout.isHoverSidebarVisible)
				preventCollapse = true
				layout.handlePointerMove(NSPoint(x: 400, y: 400), windowSize: size, isWindowActive: true, isFullScreen: false)
				#expect(layout.isHoverSidebarVisible)
				preventCollapse = false
				layout.handlePointerMove(NSPoint(x: 309, y: 400), windowSize: size, isWindowActive: true, isFullScreen: false)
				#expect(!layout.isHoverSidebarVisible)

				// 3. Entering, moving inside expanded [-20, 15] for 40 ms, then stopping opens at 120 ms total.
				layout.handlePointerMove(NSPoint(x: 4, y: 400), windowSize: size, isWindowActive: true, isFullScreen: false)
				await clock.advance(by: .milliseconds(40))
				layout.handlePointerMove(NSPoint(x: 14, y: 420), windowSize: size, isWindowActive: true, isFullScreen: false)
				await clock.advance(by: .milliseconds(79))
				#expect(!layout.isHoverSidebarVisible)
				await clock.advance(by: .milliseconds(1))
				#expect(layout.isHoverSidebarVisible)
				layout.hideHoverSidebar(animated: false)

				// 4. Continuous vertical movement opens at 150 ms via the dwell timer.
				layout.handlePointerMove(NSPoint(x: 2, y: 300), windowSize: size, isWindowActive: true, isFullScreen: false)
				for step in 1...4 {
					await clock.advance(by: .milliseconds(35))
					layout.handlePointerMove(NSPoint(x: -5, y: CGFloat(300 + step * 20)), windowSize: size, isWindowActive: true, isFullScreen: false)
					#expect(!layout.isHoverSidebarVisible)
				}
				await clock.advance(by: .milliseconds(10))
				#expect(layout.isHoverSidebarVisible)
				layout.hideHoverSidebar(animated: false)

				// 5. Full-screen mode requires stopping (continuous movement past 150 ms does not open).
				layout.handlePointerMove(NSPoint(x: 2, y: 300), windowSize: size, isWindowActive: true, isFullScreen: true)
				for step in 1...6 {
					await clock.advance(by: .milliseconds(40))
					layout.handlePointerMove(NSPoint(x: 2, y: CGFloat(300 + step * 20)), windowSize: size, isWindowActive: true, isFullScreen: true)
					#expect(!layout.isHoverSidebarVisible)
				}
				await clock.advance(by: .milliseconds(80))
				#expect(layout.isHoverSidebarVisible)
				layout.hideHoverSidebar(animated: false)

				// 6. Leaving activation region before expiry cancels both timers; inactive window never arms.
				layout.handlePointerMove(NSPoint(x: 2, y: 300), windowSize: size, isWindowActive: true, isFullScreen: false)
				await clock.advance(by: .milliseconds(50))
				layout.handlePointerMove(NSPoint(x: 25, y: 300), windowSize: size, isWindowActive: true, isFullScreen: false)
				await clock.advance(by: .milliseconds(200))
				#expect(!layout.isHoverSidebarVisible)

				layout.handlePointerMove(NSPoint(x: 2, y: 300), windowSize: size, isWindowActive: false, isFullScreen: false)
				await clock.advance(by: .milliseconds(200))
				#expect(!layout.isHoverSidebarVisible)

				// 7. Hover monitoring follows key-window lifecycle and recovers after closing and reopening the window.
				final class KeyStateWindow: NSWindow {
					var simulatedKey = false
					override var isKeyWindow: Bool { simulatedKey }
				}
				let win = KeyStateWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
				win.isReleasedWhenClosed = false
				let winBg = NSView(frame: NSRect(origin: .zero, size: size))
				win.contentView = winBg
				let winLayout = SidebarContainerController(isPrivate: true)
				winLayout.install(in: winBg, window: win, contentHost: NSView(), sidebarView: NSView())
				winLayout.toggle(canAnimate: false)
				#expect(!winLayout.isMonitoringHover)

				win.simulatedKey = true
				winLayout.windowDidBecomeKey()
				#expect(winLayout.isMonitoringHover)

				win.simulatedKey = false
				winLayout.windowDidResignKey()
				#expect(!winLayout.isMonitoringHover)

				win.simulatedKey = true
				winLayout.windowDidBecomeKey()
				#expect(winLayout.isMonitoringHover)

				winLayout.showHoverSidebar(animated: false)
				#expect(winLayout.isHoverSidebarVisible && winLayout.sidebarContainer.isFloating)
				winLayout.windowWillClose()
				#expect(!winLayout.isMonitoringHover && !winLayout.isHoverSidebarVisible && !winLayout.sidebarContainer.isFloating && winLayout.sidebarContainer.isHidden)

				// Reopening the main window from the Dock restores hover monitoring when it becomes key again.
				winLayout.windowDidBecomeKey()
				#expect(winLayout.isMonitoringHover)
				winLayout.windowWillClose()
			}
		}

		@Test(.dependency(\.continuousClock, ContinuousClock()))
		func `Space menu Rename Space edits header label inline with Done button, selection, cancel, and commit`() async throws {
			let store = BrowserStore()
			let workProfile = store.createProfile(name: "Work")
			_ = store.createSpace(name: "Second")
			let firstSpaceID = try #require(store.spaces.first?.id)
			store.selectSpace(firstSpaceID)
			try await withMainWindow(store: store) { controller, _, window in
				let space = try #require(store.activeSpace)
				let sidebar = controller.sidebarController
				let page = try #require(sidebar.view.recursiveSubviews.compactMap { $0 as? SpacePageView }.first)

				let menu = sidebar.makeSpaceMenu(for: space)
				#expect(menu.items.map { $0.isSeparatorItem ? "---" : $0.title } == [
					"Change Space Icon…",
					"Rename Space…",
					"Edit Theme Color…",
					"Set Profile",
					"---",
					"New Folder",
					"---",
					"Delete Space",
				])
				let profileSubmenu = try #require(menu.items[3].submenu)
				#expect(profileSubmenu.items.map { $0.isSeparatorItem ? "---" : $0.title } == [
					"Personal",
					"Work",
					"---",
					"New Profile…",
				])
				#expect(profileSubmenu.items[0].state == .on)
				#expect(profileSubmenu.items[1].state == .off)
				// Selecting another profile in Set Profile switches the space's profile.
				profileSubmenu.performActionForItem(at: 1)
				#expect(store.spaces[id: space.id]?.profileID == workProfile.id)
				let updatedSpace = try #require(store.spaces[id: space.id])
				let refreshedSubmenu = try #require(sidebar.makeSpaceMenu(for: updatedSpace).items[3].submenu)
				#expect(refreshedSubmenu.items[0].state == .off && refreshedSubmenu.items[1].state == .on)

				// Right-clicking the space header row or its menu button reuses the same space menu.
				let rowMenu = try #require(page.spaceHeaderRow.contextMenuProvider?())
				let buttonMenu = try #require(page.spaceMenuButton.contextMenuProvider?())
				#expect(rowMenu.items.map(\.title) == menu.items.map(\.title))
				#expect(buttonMenu.items.map(\.title) == menu.items.map(\.title))

				// Hovering the space header row pins the options menu button to the trailing corner, not next to the space name.
				page.spaceHeaderRow.setHovered(true)
				page.spaceHeaderRow.layoutSubtreeIfNeeded()
				#expect(!page.spaceMenuButton.isHidden)
				let menuRectInRow = page.spaceHeaderRow.convert(page.spaceMenuButton.bounds, from: page.spaceMenuButton)
				#expect(abs((page.spaceHeaderRow.bounds.maxX - menuRectInRow.maxX) - 5) <= 1)
				#expect(menuRectInRow.minX > page.spaceHeaderRow.bounds.midX)
				page.spaceHeaderRow.setHovered(false)

				// Right-clicking a bottom space bar icon shows the same menu anchored to that bottom icon.
				#expect(sidebar.spaceBar.items.count == 2)
				let secondBarItem = sidebar.spaceBar.items[1]
				let bottomMenu = try #require(secondBarItem.button.contextMenuProvider?())
				#expect(bottomMenu.items.map { $0.isSeparatorItem ? "---" : $0.title } == menu.items.map { $0.isSeparatorItem ? "---" : $0.title })

				bottomMenu.performActionForItem(at: 0) // Change Space Icon…
				#expect(sidebar.isPickingSpaceIcon && sidebar.preventsHoverSidebarCollapse)
				#expect(window.firstResponder === sidebar.spaceIconPicker)
				let bottomIconScreen = window.convertToScreen(secondBarItem.button.convert(secondBarItem.button.bounds, to: nil))
				#expect(sidebar.spaceIconPicker.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil) == bottomIconScreen)
				sidebar.spaceIconPicker.insertText("🌿", replacementRange: NSRange(location: NSNotFound, length: 0))
				#expect(!sidebar.isPickingSpaceIcon)
				#expect(store.spaces[id: secondBarItem.id]?.iconName == "🌿")
				#expect(store.spaces[id: space.id]?.iconName != "🌿")

				let drabForest = SpaceTheme.presetPages[3].presets[7]
				let brandSky = SpaceTheme.presetPages[0].presets[7]
				let analogousCoral = SpaceTheme.presetPages[1].presets[3]

				bottomMenu.performActionForItem(at: 2) // Edit Theme Color…
				let bottomThemePopover = try #require(sidebar.presentedPopover)
				#expect(bottomThemePopover.isShown)
				let bottomThemeHost = try #require(bottomThemePopover.contentViewController as? NSHostingController<SpaceThemePopoverView>)
				let bottomPopoverFrame = try #require(bottomThemeHost.view.window?.frame)
				#expect(abs(bottomPopoverFrame.minY - bottomIconScreen.maxY) <= 4)
				bottomThemeHost.rootView.onSelectTheme(drabForest)
				#expect(store.spaces[id: secondBarItem.id]?.tintHex == drabForest.tintHex)
				bottomThemePopover.close()

				// Edit Theme Color opens a popover anchored to the space row and smoothly blends both single and 3-stop gradient themes.
				sidebar.presentSpaceThemePicker(for: space)
				let themePopover = try #require(sidebar.presentedPopover)
				#expect(themePopover.isShown && sidebar.preventsHoverSidebarCollapse)
				let themeHost = try #require(themePopover.contentViewController as? NSHostingController<SpaceThemePopoverView>)
				let rowScreen = window.convertToScreen(page.spaceHeaderRow.convert(page.spaceHeaderRow.bounds, to: nil))
				let popoverWindowFrame = try #require(themeHost.view.window?.frame)
				#expect(abs(popoverWindowFrame.maxY - rowScreen.minY) <= 4)
				let selectThemeAndCheckAnimation: @MainActor (SpaceTheme) async -> (background: Bool, sidebarText: Bool) = { theme in
					themeHost.rootView.onSelectTheme(theme)
					return await withCheckedContinuation { cont in
						DispatchQueue.main.async {
							MainActor.assumeIsolated {
								cont.resume(returning: (
									controller.backgroundView.gradientLayer.animation(forKey: "themeColors") != nil,
									page.layer?.animation(forKey: kCATransition) != nil
								))
							}
						}
					}
				}
				let expectAnimation = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

				let animatedSky = await selectThemeAndCheckAnimation(brandSky)
				#expect(store.spaces[id: space.id]?.tintHex == brandSky.tintHex)
				#expect(store.spaces[id: space.id]?.gradientHexes == nil)
				let skyColors = try #require(controller.backgroundView.gradientLayer.colors as? [CGColor])
				#expect(skyColors.count == 3)
				#expect(skyColors.last == NSColor(mosaicHex: brandSky.tintHex).cgColor)
				#expect(animatedSky.background == expectAnimation && animatedSky.sidebarText == expectAnimation)

				let animatedCoral = await selectThemeAndCheckAnimation(analogousCoral)
				#expect(store.spaces[id: space.id]?.theme == analogousCoral)
				#expect(store.spaces[id: space.id]?.gradientHexes == analogousCoral.encodedGradientHexes)
				let gradientColors = try #require(controller.backgroundView.gradientLayer.colors as? [CGColor])
				#expect(gradientColors == analogousCoral.gradientHexes.map { NSColor(mosaicHex: $0).cgColor })
				#expect(animatedCoral.background == expectAnimation && animatedCoral.sidebarText == expectAnimation)
				themePopover.close()

				// Change Space Icon anchors character palette to the row's icon badge and commits picked emoji.
				sidebar.presentSpaceIconPicker(for: space.id)
				#expect(sidebar.isPickingSpaceIcon && sidebar.preventsHoverSidebarCollapse)
				#expect(window.firstResponder === sidebar.spaceIconPicker)
				let expectedRect = window.convertToScreen(page.spaceHeaderBadge.convert(page.spaceHeaderBadge.bounds, to: nil))
				#expect(sidebar.spaceIconPicker.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil) == expectedRect)
				sidebar.spaceIconPicker.insertText("🚀", replacementRange: NSRange(location: NSNotFound, length: 0))
				#expect(!sidebar.isPickingSpaceIcon)
				#expect(window.firstResponder !== sidebar.spaceIconPicker)
				#expect(store.spaces[id: space.id]?.iconName == "🚀")

				page.beginRenamingSpace()
				#expect(page.spaceHeaderRow.contextMenuProvider?() == nil)
				#expect(page.isRenamingSpace)
				#expect(sidebar.isRenamingSpace)
				#expect(sidebar.preventsHoverSidebarCollapse)
				#expect(page.spaceHeaderLabel.isEditable && page.spaceHeaderLabel.isSelectable)
				#expect(page.spaceMenuButton.isHidden)
				#expect(!page.spaceDoneButton.isHidden)
				let doneRectInRow = page.spaceHeaderRow.convert(page.spaceDoneButton.bounds, from: page.spaceDoneButton)
				#expect(abs((page.spaceHeaderRow.bounds.maxX - doneRectInRow.maxX) - 5) <= 1)
				let editor = try #require(page.spaceHeaderLabel.currentEditor() as? NSTextView)
				#expect(window.firstResponder === editor)
				#expect(editor.selectedRange() == NSRange(location: 0, length: (space.name as NSString).length))

				// Escape cancels without modifying the space name.
				editor.string = "Draft"
				#expect(page.control(page.spaceHeaderLabel, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
				#expect(!page.isRenamingSpace)
				#expect(store.spaces[id: space.id]?.name == "Personal")
				#expect(page.spaceHeaderLabel.stringValue == "Personal")
				#expect(!page.spaceHeaderLabel.isEditable)
				#expect(page.spaceDoneButton.isHidden)

				// Whitespace-only commit preserves existing name.
				page.beginRenamingSpace()
				let secondEditor = try #require(page.spaceHeaderLabel.currentEditor() as? NSTextView)
				secondEditor.string = "   "
				page.spaceDoneButton.onClick?()
				#expect(!page.isRenamingSpace)
				#expect(store.spaces[id: space.id]?.name == "Personal")
				#expect(page.spaceHeaderLabel.stringValue == "Personal")

				// Clicking Done commits the trimmed new name and restores label mode.
				page.beginRenamingSpace()
				let thirdEditor = try #require(page.spaceHeaderLabel.currentEditor() as? NSTextView)
				thirdEditor.string = "  Studio  "
				page.spaceDoneButton.onClick?()
				#expect(!page.isRenamingSpace)
				#expect(!sidebar.isRenamingSpace)
				#expect(store.spaces[id: space.id]?.name == "Studio")
				#expect(page.spaceHeaderLabel.stringValue == "Studio")
				#expect(!page.spaceHeaderLabel.isEditable && !page.spaceHeaderLabel.isSelectable)
				#expect(page.spaceDoneButton.isHidden)

				// Sidebar outline refuses first responder so clicking New Tab doesn't steal focus back from the command bar.
				#expect(page.outlineView.refusesFirstResponder)
				#expect(!page.outlineView.acceptsFirstResponder)

				// Collapsed pinned tabs always show the collapsed chevron instead of the space icon, even without hover.
				#expect(!page.spaceHeaderEmoji.isHidden && page.spaceHeaderChevronLayer.isHidden)
				sidebar.togglePinnedTabsCollapsed()
				#expect(page.spaceHeaderEmoji.isHidden && !page.spaceHeaderChevronLayer.isHidden)
				#expect(page.spaceMenuButton.isHidden)
				sidebar.presentSpaceIconPicker(for: space.id)
				#expect(page.spaceHeaderEmoji.isHidden && !page.spaceHeaderChevronLayer.isHidden)
				sidebar.endPickingSpaceIcon()
				#expect(page.spaceHeaderEmoji.isHidden && !page.spaceHeaderChevronLayer.isHidden)
				sidebar.togglePinnedTabsCollapsed()
				#expect(!page.spaceHeaderEmoji.isHidden && page.spaceHeaderChevronLayer.isHidden)
			}
		}

		@Test func `moveSpace and sidebar space bar drag reorder spaces, persist sortOrder, and support cancel`() throws {
			let store = BrowserStore()
			let first = try #require(store.activeSpace)
			let second = try #require(store.createSpace(name: "Work", iconName: "💼"))
			let third = try #require(store.createSpace(name: "Play", iconName: "🎮"))
			store.selectSpace(first.id)

			// Direct store moveSpace persists sortOrder and keeps activeSpaceID unchanged.
			#expect(store.moveSpace(third.id, to: 0))
			expectNoDifference(store.spaces.map(\.id), [third.id, first.id, second.id])
			expectNoDifference(store.spaces.map(\.sortOrder), [0, 1, 2])
			#expect(store.activeSpaceID == first.id)
			#expect(!store.moveSpace(third.id, to: 0))

			let reloaded = BrowserStore(database: store.database)
			expectNoDifference(reloaded.spaces.map(\.id), [third.id, first.id, second.id])
			expectNoDifference(reloaded.spaces.map(\.sortOrder), [0, 1, 2])

			// Sidebar space bar matches reference sizing, hover color reveal, live neighbor shift, and drag reorder.
			let sidebar = SidebarViewController(store: store, adblockManager: AdblockManager())
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 228, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()
			expectNoDifference(sidebar.spaceBar.items.map(\.id), [third.id, first.id, second.id])
			#expect(sidebar.spaceBar.items.allSatisfy {
				$0.button.absorbsChildClicks
					&& $0.button.onBeginDrag != nil
					&& $0.button.frame.size == CGSize(width: SpaceBarButton.size, height: SpaceBarButton.size)
					&& $0.button.colorLabel.font?.pointSize == SpaceBarButton.emojiFontSize
			})

			let slot0 = sidebar.spaceBar.items[0].button.frame.midX
			let slot1 = sidebar.spaceBar.items[1].button.frame.midX
			let slot2 = sidebar.spaceBar.items[2].button.frame.midX
			#expect(abs((slot1 - slot0) - 34) < 0.5)

			// Inactive icons start dimmed grayscale and reveal full color + hover pill on hover.
			let inactiveButton = sidebar.spaceBar.items[0].button
			let activeButton = sidebar.spaceBar.items[1].button
			#expect(inactiveButton.hoverFillLayer.opacity == 0)
			#expect(inactiveButton.colorLabel.layer?.opacity == 0)
			#expect(abs((inactiveButton.grayLabel.layer?.opacity ?? 0) - SpaceBarButton.inactiveOpacity) < 0.01)
			#expect(activeButton.colorLabel.layer?.opacity == 1 && activeButton.grayLabel.layer?.opacity == 0)

			inactiveButton.setHovered(true)
			#expect(inactiveButton.hoverFillLayer.opacity == 1)
			#expect(abs((inactiveButton.colorLabel.layer?.opacity ?? 0) - SpaceBarButton.hoveredInactiveOpacity) < 0.01)
			#expect(inactiveButton.grayLabel.layer?.opacity == 0)
			inactiveButton.setHovered(false)
			#expect(inactiveButton.hoverFillLayer.opacity == 0)
			#expect(inactiveButton.colorLabel.layer?.opacity == 0)
			#expect(abs((inactiveButton.grayLabel.layer?.opacity ?? 0) - SpaceBarButton.inactiveOpacity) < 0.01)

			#expect(sidebar.spaceBar.beginDrag(spaceID: third.id, atX: slot0))
			#expect(sidebar.isDraggingSpaceBar && sidebar.preventsHoverSidebarCollapse)
			#expect(inactiveButton.hoverFillLayer.opacity == 1 && inactiveButton.colorLabel.layer?.opacity == 1)
			sidebar.spaceBar.updateDrag(toX: slot2)
			#expect((sidebar.spaceBar.items[1].button.layer?.value(forKeyPath: "transform.translation.x") as? CGFloat ?? 0) < -10)
			#expect((sidebar.spaceBar.items[2].button.layer?.value(forKeyPath: "transform.translation.x") as? CGFloat ?? 0) < -10)

			// Canceling leaves store and bar order untouched and resets transforms.
			sidebar.spaceBar.finishDrag(commit: false)
			#expect(!sidebar.isDraggingSpaceBar)
			expectNoDifference(store.spaces.map(\.id), [third.id, first.id, second.id])
			expectNoDifference(sidebar.spaceBar.items.map(\.id), [third.id, first.id, second.id])

			// Committing reorders both the bar items and the persisted store.
			#expect(sidebar.spaceBar.beginDrag(spaceID: third.id, atX: slot0))
			sidebar.spaceBar.updateDrag(toX: slot2)
			sidebar.spaceBar.finishDrag(commit: true)
			#expect(!sidebar.isDraggingSpaceBar)
			expectNoDifference(store.spaces.map(\.id), [first.id, second.id, third.id])
			expectNoDifference(sidebar.spaceBar.items.map(\.id), [first.id, second.id, third.id])
			#expect(store.activeSpaceID == first.id)
		}

		@Test func `Arc space theme presets organize 5 pages of 9 themes and persist 3-stop gradients`() throws {
			#expect(SpaceTheme.presetPages.count == 5)
			#expect(SpaceTheme.presetPages.allSatisfy { $0.presets.count == 9 })
			#expect(SpaceTheme.presets.count == 45)
			#expect(Set(SpaceTheme.presets.map(\.id)).count == 45)

			for (pageIndex, page) in SpaceTheme.presetPages.enumerated() {
				for preset in page.presets {
					#expect(SpaceTheme.pageIndex(for: preset) == pageIndex)
					if pageIndex == 1 {
						#expect(preset.gradientHexes.count == 3)
						#expect(preset.encodedGradientHexes != nil)
					} else {
						#expect(preset.gradientHexes.isEmpty)
						#expect(preset.encodedGradientHexes == nil)
					}
					let palette = SpacePalette(theme: preset)
					#expect(palette.gradientStops.count == 3)
				}
			}

			let store = BrowserStore()
			let analogousSky = SpaceTheme.presetPages[1].presets[7]
			let brandSky = SpaceTheme.presetPages[0].presets[7]
			let created = try #require(store.createSpace(name: "Gradient", iconName: "🌈", theme: analogousSky))
			#expect(created.theme == analogousSky)
			#expect(created.gradientHexes == analogousSky.encodedGradientHexes)
			#expect(created.palette.gradientStops.map(\.cgColor) == analogousSky.gradientHexes.map { NSColor(mosaicHex: $0).cgColor })

			let reloaded = BrowserStore(database: store.database)
			let persisted = try #require(reloaded.spaces[id: created.id])
			#expect(persisted.theme == analogousSky)
			#expect(persisted.gradientHexes == "#6CBAD9,#7F7EDC,#5CD8B8")

			// Switching from a gradient to a solid theme with the same primary tintHex clears gradientHexes.
			reloaded.updateSpace(created.id, theme: brandSky)
			let reloadedAgain = BrowserStore(database: store.database)
			let cleared = try #require(reloadedAgain.spaces[id: created.id])
			#expect(cleared.theme == brandSky)
			#expect(cleared.gradientHexes == nil)

			// Blending between solid and 3-stop gradient palettes preserves 3 stops smoothly.
			let blended = SpacePalette(theme: brandSky).blended(toward: SpacePalette(theme: analogousSky), fraction: 0.5)
			#expect(blended.gradientStops.count == 3)
		}

		@Test func `Sidebar text color tints from primary color and picks higher WCAG contrast`() throws {
			func hex(of rgb: (r: Double, g: Double, b: Double)) -> String {
				SpaceTheme.formatHexRGB(r: rgb.r, g: rgb.g, b: rgb.b)
			}
			func hex(of color: NSColor) throws -> String {
				let srgb = try #require(color.usingColorSpace(.sRGB))
				return SpaceTheme.formatHexRGB(r: srgb.redComponent, g: srgb.greenComponent, b: srgb.blueComponent)
			}

			// Arc reference space (#514056): light candidate #E5E2E6 wins.
			let purple = try #require(SpaceTheme.parseHexRGB("#514056"))
			let purpleLight = SpaceTheme.sidebarTextStyle(r: purple.r, g: purple.g, b: purple.b)
			#expect(purpleLight.isDark && hex(of: purpleLight.text) == "#E5E2E6")

			// Neutral gray switches from light to dark text between #747474 and #757575.
			let g74 = try #require(SpaceTheme.parseHexRGB("#747474"))
			let g75 = try #require(SpaceTheme.parseHexRGB("#757575"))
			let style74 = SpaceTheme.sidebarTextStyle(r: g74.r, g: g74.g, b: g74.b)
			let style75 = SpaceTheme.sidebarTextStyle(r: g75.r, g: g75.g, b: g75.b)
			#expect(style74.isDark && hex(of: style74.text) == "#E6E6E6")
			#expect(!style75.isDark && hex(of: style75.text) == "#1B1B1B")

			// Gradients decide appearance and text color solely from the primary color, not averaged stops.
			let darkPrimaryGradient = SpaceTheme(id: "g-dark", name: "Dark", tintHex: "#514056", gradientHexes: ["#514056", "#FFFFFF", "#FFFFFF"])
			let lightPrimaryGradient = SpaceTheme(id: "g-light", name: "Light", tintHex: "#F2EAE4", gradientHexes: ["#F2EAE4", "#000000", "#000000"])
			let darkPalette = SpacePalette(theme: darkPrimaryGradient)
			let lightPalette = SpacePalette(theme: lightPrimaryGradient)
			#expect(darkPrimaryGradient.isDark && darkPalette.isDark)
			#expect(!lightPrimaryGradient.isDark && !lightPalette.isDark)
			#expect(try hex(of: darkPalette.primaryText) == "#E5E2E6")
			#expect(try hex(of: lightPalette.primaryText) == "#231811")
			#expect(lightPalette.primaryText == SpacePalette(theme: SpaceTheme.presetPages[0].presets[0]).primaryText)
			#expect(try hex(of: darkPalette.secondaryText) == "#E5E2E6")
		}

		@Test func `Mosaic Lite palette uses fixed Display P3 appearance gradients and address bar fills`() throws {
			func expectP3(_ color: NSColor, hex expectedHex: String, alpha expectedAlpha: CGFloat) throws {
				let c = try #require(color.usingColorSpace(.displayP3))
				#expect(SpaceTheme.formatHexRGB(r: c.redComponent, g: c.greenComponent, b: c.blueComponent) == expectedHex)
				#expect(abs(c.alphaComponent - expectedAlpha) < 0.001)
			}
			func expectCompositedP3(
				_ color: NSColor, over top: (CGFloat, CGFloat, CGFloat, CGFloat), base: (CGFloat, CGFloat)
			) throws {
				let c = try #require(color.usingColorSpace(.displayP3))
				let expectedAlpha = top.3 + base.1 * (1 - top.3)
				let premul = { (v: CGFloat) in v / 255 * top.3 + base.0 * base.1 * (1 - top.3) }
				#expect(abs(c.alphaComponent - expectedAlpha) < 0.001)
				#expect(abs(c.redComponent * c.alphaComponent - premul(top.0)) < 0.001)
				#expect(abs(c.greenComponent * c.alphaComponent - premul(top.1)) < 0.001)
				#expect(abs(c.blueComponent * c.alphaComponent - premul(top.2)) < 0.001)
			}

			let light = SpacePalette.mosaicLite(isDark: false)
			#expect(!light.isDark && light.grainOpacity == 0 && light.gradientLocations == [0, 0.75, 1])
			try expectCompositedP3(light.gradientStops[0], over: (0xC8, 0xCA, 0xFE, 0.475), base: (1, 0.475))
			try expectCompositedP3(light.gradientStops[1], over: (0xFF, 0xE6, 0xE6, 0.475), base: (1, 0.475))
			#expect(light.gradientStops[2] == light.gradientStops[1])
			try expectP3(light.pillFill, hex: "#0E0F10", alpha: 0.06)
			try expectP3(light.pillHoverFill, hex: "#0E0F10", alpha: 0.10)

			let dark = SpacePalette.mosaicLite(isDark: true)
			#expect(dark.isDark && dark.grainOpacity == 0 && dark.gradientLocations == [0, 0.75, 1])
			try expectCompositedP3(dark.gradientStops[0], over: (0x01, 0x02, 0x1E, 0.64), base: (0, 0.175))
			try expectCompositedP3(dark.gradientStops[1], over: (0x17, 0x01, 0x1E, 0.64), base: (0, 0.175))
			#expect(dark.gradientStops[2] == dark.gradientStops[1])
			try expectP3(dark.pillFill, hex: "#FAFBFF", alpha: 0.10)
			try expectP3(dark.pillHoverFill, hex: "#FAFBFF", alpha: 0.15)
		}

		@Test func `Folders interleave with pinned tabs, persist order, prevent cycles, and preserve navigable order`() throws {
			let store = BrowserStore()
			let spaceID = try #require(store.activeSpaceID)

			let tabA = try #require(store.openTab(url: URL(string: "https://a.example")!, title: "A", kind: .pinned, in: spaceID))
			let folderDocs = try #require(store.createFolder(name: "Docs", in: spaceID))
			let tabB = try #require(store.openTab(url: URL(string: "https://b.example")!, title: "B", kind: .pinned, in: spaceID))
			let folderWork = try #require(store.createFolder(name: "Work", in: spaceID))

			// Creation order interleaves folders and pinned tabs in a single sortOrder sequence.
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [tabA.id, folderDocs.id, tabB.id, folderWork.id])
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.sortOrder), [0, 1, 2, 3])

			// Duplicating and insertAfter shift sibling folders without colliding sortOrders.
			let dupA = try #require(store.duplicateTab(tabA.id))
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [tabA.id, dupA.id, folderDocs.id, tabB.id, folderWork.id])
			let afterB = try #require(store.openTab(url: URL(string: "https://b2.example")!, title: "B2", kind: .pinned, in: spaceID, insertAfter: tabB.id))
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [tabA.id, dupA.id, folderDocs.id, tabB.id, afterB.id, folderWork.id])
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.sortOrder), [0, 1, 2, 3, 4, 5])

			// Reordering a folder to the top, middle, and bottom among pinned tabs persists across SQLite reload.
			#expect(store.moveFolder(folderWork.id, parentFolderID: nil, at: 1))
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [tabA.id, folderWork.id, dupA.id, folderDocs.id, tabB.id, afterB.id])
			#expect(!store.moveFolder(folderWork.id, parentFolderID: nil, at: 1))

			// Nesting folders and interleaving subfolders with child pinned tabs.
			let docTab1 = try #require(store.openTab(url: URL(string: "https://doc1.example")!, title: "Doc 1", kind: .pinned, in: spaceID, folderID: folderDocs.id))
			let docTab2 = try #require(store.openTab(url: URL(string: "https://doc2.example")!, title: "Doc 2", kind: .pinned, in: spaceID, folderID: folderDocs.id))
			#expect(store.moveFolder(folderWork.id, parentFolderID: folderDocs.id, at: 1))
			expectNoDifference(store.pinnedItems(in: spaceID, folderID: folderDocs.id).map(\.id), [docTab1.id, folderWork.id, docTab2.id])
			let workTab = try #require(store.openTab(url: URL(string: "https://work.example")!, title: "Work 1", kind: .pinned, in: spaceID, folderID: folderWork.id))

			// Cycle guard rejects moving a folder into itself or any descendant.
			#expect(!store.moveFolder(folderDocs.id, parentFolderID: folderDocs.id, at: 0))
			#expect(!store.moveFolder(folderDocs.id, parentFolderID: folderWork.id, at: 0))

			// orderedNavigableTabs walks Favorites -> interleaved pinned tree -> Today.
			let fav = try #require(store.openTab(url: URL(string: "https://fav.example")!, title: "Fav", kind: .favorite))
			let today = try #require(store.openTab(url: URL(string: "https://today.example")!, title: "Today", kind: .today, in: spaceID))
			expectNoDifference(
				store.orderedNavigableTabs(in: spaceID).map(\.id),
				[fav.id, tabA.id, dupA.id, docTab1.id, workTab.id, docTab2.id, tabB.id, afterB.id, today.id]
			)

			// Reload from SQLite preserves exact interleaved hierarchy.
			let reloaded = BrowserStore(database: store.database)
			expectNoDifference(reloaded.pinnedItems(in: spaceID).map(\.id), [tabA.id, dupA.id, folderDocs.id, tabB.id, afterB.id])
			expectNoDifference(reloaded.pinnedItems(in: spaceID, folderID: folderDocs.id).map(\.id), [docTab1.id, folderWork.id, docTab2.id])

			// Deleting a nested subfolder unwraps its tabs in place inside its parent folder.
			reloaded.deleteFolder(folderWork.id)
			expectNoDifference(reloaded.pinnedItems(in: spaceID, folderID: folderDocs.id).map(\.id), [docTab1.id, workTab.id, docTab2.id])
			expectNoDifference(reloaded.pinnedItems(in: spaceID, folderID: folderDocs.id).map(\.sortOrder), [0, 1, 2])
			#expect(reloaded.tabs[id: workTab.id]?.folderID == folderDocs.id)
			let reloadedAfterSubDelete = BrowserStore(database: store.database)
			expectNoDifference(reloadedAfterSubDelete.pinnedItems(in: spaceID, folderID: folderDocs.id).map(\.id), [docTab1.id, workTab.id, docTab2.id])

			// Deleting a root folder unwraps its tabs in place without sortOrder collisions.
			reloadedAfterSubDelete.deleteFolder(folderDocs.id)
			expectNoDifference(reloadedAfterSubDelete.pinnedItems(in: spaceID).map(\.id), [tabA.id, dupA.id, docTab1.id, workTab.id, docTab2.id, tabB.id, afterB.id])
			expectNoDifference(reloadedAfterSubDelete.pinnedItems(in: spaceID).map(\.sortOrder), [0, 1, 2, 3, 4, 5, 6])
			let reloadedAfterDelete = BrowserStore(database: store.database)
			expectNoDifference(reloadedAfterDelete.pinnedItems(in: spaceID).map(\.id), [tabA.id, dupA.id, docTab1.id, workTab.id, docTab2.id, tabB.id, afterB.id])
		}

		@Test func `Database migration v3 preserves legacy folders-first order with unified sortOrders`() throws {
			var configuration = Configuration()
			configuration.foreignKeysEnabled = true
			let db = try SQLiteData.defaultDatabase(configuration: configuration)
			let migrator = DependencyValues.makeDatabaseMigrator()
			try migrator.migrate(db, upTo: "v2")

			let profileID = UUID()
			let spaceID = UUID()
			let folderA = UUID()
			let folderB = UUID()
			let subFolder = UUID()
			let rootTab1 = UUID()
			let rootTab2 = UUID()
			let childTab1 = UUID()
			let childTab2 = UUID()

			try db.write { db in
				try Profile.insert { Profile(id: profileID, name: "Personal", createdAt: testBaseDate) }.execute(db)
				try Space.insert { Space(id: spaceID, profileID: profileID, name: "Personal") }.execute(db)
				// Legacy databases gave folders and pinned tabs independent 0, 1, ... sortOrders.
				try Folder.insert {
					Folder(id: folderA, spaceID: spaceID, parentFolderID: nil, name: "A", sortOrder: 0)
					Folder(id: folderB, spaceID: spaceID, parentFolderID: nil, name: "B", sortOrder: 1)
					Folder(id: subFolder, spaceID: spaceID, parentFolderID: folderA, name: "Sub", sortOrder: 0)
				}.execute(db)
				try TabRecord.insert {
					TabRecord(id: rootTab1, profileID: profileID, spaceID: spaceID, folderID: nil, kind: .pinned, title: "R1", url: "https://r1.example", pinnedURL: "https://r1.example", sortOrder: 0, createdAt: testBaseDate)
					TabRecord(id: rootTab2, profileID: profileID, spaceID: spaceID, folderID: nil, kind: .pinned, title: "R2", url: "https://r2.example", pinnedURL: "https://r2.example", sortOrder: 1, createdAt: testBaseDate)
					TabRecord(id: childTab1, profileID: profileID, spaceID: spaceID, folderID: folderA, kind: .pinned, title: "C1", url: "https://c1.example", pinnedURL: "https://c1.example", sortOrder: 0, createdAt: testBaseDate)
					TabRecord(id: childTab2, profileID: profileID, spaceID: spaceID, folderID: folderA, kind: .pinned, title: "C2", url: "https://c2.example", pinnedURL: "https://c2.example", sortOrder: 1, createdAt: testBaseDate)
				}.execute(db)
			}

			try migrator.migrate(db)
			let store = BrowserStore(database: db)
			expectNoDifference(store.pinnedItems(in: spaceID, folderID: nil).map(\.id), [folderA, folderB, rootTab1, rootTab2])
			expectNoDifference(store.pinnedItems(in: spaceID, folderID: nil).map(\.sortOrder), [0, 1, 2, 3])
			expectNoDifference(store.pinnedItems(in: spaceID, folderID: folderA).map(\.id), [subFolder, childTab1, childTab2])
			expectNoDifference(store.pinnedItems(in: spaceID, folderID: folderA).map(\.sortOrder), [0, 1, 2])
		}

		@Test func `SpacePageView outline drag-and-drop reorders folders among pinned tabs and enforces drop boundaries`() throws {
			let store = BrowserStore()
			let spaceID = try #require(store.activeSpaceID)

			let folderA = try #require(store.createFolder(name: "Docs", in: spaceID))
			let tab1 = try #require(store.openTab(url: URL(string: "https://one.example")!, title: "One", kind: .pinned, in: spaceID))
			let tab2 = try #require(store.openTab(url: URL(string: "https://two.example")!, title: "Two", kind: .pinned, in: spaceID))
			let folderB = try #require(store.createFolder(name: "Tools", in: spaceID))
			let childTab = try #require(store.openTab(url: URL(string: "https://child.example")!, title: "Child", kind: .pinned, in: spaceID, folderID: folderB.id))
			let today1 = try #require(store.openTab(url: URL(string: "https://today1.example")!, title: "Today 1", kind: .today, in: spaceID))
			let today2 = try #require(store.openTab(url: URL(string: "https://today2.example")!, title: "Today 2", kind: .today, in: spaceID))

			let sidebar = SidebarViewController(store: store, adblockManager: AdblockManager())
			let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 228, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
			window.isReleasedWhenClosed = false
			window.contentViewController = sidebar
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 228, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()
			defer { window.close() }

			let page = try #require(sidebar.view.recursiveSubviews.compactMap { $0 as? SpacePageView }.first)
			page.reloadOutline(animated: false)

			func rootKinds() -> [SidebarNode.Kind] {
				(0..<page.outlineView(page.outlineView, numberOfChildrenOfItem: nil)).compactMap {
					(page.outlineView(page.outlineView, child: $0, ofItem: nil) as? SidebarNode)?.kind
				}
			}
			func node(for kind: SidebarNode.Kind) throws -> SidebarNode {
				for row in 0..<page.outlineView.numberOfRows {
					if let node = page.outlineView.item(atRow: row) as? SidebarNode, node.kind == kind {
						return node
					}
				}
				throw NSError(domain: "Test", code: 1)
			}
			func makeDragInfo(type: NSPasteboard.PasteboardType, id: UUID) -> MockDraggingInfo {
				let pb = NSPasteboard.withUniqueName()
				pb.clearContents()
				pb.setString(id.uuidString, forType: type)
				return MockDraggingInfo(pasteboard: pb)
			}

			expectNoDifference(rootKinds(), [.folder(folderA.id), .tab(tab1.id), .tab(tab2.id), .folder(folderB.id), .divider, .newTabButton, .tab(today2.id), .tab(today1.id)])

			// Folders produce folder pasteboard items; divider and New Tab button are not draggable.
			let folderNodeA = try node(for: .folder(folderA.id))
			let folderWriter = try #require(page.outlineView(page.outlineView, pasteboardWriterForItem: folderNodeA) as? NSPasteboardItem)
			#expect(folderWriter.string(forType: mosaicFolderDragPasteboardType) == folderA.id.uuidString)
			#expect(folderWriter.string(forType: mosaicTabDragPasteboardType) == nil)
			#expect(page.outlineView(page.outlineView, pasteboardWriterForItem: try node(for: .divider)) == nil)
			#expect(page.outlineView(page.outlineView, pasteboardWriterForItem: try node(for: .newTabButton)) == nil)

			// Favorites grid rejects folder drops.
			let folderADrag = makeDragInfo(type: mosaicFolderDragPasteboardType, id: folderA.id)
			#expect(page.favoritesGrid.draggingEntered(folderADrag) == [])
			#expect(!page.favoritesGrid.performDragOperation(folderADrag))

			// Folder drags cannot drop onto themselves, into Today tabs, or below the divider.
			#expect(page.outlineView(page.outlineView, validateDrop: folderADrag, proposedItem: folderNodeA, proposedChildIndex: NSOutlineViewDropOnItemIndex) == [])
			#expect(page.outlineView(page.outlineView, validateDrop: folderADrag, proposedItem: nil, proposedChildIndex: 5) == []) // between divider & New Tab
			#expect(page.outlineView(page.outlineView, validateDrop: folderADrag, proposedItem: nil, proposedChildIndex: 6) == []) // Today section

			// Dragging folder A downward between tab1 and tab2 (gap index 2 -> final index 1).
			#expect(page.outlineView(page.outlineView, validateDrop: folderADrag, proposedItem: nil, proposedChildIndex: 2) == .move)
			#expect(page.outlineView(page.outlineView, acceptDrop: folderADrag, item: nil, childIndex: 2))
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [tab1.id, folderA.id, tab2.id, folderB.id])
			expectNoDifference(rootKinds().prefix(4).map { $0 }, [.tab(tab1.id), .folder(folderA.id), .tab(tab2.id), .folder(folderB.id)])

			// Dragging folder A to the very bottom of pinned items (right above the divider, gap index 4 -> final index 3).
			#expect(page.outlineView(page.outlineView, validateDrop: folderADrag, proposedItem: nil, proposedChildIndex: 4) == .move)
			#expect(page.outlineView(page.outlineView, acceptDrop: folderADrag, item: nil, childIndex: 4))
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [tab1.id, tab2.id, folderB.id, folderA.id])

			// Dragging a tab above all folders (gap index 0) and between folders.
			let tab2Drag = makeDragInfo(type: mosaicTabDragPasteboardType, id: tab2.id)
			#expect(page.outlineView(page.outlineView, acceptDrop: tab2Drag, item: nil, childIndex: 0))
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [tab2.id, tab1.id, folderB.id, folderA.id])

			// Dragging folder A into expanded folder B below childTab (gap index 1 inside folder B).
			let folderNodeB = try node(for: .folder(folderB.id))
			#expect(page.outlineView(page.outlineView, validateDrop: folderADrag, proposedItem: folderNodeB, proposedChildIndex: 1) == .move)
			#expect(page.outlineView(page.outlineView, acceptDrop: folderADrag, item: folderNodeB, childIndex: 1))
			expectNoDifference(store.pinnedItems(in: spaceID, folderID: folderB.id).map(\.id), [childTab.id, folderA.id])

			// Ancestor folder B cannot be dropped into its descendant folder A.
			let folderBDrag = makeDragInfo(type: mosaicFolderDragPasteboardType, id: folderB.id)
			let nestedFolderNodeA = try node(for: .folder(folderA.id))
			#expect(page.outlineView(page.outlineView, validateDrop: folderBDrag, proposedItem: nestedFolderNodeA, proposedChildIndex: NSOutlineViewDropOnItemIndex) == [])
			#expect(!page.outlineView(page.outlineView, acceptDrop: folderBDrag, item: nestedFolderNodeA, childIndex: NSOutlineViewDropOnItemIndex))

			// Dragging nested folder A back out to root at index 0.
			#expect(page.outlineView(page.outlineView, acceptDrop: folderADrag, item: nil, childIndex: 0))
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [folderA.id, tab2.id, tab1.id, folderB.id])
			expectNoDifference(store.pinnedItems(in: spaceID, folderID: folderB.id).map(\.id), [childTab.id])

			// Dropping onto a collapsed folder that displays its active child inserts cleanly at index 0.
			store.selectTab(childTab.id)
			store.setFolderExpanded(folderB.id, isExpanded: false)
			page.reloadOutline(animated: false)
			let collapsedNodeB = try node(for: .folder(folderB.id))
			#expect(page.outlineView(page.outlineView, validateDrop: folderADrag, proposedItem: collapsedNodeB, proposedChildIndex: 1) == .move)
			#expect(page.outlineView(page.outlineView, acceptDrop: folderADrag, item: collapsedNodeB, childIndex: 1))
			expectNoDifference(store.pinnedItems(in: spaceID, folderID: folderB.id).map(\.id), [folderA.id, childTab.id])

			// Reordering Today tabs downward adjusts gap index accurately (today2 is index 0, today1 is index 1).
			let today2Drag = makeDragInfo(type: mosaicTabDragPasteboardType, id: today2.id)
			let newTabIdx = try #require(rootKinds().firstIndex(of: .newTabButton))
			#expect(page.outlineView(page.outlineView, acceptDrop: today2Drag, item: nil, childIndex: newTabIdx + 3))
			expectNoDifference(store.todayTabs(in: spaceID).map(\.id), [today1.id, today2.id])

			// Verify both tab and folder rows are draggable by NSOutlineView and produce drag image components,
			// and that folder drags keep the hover sidebar open without showing the Favorites empty drop target.
			let tabNode2 = try node(for: .tab(tab2.id))
			let tabRow = page.outlineView.row(forItem: tabNode2)
			let folderRow = page.outlineView.row(forItem: collapsedNodeB)
			#expect(page.outlineView.canDragRows(with: IndexSet(integer: tabRow), at: page.outlineView.rect(ofRow: tabRow).origin))
			#expect(page.outlineView.canDragRows(with: IndexSet(integer: folderRow), at: page.outlineView.rect(ofRow: folderRow).origin))
			let tabCell = try #require(page.outlineView.view(atColumn: 0, row: tabRow, makeIfNecessary: true) as? SidebarTabCellView)
			let folderCell = try #require(page.outlineView.view(atColumn: 0, row: folderRow, makeIfNecessary: true) as? SidebarFolderCellView)
			#expect(!tabCell.draggingImageComponents.isEmpty)
			#expect(!folderCell.draggingImageComponents.isEmpty)

			#expect(page.favoritesGrid.isHidden)
			page.beginOutlineDrag(forItems: [collapsedNodeB])
			#expect(page.isDraggingOutlineItem && sidebar.preventsHoverSidebarCollapse)
			#expect(page.favoritesGrid.isHidden)
			page.endOutlineDrag()
			#expect(!page.isDraggingOutlineItem && !sidebar.preventsHoverSidebarCollapse)

			page.beginOutlineDrag(forItems: [tabNode2])
			#expect(page.isDraggingOutlineItem && sidebar.preventsHoverSidebarCollapse)
			#expect(!page.favoritesGrid.isHidden)
			page.endOutlineDrag()
			#expect(!page.isDraggingOutlineItem && page.favoritesGrid.isHidden)
		}

		@Test func `Undo and redo revert tab and folder reorders, preserve edits, interleave with close-tab undo, and persist to SQLite`() throws {
			let store = BrowserStore()
			let spaceID = try #require(store.activeSpaceID)
			let profileID = try #require(store.activeProfile?.id)

			let folderA = try #require(store.createFolder(name: "Docs", in: spaceID))
			let tab1 = try #require(store.openTab(url: URL(string: "https://one.example")!, title: "One", kind: .pinned, in: spaceID))
			let folderB = try #require(store.createFolder(name: "Tools", in: spaceID))
			let tab2 = try #require(store.openTab(url: URL(string: "https://two.example")!, title: "Two", kind: .pinned, in: spaceID))
			let childTab = try #require(store.openTab(url: URL(string: "https://child.example")!, title: "Child", kind: .pinned, in: spaceID, folderID: folderB.id))
			let fav1 = try #require(store.openTab(url: URL(string: "https://fav1.example")!, title: "Fav 1", kind: .favorite))
			let fav2 = try #require(store.openTab(url: URL(string: "https://fav2.example")!, title: "Fav 2", kind: .favorite))
			let today1 = try #require(store.openTab(url: URL(string: "https://today1.example")!, title: "Today 1", kind: .today, in: spaceID))
			let today2 = try #require(store.openTab(url: URL(string: "https://today2.example")!, title: "Today 2", kind: .today, in: spaceID))

			// Initial state has no undo/redo actions; no-op moves do not push entries.
			#expect(store.undoActions.isEmpty && store.redoActions.isEmpty)
			#expect(!store.moveFolder(folderA.id, parentFolderID: nil, at: 0))
			store.moveTab(tab1.id, toKind: .pinned, spaceID: spaceID, folderID: nil, at: 1)
			#expect(store.undoActions.isEmpty)

			// Sequential folder and tab reorders (root reorder -> nest folder -> Today reorder -> Favorites reorder).
			#expect(store.moveFolder(folderA.id, parentFolderID: nil, at: 2))
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [tab1.id, folderB.id, folderA.id, tab2.id])
			#expect(store.undoMenuTitle(isRedo: false) == "Undo Reorder")

			#expect(store.moveFolder(folderA.id, parentFolderID: folderB.id, at: 0))
			expectNoDifference(store.pinnedItems(in: spaceID, folderID: folderB.id).map(\.id), [folderA.id, childTab.id])

			// Dropping tab2 in place even when root sortOrders have a gap ([tab1:0, folderB:1, tab2:3]) is a no-op.
			let undoCountBeforeGapNoop = store.undoActions.count
			store.moveTab(tab2.id, toKind: .pinned, spaceID: spaceID, folderID: nil, at: 2)
			#expect(store.undoActions.count == undoCountBeforeGapNoop)

			// Reorder Today and Favorites tabs.
			store.moveTab(today2.id, toKind: .today, spaceID: spaceID, folderID: nil, at: 1)
			expectNoDifference(store.todayTabs(in: spaceID).map(\.id), [today1.id, today2.id])
			store.moveTab(fav1.id, toKind: .favorite, spaceID: spaceID, folderID: nil, at: 1)
			expectNoDifference(store.favorites(for: profileID).map(\.id), [fav2.id, fav1.id])

			// Post-reorder non-layout edits survive undo and redo.
			store.renameFolder(folderA.id, name: "Renamed Docs")
			store.setFolderExpanded(folderA.id, isExpanded: false)
			store.recordNavigation(tabID: today2.id, url: URL(string: "https://today2.example/nav")!, title: "Today 2 Nav", recordHistory: false)
			store.renameTab(today2.id, customTitle: "Custom Today 2")
			store.setMuted(today2.id, isMuted: true)

			// Undo steps back in strict LIFO order: Favorites -> Today -> unnest folderA -> root order.
			#expect(store.undoLastAction() != nil)
			expectNoDifference(store.favorites(for: profileID).map(\.id), [fav1.id, fav2.id])
			#expect(store.redoActions.count == 1)

			#expect(store.undoLastAction() != nil)
			expectNoDifference(store.todayTabs(in: spaceID).map(\.id), [today2.id, today1.id])
			#expect(store.tabs[id: today2.id]?.url == "https://today2.example/nav")
			#expect(store.tabs[id: today2.id]?.customTitle == "Custom Today 2")
			#expect(store.tabs[id: today2.id]?.isMuted == true)

			#expect(store.undoLastAction() != nil)
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [tab1.id, folderB.id, folderA.id, tab2.id])
			expectNoDifference(store.pinnedItems(in: spaceID, folderID: folderB.id).map(\.id), [childTab.id])
			#expect(store.folders[id: folderA.id]?.name == "Renamed Docs")
			#expect(store.folders[id: folderA.id]?.isExpanded == false)

			#expect(store.undoLastAction() != nil)
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [folderA.id, tab1.id, folderB.id, tab2.id])
			#expect(store.undoActions.isEmpty && store.redoActions.count == 4)

			// Reverted order persists across SQLite reload.
			let reloaded = BrowserStore(database: store.database)
			expectNoDifference(reloaded.pinnedItems(in: spaceID).map(\.id), [folderA.id, tab1.id, folderB.id, tab2.id])
			expectNoDifference(reloaded.todayTabs(in: spaceID).map(\.id), [today2.id, today1.id])
			expectNoDifference(reloaded.favorites(for: profileID).map(\.id), [fav1.id, fav2.id])

			// Redo replays all 4 steps in exact forward order and persists to SQLite, preserving post-reorder edits.
			#expect(store.redoLastAction() != nil)
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [tab1.id, folderB.id, folderA.id, tab2.id])
			#expect(store.redoLastAction() != nil)
			expectNoDifference(store.pinnedItems(in: spaceID, folderID: folderB.id).map(\.id), [folderA.id, childTab.id])
			#expect(store.redoLastAction() != nil)
			expectNoDifference(store.todayTabs(in: spaceID).map(\.id), [today1.id, today2.id])
			#expect(store.redoLastAction() != nil)
			expectNoDifference(store.favorites(for: profileID).map(\.id), [fav2.id, fav1.id])
			#expect(store.redoActions.isEmpty && store.undoActions.count == 4)
			#expect(store.folders[id: folderA.id]?.name == "Renamed Docs")
			#expect(store.tabs[id: today2.id]?.customTitle == "Custom Today 2")

			let reloadedAfterRedo = BrowserStore(database: store.database)
			expectNoDifference(reloadedAfterRedo.pinnedItems(in: spaceID, folderID: folderB.id).map(\.id), [folderA.id, childTab.id])
			expectNoDifference(reloadedAfterRedo.todayTabs(in: spaceID).map(\.id), [today1.id, today2.id])
			expectNoDifference(reloadedAfterRedo.favorites(for: profileID).map(\.id), [fav2.id, fav1.id])

			// Undo back to clean baseline so subsequent sections start from known order.
			for _ in 0..<4 { #expect(store.undoLastAction() != nil) }
			#expect(store.undoActions.isEmpty && store.redoActions.count == 4)

			// A new reorder clears the redo stack (standard undo/redo branching).
			store.moveTab(today1.id, toKind: .pinned, spaceID: spaceID, folderID: folderA.id, at: 0)
			#expect(store.redoActions.isEmpty)
			#expect(store.tabs[id: today1.id]?.kind == .pinned && store.tabs[id: today1.id]?.folderID == folderA.id && store.tabs[id: today1.id]?.pinnedURL != nil)
			store.moveTab(today1.id, toKind: .favorite, spaceID: spaceID, folderID: nil, at: 0)
			#expect(store.tabs[id: today1.id]?.kind == .favorite && store.tabs[id: today1.id]?.spaceID == nil)

			// Cross-section undo and redo restore kind, spaceID, folderID, and pinnedURL (including drifted pinnedURL) cleanly.
			#expect(store.undoLastAction() != nil)
			#expect(store.tabs[id: today1.id]?.kind == .pinned && store.tabs[id: today1.id]?.spaceID == spaceID && store.tabs[id: today1.id]?.folderID == folderA.id)
			#expect(store.redoLastAction() != nil)
			#expect(store.tabs[id: today1.id]?.kind == .favorite && store.tabs[id: today1.id]?.spaceID == nil)
			#expect(store.undoLastAction() != nil)
			#expect(store.undoLastAction() != nil)
			#expect(store.tabs[id: today1.id]?.kind == .today && store.tabs[id: today1.id]?.folderID == nil && store.tabs[id: today1.id]?.pinnedURL == nil)

			// Unpinning a drifted pinned tab and undoing restores its original pinnedURL rather than the drifted URL.
			store.recordNavigation(tabID: tab1.id, url: URL(string: "https://one.example/drifted")!, title: "One Drifted", recordHistory: false)
			store.moveTab(tab1.id, toKind: .today, spaceID: spaceID, folderID: nil, at: 0)
			#expect(store.tabs[id: tab1.id]?.kind == .today && store.tabs[id: tab1.id]?.pinnedURL == nil)
			#expect(store.undoLastAction() != nil)
			#expect(store.tabs[id: tab1.id]?.kind == .pinned && store.tabs[id: tab1.id]?.pinnedURL == "https://one.example" && store.tabs[id: tab1.id]?.url == "https://one.example/drifted")
			#expect(store.redoLastAction() != nil)
			#expect(store.tabs[id: tab1.id]?.kind == .today && store.tabs[id: tab1.id]?.pinnedURL == nil)
			#expect(store.undoLastAction() != nil)
			#expect(store.tabs[id: tab1.id]?.kind == .pinned && store.tabs[id: tab1.id]?.pinnedURL == "https://one.example")

			// Interleaving close-tab and reorder: Cmd+Shift+T (undoLastClose) skips newer reorders; Cmd+Z (undoLastAction) is strict LIFO.
			_ = store.closeTab(today1.id)
			#expect(store.redoActions.isEmpty)
			#expect(store.undoMenuTitle(isRedo: false) == "Undo Close Tab")
			#expect(store.moveFolder(folderA.id, parentFolderID: nil, at: 1))
			#expect(store.undoMenuTitle(isRedo: false) == "Undo Reorder")

			#expect(store.undoLastClose().map(\.id) == [today1.id])
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [tab1.id, folderA.id, folderB.id, tab2.id])
			#expect(store.undoMenuTitle(isRedo: false) == "Undo Reorder")

			#expect(store.undoLastAction() != nil)
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [folderA.id, tab1.id, folderB.id, tab2.id])
			#expect(store.undoActions.isEmpty)

			// Reorder followed by close: Cmd+Z reopens the closed tab first, then reverts the reorder; Shift+Cmd+Z replays both.
			store.moveTab(today1.id, toKind: .today, spaceID: spaceID, folderID: nil, at: 0)
			expectNoDifference(store.todayTabs(in: spaceID).map(\.id), [today1.id, today2.id])
			_ = store.closeTab(today1.id)
			#expect(store.tabs[id: today1.id] == nil)
			if case let .restoreTabs(restored, _) = store.undoLastAction() {
				#expect(restored.map(\.id) == [today1.id])
			} else {
				Issue.record("Expected first Cmd+Z to reopen the closed tab")
			}
			#expect(store.undoMenuTitle(isRedo: true) == "Redo Close Tab")
			#expect(store.undoLastAction() != nil)
			expectNoDifference(store.todayTabs(in: spaceID).map(\.id), [today2.id, today1.id])
			#expect(store.undoMenuTitle(isRedo: true) == "Redo Reorder")

			// Redo replays the reorder, then redoes closing today1; undo reopens it again.
			#expect(store.redoLastAction() != nil)
			expectNoDifference(store.todayTabs(in: spaceID).map(\.id), [today1.id, today2.id])
			#expect(store.undoMenuTitle(isRedo: true) == "Redo Close Tab")
			if case let .closeTabs(reclosedIDs) = store.redoLastAction() {
				#expect(reclosedIDs == [today1.id])
			} else {
				Issue.record("Expected Shift+Cmd+Z to redo closing today1")
			}
			#expect(store.tabs[id: today1.id] == nil)
			#expect(store.undoMenuTitle(isRedo: false) == "Undo Close Tab")
			#expect(store.undoLastAction() != nil)
			#expect(store.tabs[id: today1.id] != nil)
			#expect(store.undoLastAction() != nil)
			expectNoDifference(store.todayTabs(in: spaceID).map(\.id), [today2.id, today1.id])

			// Cmd+D (setTabKind) pushes onto undo/redo stack and preserves folder + drifted pinnedURL.
			store.setTabKind(childTab.id, kind: .today)
			#expect(store.tabs[id: childTab.id]?.kind == .today && store.tabs[id: childTab.id]?.folderID == nil && store.tabs[id: childTab.id]?.pinnedURL == nil)
			#expect(store.undoLastAction() != nil)
			#expect(store.tabs[id: childTab.id]?.kind == .pinned && store.tabs[id: childTab.id]?.folderID == folderB.id && store.tabs[id: childTab.id]?.pinnedURL == "https://child.example")
			#expect(store.redoLastAction() != nil)
			#expect(store.tabs[id: childTab.id]?.kind == .today && store.tabs[id: childTab.id]?.folderID == nil)
			#expect(store.undoLastAction() != nil)
			#expect(store.tabs[id: childTab.id]?.kind == .pinned && store.tabs[id: childTab.id]?.folderID == folderB.id)

			store.setTabKind(today2.id, kind: .pinned)
			#expect(store.tabs[id: today2.id]?.kind == .pinned)
			#expect(store.undoLastAction() != nil)
			#expect(store.tabs[id: today2.id]?.kind == .today)
			#expect(store.redoLastAction() != nil)
			#expect(store.tabs[id: today2.id]?.kind == .pinned)
			#expect(store.undoLastAction() != nil)
			#expect(store.tabs[id: today2.id]?.kind == .today)
			store.redoActions.removeAll()

			// Editing space metadata preserves deeper undo entries whose target tab is temporarily closed.
			store.setTabKind(today2.id, kind: .pinned)
			_ = store.closeTab(today2.id, forceDelete: true)
			store.updateSpace(spaceID, name: "Renamed")
			#expect(store.undoLastAction() != nil && store.tabs[id: today2.id]?.kind == .pinned)
			#expect(store.undoLastAction() != nil && store.tabs[id: today2.id]?.kind == .today)
			store.redoActions.removeAll()

			// Cross-profile moveTabToSpace prunes stale old-profile moveTab undo entries.
			let otherProfile = store.createProfile(name: "Other")
			let otherSpace = try #require(store.createSpace(name: "Other Space", iconName: "🧪", profileID: otherProfile.id))
			store.selectSpace(spaceID)
			store.moveTab(today1.id, toKind: .today, spaceID: spaceID, folderID: nil, at: 0)
			#expect(!store.undoActions.isEmpty)
			#expect(store.moveTabToSpace(today1.id, spaceID: otherSpace.id, select: false))
			#expect(store.undoActions.isEmpty)
			#expect(store.moveTabToSpace(today1.id, spaceID: spaceID, select: false))
			store.deleteSpace(otherSpace.id)
			#expect(store.deleteProfile(otherProfile.id))

			// Cross-space reorder undo/redo switches back to the affected space; deleting a space prunes both stacks.
			let workSpace = try #require(store.createSpace(name: "Work", iconName: "💼"))
			#expect(!store.moveTabToSpace(today1.id, spaceID: workSpace.id, select: true))
			#expect(store.tabs[id: today1.id]?.spaceID == workSpace.id && store.activeSpaceID == workSpace.id)
			#expect(store.undoLastAction() != nil && store.tabs[id: today1.id]?.spaceID == spaceID && store.activeSpaceID == spaceID)
			#expect(store.redoLastAction() != nil && store.tabs[id: today1.id]?.spaceID == workSpace.id && store.activeSpaceID == workSpace.id)
			#expect(store.undoLastAction() != nil && store.tabs[id: today1.id]?.spaceID == spaceID)
			store.redoActions.removeAll()
			let workF1 = try #require(store.createFolder(name: "W1", in: workSpace.id))
			let workF2 = try #require(store.createFolder(name: "W2", in: workSpace.id))
			#expect(store.moveFolder(workF2.id, parentFolderID: nil, at: 0))
			store.selectSpace(spaceID)
			#expect(store.activeSpaceID == spaceID)
			#expect(store.undoLastAction() != nil)
			#expect(store.activeSpaceID == workSpace.id)
			expectNoDifference(store.pinnedItems(in: workSpace.id).map(\.id), [workF1.id, workF2.id])
			store.selectSpace(spaceID)
			#expect(store.redoLastAction() != nil)
			#expect(store.activeSpaceID == workSpace.id)
			expectNoDifference(store.pinnedItems(in: workSpace.id).map(\.id), [workF2.id, workF1.id])

			#expect(store.undoLastAction() != nil)
			#expect(!store.redoActions.isEmpty)
			store.deleteSpace(workSpace.id)
			#expect(store.undoMenuTitle(isRedo: false) == nil && store.undoMenuTitle(isRedo: true) == nil)
			#expect(store.undoLastAction() == nil && store.redoLastAction() == nil)

			// Deleting a folder invalidates stale undo and redo entries referencing the deleted folder as item or target.
			#expect(store.moveFolder(folderA.id, parentFolderID: folderB.id, at: 0))
			store.deleteFolder(folderB.id) // recursively removes folderA and unwraps childTab to root
			#expect(store.folders[id: folderA.id] == nil && store.folders[id: folderB.id] == nil)
			#expect(store.tabs[id: childTab.id]?.folderID == nil)
			#expect(store.undoMenuTitle(isRedo: false) == nil && store.undoLastAction() == nil)

			let empty1 = try #require(store.createFolder(name: "E1", in: spaceID))
			let empty2 = try #require(store.createFolder(name: "E2", in: spaceID))
			#expect(store.moveFolder(empty2.id, parentFolderID: empty1.id, at: 0))
			#expect(store.undoLastAction() != nil && store.undoMenuTitle(isRedo: true) == "Redo Reorder")
			store.deleteFolder(empty1.id)
			#expect(store.undoMenuTitle(isRedo: false) == nil && store.undoMenuTitle(isRedo: true) == nil)
			#expect(store.undoLastAction() == nil && store.redoLastAction() == nil)

			// Private store supports in-memory reorder undo and redo.
			let privateStore = BrowserStore.makePrivate(initialURL: URL(string: "https://private1.example")!)
			let pSpaceID = try #require(privateStore.activeSpaceID)
			let pTab1 = try #require(privateStore.todayTabs(in: pSpaceID).first)
			let pTab2 = try #require(privateStore.openTab(url: URL(string: "https://private2.example")!, kind: .today, in: pSpaceID))
			expectNoDifference(privateStore.todayTabs(in: pSpaceID).map(\.id), [pTab2.id, pTab1.id])
			privateStore.moveTab(pTab2.id, toKind: .today, spaceID: pSpaceID, folderID: nil, at: 1)
			expectNoDifference(privateStore.todayTabs(in: pSpaceID).map(\.id), [pTab1.id, pTab2.id])
			#expect(privateStore.undoLastAction() != nil)
			expectNoDifference(privateStore.todayTabs(in: pSpaceID).map(\.id), [pTab2.id, pTab1.id])
			#expect(privateStore.redoLastAction() != nil)
			expectNoDifference(privateStore.todayTabs(in: pSpaceID).map(\.id), [pTab1.id, pTab2.id])
		}

		@Test func `Sidebar drag-and-drop reorders animate via reorder transition on undo and redo, and Edit menu wires smartRedo`() throws {
			let menuController = MainMenuController { _ in MainMenuContext() }
			let editMenu = try #require(menuController.mainMenu.items.first { $0.title == "Edit" }?.submenu)
			let undoItem = try #require(editMenu.items.first { $0.title == "Undo" })
			let redoItem = try #require(editMenu.items.first { $0.title == "Redo" })
			#expect(AppAction(sender: undoItem) == .smartUndo && undoItem.keyEquivalent == "z")
			#expect(AppAction(sender: redoItem) == .smartRedo && redoItem.keyEquivalent == "Z" && redoItem.keyEquivalentModifierMask == [.command, .shift])

			let store = BrowserStore()
			let spaceID = try #require(store.activeSpaceID)

			let folder = try #require(store.createFolder(name: "Docs", in: spaceID))
			let tab1 = try #require(store.openTab(url: URL(string: "https://one.example")!, title: "One", kind: .pinned, in: spaceID))
			let tab2 = try #require(store.openTab(url: URL(string: "https://two.example")!, title: "Two", kind: .pinned, in: spaceID))
			let today1 = try #require(store.openTab(url: URL(string: "https://t1.example")!, title: "T1", kind: .today, in: spaceID))
			let today2 = try #require(store.openTab(url: URL(string: "https://t2.example")!, title: "T2", kind: .today, in: spaceID))

			let sidebar = SidebarViewController(store: store, adblockManager: AdblockManager())
			let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 228, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
			window.isReleasedWhenClosed = false
			window.contentViewController = sidebar
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 228, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()
			defer { window.close() }

			let page = try #require(sidebar.view.recursiveSubviews.compactMap { $0 as? SpacePageView }.first)
			page.reloadOutline(animated: false)

			func rootKinds() -> [SidebarNode.Kind] {
				(0..<page.outlineView(page.outlineView, numberOfChildrenOfItem: nil)).compactMap {
					(page.outlineView(page.outlineView, child: $0, ofItem: nil) as? SidebarNode)?.kind
				}
			}
			func makeDragInfo(type: NSPasteboard.PasteboardType, id: UUID) -> MockDraggingInfo {
				let pb = NSPasteboard.withUniqueName()
				pb.clearContents()
				pb.setString(id.uuidString, forType: type)
				return MockDraggingInfo(pasteboard: pb)
			}

			let initialKinds: [SidebarNode.Kind] = [.folder(folder.id), .tab(tab1.id), .tab(tab2.id), .divider, .newTabButton, .tab(today2.id), .tab(today1.id)]
			expectNoDifference(rootKinds(), initialKinds)

			// Drag folder to bottom of pinned items, then drag today2 below today1.
			#expect(page.outlineView(page.outlineView, acceptDrop: makeDragInfo(type: mosaicFolderDragPasteboardType, id: folder.id), item: nil, childIndex: 3))
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [tab1.id, tab2.id, folder.id])

			let newTabIdx = try #require(rootKinds().firstIndex(of: .newTabButton))
			#expect(page.outlineView(page.outlineView, acceptDrop: makeDragInfo(type: mosaicTabDragPasteboardType, id: today2.id), item: nil, childIndex: newTabIdx + 3))
			expectNoDifference(store.todayTabs(in: spaceID).map(\.id), [today1.id, today2.id])
			#expect(store.undoMenuTitle(isRedo: false) == "Undo Reorder")

			// detectTransition returns .reorder for same-space reorder transitions.
			let beforeStruct = SpacePageView.OutlineStructure(spaceID: spaceID, isPinnedExpanded: true, rootKinds: rootKinds(), childKinds: [:], folderStates: [:])
			let afterStruct = SpacePageView.OutlineStructure(spaceID: spaceID, isPinnedExpanded: true, rootKinds: initialKinds, childKinds: [:], folderStates: [:])
			#expect(SpacePageView.detectTransition(from: beforeStruct, to: afterStruct, pending: .reorder) == .reorder)

			// First undo reverts Today tab order and schedules the .reorder transition.
			sidebar.performBrowserUndo(isRedo: false)
			#expect(page.pendingOutlineTransition == .reorder)
			page.reloadOutline(animated: true)
			#expect(page.pendingOutlineTransition == nil)
			expectNoDifference(store.todayTabs(in: spaceID).map(\.id), [today2.id, today1.id])
			expectNoDifference(rootKinds(), [.tab(tab1.id), .tab(tab2.id), .folder(folder.id), .divider, .newTabButton, .tab(today2.id), .tab(today1.id)])
			#expect(store.redoActions.count == 1)

			// Redo swaps Today tabs back and schedules the .reorder transition.
			sidebar.performBrowserUndo(isRedo: true)
			#expect(page.pendingOutlineTransition == .reorder)
			page.reloadOutline(animated: true)
			expectNoDifference(store.todayTabs(in: spaceID).map(\.id), [today1.id, today2.id])
			expectNoDifference(rootKinds(), [.tab(tab1.id), .tab(tab2.id), .folder(folder.id), .divider, .newTabButton, .tab(today1.id), .tab(today2.id)])

			// Undo twice returns both Today tabs and the folder to their initial order.
			sidebar.performBrowserUndo(isRedo: false)
			page.reloadOutline(animated: false)
			sidebar.performBrowserUndo(isRedo: false)
			#expect(page.pendingOutlineTransition == .reorder)
			page.reloadOutline(animated: false)
			expectNoDifference(store.pinnedItems(in: spaceID).map(\.id), [folder.id, tab1.id, tab2.id])
			expectNoDifference(rootKinds(), initialKinds)
			#expect(store.undoActions.isEmpty && store.redoActions.count == 2)
		}

		@Test func `Undo close tab only activates the reopened tab if it was active when closed`() throws {
			let store = BrowserStore()
			let spaceID = try #require(store.activeSpaceID)

			let pinned = try #require(store.openTab(url: URL(string: "https://pinned.example")!, title: "Pinned", kind: .pinned, in: spaceID))
			let first = try #require(store.openTab(url: URL(string: "https://one.example")!, title: "One", kind: .today, in: spaceID))
			let second = try #require(store.openTab(url: URL(string: "https://two.example")!, title: "Two", kind: .today, in: spaceID))
			_ = try #require(store.openTab(url: URL(string: "https://three.example")!, title: "Three", kind: .today, in: spaceID))
			store.selectTab(second.id)
			#expect(store.activeTabID == second.id)

			// Closing an inactive tab and pressing Cmd+Z reopens it without stealing focus.
			_ = store.closeTab(first.id)
			#expect(store.activeTabID == second.id && store.tabs[id: first.id] == nil)
			#expect(store.undoLastAction() != nil)
			#expect(store.tabs[id: first.id] != nil)
			#expect(store.activeTabID == second.id && store.spaces[id: spaceID]?.activeTabID == second.id)

			// Closing the active tab and pressing Cmd+Z reopens and reactivates it.
			_ = store.closeTab(second.id)
			#expect(store.activeTabID != second.id && store.tabs[id: second.id] == nil)
			#expect(store.undoLastAction() != nil)
			#expect(store.tabs[id: second.id] != nil)
			#expect(store.activeTabID == second.id && store.spaces[id: spaceID]?.activeTabID == second.id)

			// Clear Today with a Today tab active reactivates that exact Today tab on undo, and Shift+Cmd+Z re-clears them.
			_ = store.clearToday(in: spaceID)
			#expect(store.todayTabs(in: spaceID).isEmpty && store.activeTabID == nil)
			#expect(store.undoLastAction() != nil)
			#expect(store.todayTabs(in: spaceID).count == 3 && store.activeTabID == second.id)
			#expect(store.undoMenuTitle(isRedo: true) == "Redo Close Tab")
			#expect(store.redoLastAction() != nil)
			#expect(store.todayTabs(in: spaceID).isEmpty && store.activeTabID == nil)
			#expect(store.undoLastAction() != nil)
			#expect(store.todayTabs(in: spaceID).count == 3 && store.activeTabID == second.id)

			// Auto-archiving expired tabs invalidates stale redo close-tab entries referencing the archived tabs.
			#expect(store.undoMenuTitle(isRedo: true) == "Redo Close Tab")
			let stale = store.now.addingTimeInterval(-24 * 3600)
			for tab in store.todayTabs(in: spaceID) {
				store.updateTab(tab.id) { $0.lastActivatedAt = stale; $0.createdAt = stale }
			}
			store.selectTab(pinned.id)
			#expect(store.archiveExpiredTodayTabs().count == 3)
			#expect(store.undoMenuTitle(isRedo: true) == nil && store.redoLastAction() == nil)

			// Restore fresh Today tabs for the remaining assertions.
			let fresh1 = try #require(store.openTab(url: URL(string: "https://one.example")!, title: "One", kind: .today, in: spaceID, select: false))
			let fresh2 = try #require(store.openTab(url: URL(string: "https://two.example")!, title: "Two", kind: .today, in: spaceID, select: false))
			let fresh3 = try #require(store.openTab(url: URL(string: "https://three.example")!, title: "Three", kind: .today, in: spaceID, select: false))
			_ = (fresh1, fresh2)

			// Clear Today while a pinned tab is active reopens Today tabs without stealing focus from the pinned tab.
			store.selectTab(pinned.id)
			_ = store.clearToday(in: spaceID)
			#expect(store.activeTabID == pinned.id)
			#expect(store.undoLastAction() != nil)
			#expect(store.todayTabs(in: spaceID).count == 3)
			#expect(store.activeTabID == pinned.id && store.spaces[id: spaceID]?.activeTabID == pinned.id)

			// Closing an inactive tab in space A, switching to space B, and undoing reopens it without stealing space/tab focus.
			let workSpace = try #require(store.createSpace(name: "Work", iconName: "💼"))
			let workTab = try #require(store.openTab(url: URL(string: "https://work.example")!, title: "Work", kind: .today, in: workSpace.id))
			store.selectSpace(spaceID)
			store.selectTab(fresh2.id)
			_ = store.closeTab(fresh3.id)
			store.selectSpace(workSpace.id)
			#expect(store.activeSpaceID == workSpace.id && store.activeTabID == workTab.id)
			#expect(store.undoLastAction() != nil)
			#expect(store.tabs[id: fresh3.id] != nil)
			#expect(store.activeSpaceID == workSpace.id && store.activeTabID == workTab.id)
			// Redoing the inactive tab close from another space removes it without stealing focus from Space B.
			#expect(store.redoLastAction() != nil)
			#expect(store.tabs[id: fresh3.id] == nil)
			#expect(store.activeSpaceID == workSpace.id && store.activeTabID == workTab.id)
		}

		@Test func `Tab metadata and selection updates only reconfigure affected sidebar rows`() async throws {
			let store = BrowserStore()
			let spaceID = try #require(store.activeSpaceID)
			let folder = try #require(store.createFolder(name: "Docs", in: spaceID))
			let pinned = try #require(store.openTab(url: URL(string: "https://pinned.example")!, title: "Pinned", kind: .pinned, in: spaceID))
			let tab1 = try #require(store.openTab(url: URL(string: "https://one.example")!, title: "One", kind: .today, in: spaceID))
			let tab2 = try #require(store.openTab(url: URL(string: "https://two.example")!, title: "Two", kind: .today, in: spaceID))
			let tab3 = try #require(store.openTab(url: URL(string: "https://three.example")!, title: "Three", kind: .today, in: spaceID))

			let sidebar = SidebarViewController(store: store, adblockManager: AdblockManager())
			let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 228, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
			window.isReleasedWhenClosed = false
			window.contentViewController = sidebar
			window.setContentSize(NSSize(width: 228, height: 700))
			hideTestWindow(window)
			window.layoutIfNeeded()
			defer { window.close() }

			let page = try #require(sidebar.view.recursiveSubviews.compactMap { $0 as? SpacePageView }.first)
			page.layoutSubtreeIfNeeded()
			page.outlineView.tile()
			page.outlineView.layoutSubtreeIfNeeded()
			window.displayIfNeeded()
			try await Task.sleep(for: .milliseconds(50))

			func cell<T: NSView>(for kind: SidebarNode.Kind, as _: T.Type = T.self) throws -> T {
				let row = try #require((0..<page.outlineView.numberOfRows).first {
					(page.outlineView.item(atRow: $0) as? SidebarNode)?.kind == kind
				})
				return try #require(page.outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? T)
			}

			let cell1: SidebarTabCellView = try cell(for: .tab(tab1.id))
			let cell2: SidebarTabCellView = try cell(for: .tab(tab2.id))
			let cell3: SidebarTabCellView = try cell(for: .tab(tab3.id))
			let cellPinned: SidebarTabCellView = try cell(for: .tab(pinned.id))
			let folderCell: SidebarFolderCellView = try cell(for: .folder(folder.id))

			// Place sentinels that `configure(...)` overwrites whenever a cell actually re-renders.
			func armSentinels() {
				for c in [cell1, cell2, cell3, cellPinned] { c.toolTip = "untouched" }
				folderCell.collapseIconView?.image = nil
			}

			// Updating tab1's title reconfigures ONLY cell1.
			armSentinels()
			store.updateTabTitle(tab1.id, title: "One Updated")
			#expect(await eventually { cell1.toolTip == "One Updated\nhttps://one.example" })
			try await Task.sleep(for: .milliseconds(50))
			#expect(cell2.toolTip == "untouched")
			#expect(cell3.toolTip == "untouched")
			#expect(cellPinned.toolTip == "untouched")
			#expect(folderCell.collapseIconView?.image == nil)

			// Switching active tab (same outline structure) reconfigures ONLY the deselected & newly selected rows.
			#expect(store.activeTabID == tab3.id)
			armSentinels()
			store.selectTab(tab2.id)
			#expect(await eventually {
				cell2.toolTip == "Two\nhttps://two.example" && cell3.toolTip == "Three\nhttps://three.example"
			})
			try await Task.sleep(for: .milliseconds(50))
			#expect(cell1.toolTip == "untouched")
			#expect(cellPinned.toolTip == "untouched")
			#expect(folderCell.collapseIconView?.image == nil)
		}
	}
}

@MainActor
private final class MockDraggingInfo: NSObject, @MainActor NSDraggingInfo {
	let draggingPasteboard: NSPasteboard
	init(pasteboard: NSPasteboard) { self.draggingPasteboard = pasteboard }
	var draggingDestinationWindow: NSWindow? { nil }
	var draggingSourceOperationMask: NSDragOperation { .move }
	var draggingLocation: NSPoint { .zero }
	var draggedImageLocation: NSPoint { .zero }
	var draggedImage: NSImage? { nil }
	var draggingSource: Any? { nil }
	var draggingSequenceNumber: Int { 0 }
	func slideDraggedImage(to _: NSPoint) {}
	var draggingFormation: NSDraggingFormation { get { .default } set {} }
	var animatesToDestination: Bool { get { false } set {} }
	var numberOfValidItemsForDrop: Int { get { 1 } set {} }
	func enumerateDraggingItems(options _: NSDraggingItemEnumerationOptions, for _: NSView?, classes _: [AnyClass], searchOptions _: [NSPasteboard.ReadingOptionKey: Any], using _: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
	var springLoadingHighlight: NSSpringLoadingHighlight { .none }
	func resetSpringLoading() {}
}
