import Foundation

enum MemoryPressureLevel: Int, Comparable, Hashable, Sendable {
	case normal, warning, critical
	static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

struct TabLifecycleBudget: Equatable, Sendable {
	/// Idle background tabs at or above 1.5 GiB hibernate proactively once past the suspend threshold.
	static let heavyTabBytes: UInt64 = 1536 * 1024 * 1024
	static let warningLiveTabCap = 6
	static let warningHibernateAfter: TimeInterval = 1200

	let liveTabCap: Int
	let suspendAfter: TimeInterval
	let hibernateAfter: TimeInterval
	let footprintLimitBytes: UInt64

	static func current() -> Self {
		let info = ProcessInfo.processInfo
		return forState(thermalState: info.thermalState, isLowPowerMode: info.isLowPowerModeEnabled, physicalMemoryBytes: info.physicalMemory)
	}

	static func forState(
		thermalState: ProcessInfo.ThermalState,
		isLowPowerMode: Bool,
		physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
	) -> Self {
		let giB: UInt64 = 1024 * 1024 * 1024
		let footprintLimit = min(12 * giB, max(2560 * 1024 * 1024, (physicalMemoryBytes * 3) / 20))
		let (normalCap, seriousCap) = switch physicalMemoryBytes / giB {
			case ..<24: (16, 10)
			case ..<96: (32, 16)
			default: (48, 16)
		}
		let (cap, suspend, hibernate): (Int, TimeInterval, TimeInterval) =
			if isLowPowerMode || thermalState == .critical {
				(warningLiveTabCap, 120, warningHibernateAfter)
			} else if thermalState == .serious {
				(seriousCap, 180, 3600)
			} else {
				(normalCap, 300, 10800)
			}
		return Self(liveTabCap: cap, suspendAfter: suspend, hibernateAfter: hibernate, footprintLimitBytes: footprintLimit)
	}
}

struct TabLifecycleCandidate: Equatable, Sendable {
	let tabID: UUID
	let kind: TabKind
	let sleepState: TabSleepState
	let idleSince: Date
	var isExempt = false
	var isHibernationProtected = false
	var physicalFootprintBytes: UInt64 = 0
	var runningServiceWorkers = false
	var sharedProcessWebViewCount = 1

	var proportionalFootprintBytes: UInt64 {
		physicalFootprintBytes / UInt64(max(1, sharedProcessWebViewCount))
	}
}

struct TabLifecycleDecision: Equatable, Sendable {
	static let empty = Self()
	var toSuspend: [UUID] = []
	var toHibernate: [UUID] = []
}

enum TabLifecyclePlanner: Sendable {
	static func evictionScore(for candidate: TabLifecycleCandidate, now: Date) -> Double {
		let idleSeconds = max(0, now.timeIntervalSince(candidate.idleSince))
		let reclaimableMB = Double(candidate.proportionalFootprintBytes) / (1024 * 1024)
		let kindBias: Double = switch candidate.kind {
			case .today, .agent: 1.0
			case .pinned: 0.0
			case .favorite: -1.5
		}
		return (reclaimableMB / 80.0)
			+ log2(1.0 + idleSeconds / 300.0)
			+ (candidate.sleepState == .suspended ? 0.5 : 0.0)
			+ (candidate.runningServiceWorkers ? -0.75 : 0.0)
			+ kindBias
	}

	static func plan(
		candidates: [TabLifecycleCandidate],
		now: Date,
		budget: TabLifecycleBudget,
		pressure: MemoryPressureLevel,
		totalWebContentFootprintBytes: UInt64 = 0
	) -> TabLifecycleDecision {
		let live = candidates.filter(\.sleepState.isLive)
		let rank: ([TabLifecycleCandidate]) -> [TabLifecycleCandidate] = {
			$0.sorted {
				let (ls, rs) = (evictionScore(for: $0, now: now), evictionScore(for: $1, now: now))
				return ls != rs ? ls > rs : $0.idleSince < $1.idleSince
			}
		}

		// Emergency: OS critical pressure evicts every hibernatable tab (including Favorites).
		if pressure == .critical {
			let evict = rank(live.filter { !$0.isExempt && !$0.isHibernationProtected }).map(\.tabID)
			return TabLifecycleDecision(toHibernate: evict)
		}

		let hibernateAfter = pressure == .warning ? min(budget.hibernateAfter, TabLifecycleBudget.warningHibernateAfter) : budget.hibernateAfter
		let cap = pressure == .warning ? min(budget.liveTabCap, TabLifecycleBudget.warningLiveTabCap) : budget.liveTabCap
		let overFootprint = budget.footprintLimitBytes > 0 && totalWebContentFootprintBytes >= budget.footprintLimitBytes
		let footprintTarget = (budget.footprintLimitBytes * 4) / 5
		var projectedFootprint = totalWebContentFootprintBytes
		var toHibernate: [UUID] = []
		var hibernated: Set<UUID> = []

		func evict(_ candidate: TabLifecycleCandidate) {
			toHibernate.append(candidate.tabID)
			hibernated.insert(candidate.tabID)
			projectedFootprint -= min(projectedFootprint, candidate.proportionalFootprintBytes)
		}

		let eligible = live.filter { !$0.isExempt && $0.kind != .favorite && !$0.isHibernationProtected }

		// 1. Hibernate abandoned tabs (idle backstop) and individual runaway tabs (>= 1.5 GiB).
		eligible
			.filter {
				let idle = now.timeIntervalSince($0.idleSince)
				return idle >= hibernateAfter || (idle >= budget.suspendAfter && $0.proportionalFootprintBytes >= TabLifecycleBudget.heavyTabBytes)
			}
			.sorted { $0.idleSince < $1.idleSince }
			.forEach(evict)

		// 2. Reclaim until within both the live-tab cap and (when triggered) 80% of the footprint ceiling.
		for candidate in rank(eligible.filter { !hibernated.contains($0.tabID) }) {
			let overCap = (live.count - hibernated.count) > cap
			let needFootprint = overFootprint && projectedFootprint > footprintTarget
			guard overCap || needFootprint else { break }
			if !overCap, candidate.proportionalFootprintBytes == 0 { continue }
			evict(candidate)
		}

		// 3. Tier-1 suspend remaining idle warm tabs (including Favorites; preserves DOM and scroll position).
		let toSuspend = live
			.filter {
				!$0.isExempt && !hibernated.contains($0.tabID) && $0.sleepState == .warm
					&& now.timeIntervalSince($0.idleSince) >= budget.suspendAfter
			}
			.sorted { $0.idleSince < $1.idleSince }
			.map(\.tabID)

		return TabLifecycleDecision(toSuspend: toSuspend, toHibernate: toHibernate)
	}
}
