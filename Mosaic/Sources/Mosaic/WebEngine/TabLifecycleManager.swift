import os
import AppKit
import WebKitSPI
import Foundation
import Dependencies

@MainActor
final class TabLifecycleManager {
	private let pool: WebTabPool
	private let downloadManager: DownloadManager
	private let logger = Logger(subsystem: "build.miguel.Mosaic", category: "Lifecycle")

	@Dependency(\.date.now) private var now
	private var tasks: [Task<Void, Never>] = []
	private var pressureSource: (any DispatchSourceMemoryPressure)?
	private var activeSweepTask: Task<TabLifecycleDecision, Never>?
	private var sweepGeneration = 0
	private var pendingPressure: MemoryPressureLevel?

	var onAutoArchiveTick: (() -> Void)?

	private var runtime: MosaicEngineRuntime { pool.runtime }

	init(pool: WebTabPool, downloadManager: DownloadManager = .shared) {
		self.pool = pool
		self.downloadManager = downloadManager
	}

	func start() {
		guard tasks.isEmpty else { return }

		let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
		source.setEventHandler { [weak self, weak source] in
			guard let source else { return }
			let level: MemoryPressureLevel = source.data.contains(.critical) ? .critical : .warning
			Task { @MainActor [weak self] in await self?.handleMemoryPressure(level) }
		}
		source.resume()
		pressureSource = source

		tasks = [
			Task { [weak self] in
				for await _ in NotificationCenter.default.messages(of: ProcessInfo.processInfo, for: .thermalStateDidChange) {
					PerformanceMonitor.shared.log("thermal.change") { ["state": ProcessInfo.processInfo.thermalState.perfName] }
					await self?.evaluateNow()
				}
			},
			Task { [weak self] in
				for await _ in NotificationCenter.default.messages(of: ProcessInfo.processInfo, for: .powerStateDidChange) {
					PerformanceMonitor.shared.log("power.change") { ["low_power": ProcessInfo.processInfo.isLowPowerModeEnabled] }
					await self?.evaluateNow()
				}
			},
			every(.seconds(60)) { await $0.evaluateNow() },
			every(.seconds(900), immediately: true) { await $0.runAutoArchiveNow() },
		]
	}

	func stop() {
		tasks.forEach { $0.cancel() }
		tasks.removeAll()
		pressureSource?.cancel()
		pressureSource = nil
		sweepGeneration &+= 1
		activeSweepTask?.cancel()
		activeSweepTask = nil
		pendingPressure = nil
	}

	private var isFullscreenActive: Bool {
		pool.liveSessions.contains { $0.webView.isInFullscreenSession }
			|| NSApp.windows.contains { $0.isVisible && ($0.styleMask.contains(.fullScreen) || NSStringFromClass(type(of: $0)).contains("FullScreen")) }
	}

	func handleMemoryPressure(_ level: MemoryPressureLevel) async {
		let liveBefore = pool.liveTabCount
		await PerformanceMonitor.shared.measure("lifecycle.pressure", signpost: true) {
			pool.host?.mcpController?.clearSnapshotCache()
			await evaluateNow(pressure: level)
			let fullscreen = isFullscreenActive
			// Avoid stalling an active fullscreen video's JS/compositor with global pool GC or SW termination.
			if !fullscreen {
				runtime.handleMemoryPressure(critical: level == .critical)
			}
			return fullscreen
		} fields: { fullscreen in
			["level": "\(level)", "fullscreen": fullscreen, "live_before": liveBefore, "live_after": pool.liveTabCount]
		}
	}

	@discardableResult
	func evaluateNow(pressure: MemoryPressureLevel = .normal) async -> TabLifecycleDecision {
		if let inFlight = activeSweepTask {
			pendingPressure = max(pendingPressure ?? .normal, pressure)
			_ = await inFlight.value
			return .empty
		}
		sweepGeneration &+= 1
		let generation = sweepGeneration
		let task = Task { @MainActor [weak self] () -> TabLifecycleDecision in
			guard let self else { return .empty }
			defer {
				if self.sweepGeneration == generation {
					self.activeSweepTask = nil
				}
			}
			let first = await self.runSweep(pressure: pressure)
			while !Task.isCancelled, let queued = self.pendingPressure {
				self.pendingPressure = nil
				_ = await self.runSweep(pressure: queued)
			}
			return first
		}
		activeSweepTask = task
		return await task.value
	}

