import Testing
import CustomDump
import Foundation
@testable import Mosaic

extension CoreSuite {
	@Suite("Tab Lifecycle Policy, Switcher State & Runtime State")
	struct TabLifecyclePolicyTests {
		private static let giB: UInt64 = 1024 * 1024 * 1024
		private static let budget = TabLifecycleBudget(liveTabCap: 16, suspendAfter: 300, hibernateAfter: 1200, footprintLimitBytes: 6 * giB)

		@Test func `Planner enforces Tier-1 suspend, Tier-2 hibernate, and exemptions across normal and critical pressure`() {
			let (exemptID, favID, protectedID, freshWarmID, suspendMeID, hibernateMeID) = (UUID(), UUID(), UUID(), UUID(), UUID(), UUID())
			let candidates: [TabLifecycleCandidate] = [
				.stub(id: exemptID, sleepState: .active, idleSeconds: 2000, isExempt: true),
				.stub(idleSeconds: 2000, isExempt: true),
				.stub(id: favID, kind: .favorite, idleSeconds: 2000),
				.stub(id: protectedID, idleSeconds: 2000, isHibernationProtected: true),
				.stub(id: freshWarmID, idleSeconds: 60),
				.stub(id: suspendMeID, idleSeconds: 400),
				.stub(id: hibernateMeID, kind: .pinned, sleepState: .suspended, idleSeconds: 2000),
			]

			let normal = TabLifecyclePlanner.plan(candidates: candidates, now: testBaseDate, budget: Self.budget, pressure: .normal)
			expectNoDifference(Set(normal.toSuspend), [favID, protectedID, suspendMeID])
			expectNoDifference(normal.toHibernate, [hibernateMeID])

			let critical = TabLifecyclePlanner.plan(candidates: candidates, now: testBaseDate, budget: Self.budget, pressure: .critical)
			#expect(critical.toSuspend.isEmpty && !critical.toHibernate.contains(exemptID) && !critical.toHibernate.contains(protectedID))
			expectNoDifference(Set(critical.toHibernate), [favID, freshWarmID, suspendMeID, hibernateMeID])
		}

		@Test func `Warning pressure evicts heaviest solo Today tabs first and tightens expiry under cap`() {
			let (activeID, heavySoloID, lightSharedID) = (UUID(), UUID(), UUID())
			let candidates: [TabLifecycleCandidate] = [
				.stub(id: activeID, sleepState: .active, isExempt: true),
				.stub(id: heavySoloID, footprintMB: 800, sharedProcessCount: 1),
				.stub(id: lightSharedID, kind: .pinned, footprintMB: 40, runningServiceWorkers: true, sharedProcessCount: 4),
			] + (0..<7).map { TabLifecycleCandidate.stub(idleSeconds: Double(40 + $0 * 5)) }

			let decision = TabLifecyclePlanner.plan(candidates: candidates, now: testBaseDate, budget: Self.budget, pressure: .warning)
			#expect(decision.toHibernate.count == 4 && decision.toHibernate.first == heavySoloID)
			#expect(!decision.toHibernate.contains(activeID) && !decision.toHibernate.contains(lightSharedID))

			let expiredID = UUID()
			let calmBudget = TabLifecycleBudget.forState(thermalState: .nominal, isLowPowerMode: false, physicalMemoryBytes: 128 * Self.giB)
			let underCap = [TabLifecycleCandidate.stub(id: activeID, sleepState: .active, isExempt: true), .stub(id: expiredID, sleepState: .suspended, idleSeconds: 1800)]
			expectNoDifference(TabLifecyclePlanner.plan(candidates: underCap, now: testBaseDate, budget: calmBudget, pressure: .warning).toHibernate, [expiredID])
		}

		@Test func `Footprint ceiling trims proportionally to 80% target without cliff eviction and covers low tab counts`() {
			let (activeID, big1ID, big2ID, big3ID, heavyFavID, lightFavID) = (UUID(), UUID(), UUID(), UUID(), UUID(), UUID())
			let budget128 = TabLifecycleBudget.forState(thermalState: .nominal, isLowPowerMode: false, physicalMemoryBytes: 128 * Self.giB)

			// 14 live tabs over 12 GiB ceiling (80% target = 9.6 GiB): trim only the heaviest tabs until <= 9.6 GiB (not down to cap 6).
			let wideCandidates: [TabLifecycleCandidate] = [
				.stub(id: activeID, sleepState: .active, isExempt: true, footprintMB: 1024),
				.stub(id: heavyFavID, kind: .favorite, idleSeconds: 400, footprintMB: 1600),
				.stub(id: lightFavID, kind: .favorite, idleSeconds: 400, footprintMB: 300),
				.stub(id: big1ID, idleSeconds: 200, footprintMB: 1400),
				.stub(id: big2ID, idleSeconds: 200, footprintMB: 1400),
				.stub(id: big3ID, idleSeconds: 200, footprintMB: 1200),
			] + (0..<8).map { TabLifecycleCandidate.stub(idleSeconds: Double(40 + $0 * 5), footprintMB: 500) }

			let overCeiling = TabLifecyclePlanner.plan(
				candidates: wideCandidates, now: testBaseDate, budget: budget128, pressure: .normal,
				totalWebContentFootprintBytes: 13000 * 1024 * 1024
			)
			expectNoDifference(Set(overCeiling.toHibernate), [big1ID, big2ID, big3ID])
			expectNoDifference(Set(overCeiling.toSuspend), [heavyFavID, lightFavID])

			let underCeiling = TabLifecyclePlanner.plan(
				candidates: wideCandidates, now: testBaseDate, budget: budget128, pressure: .normal,
				totalWebContentFootprintBytes: 8 * Self.giB
			)
			#expect(underCeiling.toHibernate.isEmpty)
			expectNoDifference(Set(underCeiling.toSuspend), [heavyFavID, lightFavID])

			// Fewer than 6 live tabs still reclaim memory when total footprint crosses ceiling.
			let budget16 = TabLifecycleBudget.forState(thermalState: .nominal, isLowPowerMode: false, physicalMemoryBytes: 16 * Self.giB)
			let (aID, bID, cID) = (UUID(), UUID(), UUID())
			let lowCount: [TabLifecycleCandidate] = [
				.stub(id: activeID, sleepState: .active, isExempt: true, footprintMB: 400),
				.stub(id: aID, idleSeconds: 180, footprintMB: 1200),
				.stub(id: bID, idleSeconds: 120, footprintMB: 1100),
				.stub(id: cID, idleSeconds: 60, footprintMB: 1000),
			]
			let lowDecision = TabLifecyclePlanner.plan(
				candidates: lowCount, now: testBaseDate, budget: budget16, pressure: .normal,
				totalWebContentFootprintBytes: 3700 * 1024 * 1024
			)
			expectNoDifference(lowDecision.toHibernate, [aID, bID])

			// Evicting a runaway tab that drops projected footprint below the 80% target avoids evicting healthy tabs.
			let budget32 = TabLifecycleBudget.forState(thermalState: .nominal, isLowPowerMode: false, physicalMemoryBytes: 32 * Self.giB)
			let runawayID = UUID()
			let withRunaway: [TabLifecycleCandidate] = [
				.stub(id: activeID, sleepState: .active, isExempt: true, footprintMB: 500),
				.stub(id: runawayID, sleepState: .suspended, idleSeconds: 400, footprintMB: 2000),
			] + (0..<6).map { TabLifecycleCandidate.stub(idleSeconds: Double(60 + $0 * 10), footprintMB: 400) }
			let runawayDecision = TabLifecyclePlanner.plan(
				candidates: withRunaway, now: testBaseDate, budget: budget32, pressure: .normal,
				totalWebContentFootprintBytes: 5000 * 1024 * 1024
			)
			expectNoDifference(runawayDecision.toHibernate, [runawayID])

			// Logarithmic age weight keeps a 2.5h tiny tab from outranking a 1.2 GiB memory hog.
			let staleTiny = TabLifecycleCandidate.stub(idleSeconds: 9000, footprintMB: 50)
			let recentHog = TabLifecycleCandidate.stub(idleSeconds: 900, footprintMB: 1200)
			#expect(TabLifecyclePlanner.evictionScore(for: recentHog, now: testBaseDate) > TabLifecyclePlanner.evictionScore(for: staleTiny, now: testBaseDate))
		}

		@Test func `Budget scales with RAM, thermal state, and Low Power Mode, and calm memory defers idle hibernation`() {
			let budget8 = TabLifecycleBudget.forState(thermalState: .nominal, isLowPowerMode: false, physicalMemoryBytes: 8 * Self.giB)
			let budget16 = TabLifecycleBudget.forState(thermalState: .nominal, isLowPowerMode: false, physicalMemoryBytes: 16 * Self.giB)
			let budget32 = TabLifecycleBudget.forState(thermalState: .nominal, isLowPowerMode: false, physicalMemoryBytes: 32 * Self.giB)
			let budget64 = TabLifecycleBudget.forState(thermalState: .nominal, isLowPowerMode: false, physicalMemoryBytes: 64 * Self.giB)
			let budget128 = TabLifecycleBudget.forState(thermalState: .nominal, isLowPowerMode: false, physicalMemoryBytes: 128 * Self.giB)
			let serious128 = TabLifecycleBudget.forState(thermalState: .serious, isLowPowerMode: false, physicalMemoryBytes: 128 * Self.giB)
			let lowPower128 = TabLifecycleBudget.forState(thermalState: .nominal, isLowPowerMode: true, physicalMemoryBytes: 128 * Self.giB)

			#expect(budget16.liveTabCap == 16 && budget32.liveTabCap == 32 && budget128.liveTabCap == 48)
			#expect(budget128.suspendAfter == 300 && budget128.hibernateAfter == 10800)
			#expect(serious128.liveTabCap == 16 && serious128.suspendAfter == 180 && serious128.hibernateAfter == 3600)
			#expect(lowPower128.liveTabCap == 6 && lowPower128.suspendAfter == 120 && lowPower128.hibernateAfter == 1200)
			#expect(budget8.footprintLimitBytes == 2560 * 1024 * 1024)
			#expect(budget64.footprintLimitBytes == (64 * Self.giB * 3) / 20)
			#expect(budget128.footprintLimitBytes == 12 * Self.giB)

			let (idle30mID, abandonedID, runawayID, sharedHeavyID, heavyFavID) = (UUID(), UUID(), UUID(), UUID(), UUID())
			let candidates: [TabLifecycleCandidate] = [
				.stub(sleepState: .active, isExempt: true, footprintMB: 400),
				.stub(id: idle30mID, sleepState: .warm, idleSeconds: 1800, footprintMB: 250),
				.stub(id: abandonedID, sleepState: .suspended, idleSeconds: 11000, footprintMB: 200),
				.stub(id: runawayID, sleepState: .suspended, idleSeconds: 400, footprintMB: 1600, sharedProcessCount: 1),
				.stub(id: sharedHeavyID, sleepState: .warm, idleSeconds: 400, footprintMB: 1600, sharedProcessCount: 2),
				.stub(id: heavyFavID, kind: .favorite, sleepState: .warm, idleSeconds: 400, footprintMB: 1800),
			]

			let calm = TabLifecyclePlanner.plan(candidates: candidates, now: testBaseDate, budget: budget128, pressure: .normal, totalWebContentFootprintBytes: 4 * Self.giB)
			expectNoDifference(Set(calm.toHibernate), [abandonedID, runawayID])
			expectNoDifference(Set(calm.toSuspend), [idle30mID, sharedHeavyID, heavyFavID])
		}