	private func runSweep(pressure: MemoryPressureLevel) async -> TabLifecycleDecision {
		defer { runtime.extensionManager?.unloadIdleLazyExtensions(pressure: pressure) }

		let liveSessions = pool.liveSessions.filter { !$0.isPrivate }
		guard let store = pool.store, !liveSessions.isEmpty else {
			return .empty
		}

		var span = PerformanceMonitor.shared.begin("lifecycle.sweep", signpost: true)
		defer { span.end() }

		var processes: [pid_t: (snap: _WKWebContentProcessInfo, footprint: UInt64)] = [:]
		var totalFootprintBytes: UInt64 = 0
		for snap in MosaicProcessPool.webContentProcessInfo() where processes[snap.pid] == nil {
			let footprint = Self.physicalFootprintBytes(for: snap.pid)
			processes[snap.pid] = (snap, footprint)
			totalFootprintBytes &+= footprint
		}

		let downloadTabs = downloadManager.activeDownloadTabIDs
		let evaluationTime = now
		let handoffStore = pool.host?.mcpController?.handoffStore

		let candidates: [TabLifecycleCandidate] = liveSessions.compactMap { session in
			guard let tab = store.tabs[id: session.tabID] else { return nil }
			let pid = session.webView.webProcessPID
			let proc = processes[pid]
			let isExempt = store.activeTabID == session.tabID
				|| hasActiveMedia(in: session)
				|| downloadTabs.contains(session.tabID)
				|| store.agentActivities[session.tabID]?.isAtWork(at: evaluationTime) == true
				|| handoffStore?.isHandedOff(session.tabID) == true
			return TabLifecycleCandidate(
				tabID: session.tabID,
				kind: tab.kind,
				sleepState: session.runtimeState.sleepState,
				idleSince: session.warmSince ?? tab.lastActiveAt,
				isExempt: isExempt,
				isHibernationProtected: session.isHibernationProtected,
				physicalFootprintBytes: proc?.footprint ?? Self.physicalFootprintBytes(for: pid),
				runningServiceWorkers: proc?.snap.runningServiceWorkers ?? false,
				sharedProcessWebViewCount: max(1, proc?.snap.webViews?.count ?? 1)
			)
		}

		let budget = TabLifecycleBudget.current()
		let decision = TabLifecyclePlanner.plan(
			candidates: candidates,
			now: evaluationTime,
			budget: budget,
			pressure: pressure,
			totalWebContentFootprintBytes: totalFootprintBytes
		)

		let captureSnapshot = pressure != .critical
		await runBatch(decision.toHibernate) { tabID in
			_ = await self.pool.hibernateTab(tabID, captureSnapshot: captureSnapshot, checkBeforeUnload: true)
		}
		// Under OS memory pressure, handleMemoryPressure owns process-cache clearing; on routine footprint
		// reclamation, clear only after hibernating tabs and never while fullscreen video is active.
		if pressure == .normal, !decision.toHibernate.isEmpty, totalFootprintBytes >= budget.footprintLimitBytes, !isFullscreenActive {
			runtime.clearWebProcessCache()
		}
		await runBatch(decision.toSuspend) { tabID in
			_ = await self.pool.suspendTab(tabID)
		}

		if !decision.toHibernate.isEmpty || !decision.toSuspend.isEmpty {
			logger.info("Lifecycle sweep suspended=\(decision.toSuspend.count) hibernated=\(decision.toHibernate.count) live=\(self.pool.liveTabCount)")
		}
		span.finish(
			minMs: 20,
			always: !decision.toHibernate.isEmpty || !decision.toSuspend.isEmpty || pressure != .normal
		) { [
			"pressure": "\(pressure)",
			"hibernated": decision.toHibernate.count,
			"suspended": decision.toSuspend.count,
			"live": pool.liveTabCount,
			"cap": budget.liveTabCap,
			"web_mem_mb": Perf.mb(totalFootprintBytes),
			"limit_mb": Perf.mb(budget.footprintLimitBytes),
		] }
		return decision
	}

	func runAutoArchiveNow() async {
		await PerformanceMonitor.shared.withSignpost("lifecycle.auto_archive") {
			var exempt = downloadManager.activeDownloadTabIDs
			for session in pool.liveSessions where hasActiveMedia(in: session) || session.isHibernationProtected {
				exempt.insert(session.tabID)
			}
			if let store = pool.store {
				for tab in store.expiredTodayTabs(exemptIDs: exempt) {
					if pool.host?.hasOpenPeek(for: tab.id) == true {
						exempt.insert(tab.id)
					} else if let session = pool.session(for: tab.id), !(await session.probeBeforeUnloadForLifecycle()) {
						exempt.insert(tab.id)
					}
				}
				_ = store.archiveExpiredTodayTabs(exemptIDs: exempt)
			}
			onAutoArchiveTick?()
		}
	}

	private func every(_ interval: Duration, immediately: Bool = false, _ work: @escaping @MainActor (TabLifecycleManager) async -> Void) -> Task<Void, Never> {
		Task { [weak self] in
			if immediately, let self { await work(self) }
			while !Task.isCancelled {
				try? await Task.sleep(for: interval)
				guard !Task.isCancelled, let self else { break }
				await work(self)
			}
		}
	}

	private func runBatch(_ tabIDs: [UUID], action: @escaping @MainActor (UUID) async -> Void) async {
		guard !tabIDs.isEmpty else { return }
		await withTaskGroup(of: Void.self) { group in
			for tabID in tabIDs {
				group.addTask { await action(tabID) }
			}
		}
	}

	private func hasActiveMedia(in session: WebTabSession) -> Bool {
		session.isAudioPlaying || session.isPictureInPicture || session.runtimeState.hasActiveMediaCapture || session.webView.isInFullscreenSession
	}

	static func physicalFootprintBytes(for pid: pid_t) -> UInt64 {
		PerformanceProcessUsage.sample(pid: pid)?.physicalFootprintBytes ?? 0
	}
}