		@Test func `WebTabCrashReloadLimiter caps reloads within sliding window and recovers afterward`() {
			var limiter = WebTabCrashReloadLimiter(maxReloads: 2, windowSeconds: 15)
			let outcomes = [0.0, 0.7, 1.4, 10.0, 15.1, 16.0, 16.5].map { limiter.shouldAutoReload(at: testBaseDate.addingTimeInterval($0)) }
			expectNoDifference(outcomes, [true, true, false, false, true, true, false])
		}

		@Test func `TabSwitcherState ignores single tab, toggles MRU on commit, wraps, and resets on cancel`() {
			let (t1, t2, t3) = (TabRecord.stub(title: "One"), TabRecord.stub(title: "Two"), TabRecord.stub(title: "Three"))
			var state = TabSwitcherState()

			let singleBegan = state.begin(tabs: [t1], activeTabID: t1.id, backward: false)
			#expect(!singleBegan && !state.isActive)

			let forwardBegan = state.begin(tabs: [t1, t2, t3], activeTabID: t1.id, backward: false)
			#expect(forwardBegan && state.selectedIndex == 1)
			let committed = state.commit()
			#expect(committed?.id == t2.id && !state.isActive)

			let stepBegan = state.begin(tabs: [t1, t2, t3], activeTabID: t1.id, backward: false)
			#expect(stepBegan)
			state.step(delta: 1); #expect(state.selectedIndex == 2)
			state.step(delta: 1); #expect(state.selectedIndex == 0)
			state.step(delta: -1); #expect(state.selectedIndex == 2)
			state.cancel()
			#expect(!state.isActive && state.selectedTab == nil)

			let backwardBegan = state.begin(tabs: [t1, t2, t3], activeTabID: t1.id, backward: true)
			#expect(backwardBegan && state.selectedTab?.id == t3.id)
		}

		@Test @MainActor func `MosaicEngineRuntime isolates private data stores and deduplicates preconnect per profile origin with TTL`() throws {
			let runtime = MosaicEngineRuntime()
			let (profileA, profileB) = (UUID(), UUID())

			let a1 = runtime.dataStore(for: profileA, isPrivate: true)
			let a2 = runtime.dataStore(for: profileA, isPrivate: true)
			let b1 = runtime.dataStore(for: profileB, isPrivate: true)
			#expect(!a1.isPersistent && a1 === a2 && a1 !== b1)

			runtime.releasePrivateDataStore(for: profileA)
			#expect(runtime.dataStore(for: profileA, isPrivate: true) !== a1)
			runtime.releasePrivateDataStore(for: profileA)
			runtime.releasePrivateDataStore(for: profileB)

			let url1 = try #require(URL(string: "https://example.com/articles/1"))
			let url2 = try #require(URL(string: "https://example.com/articles/2"))
			let mailto = try #require(URL(string: "mailto:hi@example.com"))
			#expect(runtime.claimPreconnectOrigin(for: url1, profileID: profileA, now: testBaseDate) != nil)
			#expect(runtime.claimPreconnectOrigin(for: url2, profileID: profileA, now: testBaseDate.addingTimeInterval(2)) == nil)
			#expect(runtime.claimPreconnectOrigin(for: url2, profileID: profileB, now: testBaseDate.addingTimeInterval(2)) != nil)
			#expect(runtime.claimPreconnectOrigin(for: url2, profileID: profileA, now: testBaseDate.addingTimeInterval(16)) != nil)
			#expect(runtime.claimPreconnectOrigin(for: mailto, profileID: profileA, now: testBaseDate) == nil)
		}
	}
}
