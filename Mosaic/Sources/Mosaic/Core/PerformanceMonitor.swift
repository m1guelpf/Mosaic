import os
import AppKit
import Darwin
import Sharing
import Foundation
import SwiftNavigation

protocol PerfValue {
	var perfFormatted: String? { get }
}

extension String: PerfValue {
	var perfFormatted: String? {
		let sanitized = contains(where: \.isWhitespace)
			? replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmed
			: self
		guard !sanitized.isEmpty else { return nil }
		let needsQuotes = sanitized.count > 240 || sanitized.contains { $0 == " " || $0 == "\"" || $0 == "," || $0 == "=" }
		guard needsQuotes else { return sanitized }
		let escaped = sanitized.replacing("\"", with: "'")
		let clipped = escaped.count > 240 ? String(escaped.prefix(239)) + "…" : escaped
		return "\"\(clipped)\""
	}
}

extension Int: PerfValue { var perfFormatted: String? { String(self) } }
extension Int32: PerfValue { var perfFormatted: String? { String(self) } }
extension Int64: PerfValue { var perfFormatted: String? { String(self) } }
extension UInt64: PerfValue { var perfFormatted: String? { String(self) } }
extension Bool: PerfValue { var perfFormatted: String? { self ? "true" : "false" } }
extension Double: PerfValue { var perfFormatted: String? { PerformanceMonitor.formatDecimal(self) } }
extension Optional: PerfValue where Wrapped: PerfValue {
	var perfFormatted: String? { self?.perfFormatted }
}

typealias PerfFields = KeyValuePairs<String, any PerfValue>

enum Perf {
	static func host(_ url: URL?, private isPrivate: Bool) -> String {
		PerformanceMonitor.safeHost(for: url, isPrivate: isPrivate)
	}

	static func mb(_ bytes: UInt64) -> Int {
		Int((Double(bytes) / (1024 * 1024)).rounded())
	}

	static func kb<T: BinaryInteger>(_ bytes: T) -> Int {
		Int((max(0, Double(bytes)) / 1024.0).rounded())
	}

	static func nonZero<T: BinaryInteger>(_ value: T) -> T? {
		value == 0 ? nil : value
	}
}

@MainActor
struct PerfSpan {
	fileprivate let monitor: PerformanceMonitor
	fileprivate let name: StaticString
	private let start: SuspendingClock.Instant?
	private var signpost: OSSignpostIntervalState?
	private var tracksMainTurn: Bool

	fileprivate init(monitor: PerformanceMonitor, name: StaticString, start: SuspendingClock.Instant?, signpost: OSSignpostIntervalState? = nil, tracksMainTurn: Bool = false) {
		self.monitor = monitor; self.name = name; self.start = start; self.signpost = signpost; self.tracksMainTurn = tracksMainTurn
	}

	mutating func end() {
		if let signpost {
			monitor.signposter.endInterval(name, signpost)
			self.signpost = nil
		}
		if tracksMainTurn {
			tracksMainTurn = false
			if let start {
				monitor.recordMainSpan(name, ms: PerformanceMonitor.ms(since: start))
			}
		}
	}

	mutating func finish(
		minMs: Double = 0,
		always: Bool = false,
		tally: Bool = false,
		_ fields: () -> PerfFields = { [:] }
	) {
		end()
		guard let start else { return }
		monitor.complete(name: name, start: start, minMs: minMs, always: always, tally: tally, fields: fields)
	}
}

struct PerformanceProcessUsage: Equatable, Sendable {
	let physicalFootprintBytes: UInt64
	let cpuTimeTicks: UInt64
	let idleWakeups: UInt64
	let diskReadBytes: UInt64
	let diskWriteBytes: UInt64

	static let machTimebase: (numer: UInt64, denom: UInt64) = {
		var info = mach_timebase_info_data_t()
		mach_timebase_info(&info)
		return (UInt64(info.numer), UInt64(max(1, info.denom)))
	}()

	static func sample(pid: pid_t) -> Self? {
		guard pid > 0 else { return nil }
		var usage = rusage_info_v4()
		let status = withUnsafeMutablePointer(to: &usage) { pointer in
			pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
				proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
			}
		}
		guard status == 0 else { return nil }
		return Self(
			physicalFootprintBytes: usage.ri_phys_footprint,
			cpuTimeTicks: usage.ri_user_time &+ usage.ri_system_time,
			idleWakeups: usage.ri_pkg_idle_wkups &+ usage.ri_interrupt_wkups,
			diskReadBytes: usage.ri_diskio_bytesread,
			diskWriteBytes: usage.ri_diskio_byteswritten
		)
	}

	static func cpuPercent(
		previousTicks: UInt64,
		currentTicks: UInt64,
		elapsedSeconds: Double,
		numer: UInt64 = machTimebase.numer,
		denom: UInt64 = machTimebase.denom
	) -> Double {
		guard elapsedSeconds > 0.001, currentTicks >= previousTicks, denom > 0 else { return 0 }
		let delta = currentTicks - previousTicks
		let nanos = ((delta / denom) &* numer) &+ (((delta % denom) &* numer) / denom)
		return (Double(nanos) / 1_000_000_000.0) / elapsedSeconds * 100.0
	}
}

struct PerformanceWebProcessSnapshot: Equatable, Sendable {
	let pid: pid_t
	let label: String
	let webViewCount: Int
	let runningServiceWorkers: Bool
}

struct PerformanceAppSnapshot: Equatable, Sendable {
	var activeHost = "none"
	var totalTabs = 0
	var activeTabs = 0
	var warmTabs = 0
	var suspendedTabs = 0
	var peekCount = 0
	var auxWindowCount = 0
	var privateWindowCount = 0
	var dnsProvider = "system"

	var liveTabs: Int { activeTabs + warmTabs + suspendedTabs }
	var hibernatedTabs: Int { max(0, totalTabs - liveTabs) }
}

extension ProcessInfo.ThermalState {
	var perfName: String {
		switch self {
			case .nominal: "nominal"
			case .fair: "fair"
			case .serious: "serious"
			case .critical: "critical"
			@unknown default: "unknown"
		}
	}
}

@MainActor
final class PerformanceMonitor {
	static let shared = PerformanceMonitor()
	nonisolated static let subsystem = "build.miguel.Mosaic"
	nonisolated static let category = "Performance"
	nonisolated static let maxLoggedStallsPerInterval = 30

	private struct OpStats {
		var count = 0
		var slow = 0
		var maxMs = 0.0

		mutating func record(ms: Double, slow isSlow: Bool) {
			count += 1
			if isSlow { slow += 1 }
			if ms > maxMs { maxMs = ms }
		}
	}

	private struct MainTurn {
		let start: SuspendingClock.Instant
		var topSpan: (name: StaticString, ms: Double)?
		var spanCount = 0
		var sheet: String?

		mutating func record(_ span: StaticString, ms: Double) {
			spanCount += 1
			if ms >= (topSpan?.ms ?? 0) {
				topSpan = (span, ms)
			}
		}
	}

	private(set) var isEnabled: Bool
	private let logger = Logger(subsystem: PerformanceMonitor.subsystem, category: PerformanceMonitor.category)
	let signposter = OSSignposter(subsystem: PerformanceMonitor.subsystem, category: PerformanceMonitor.category)
	private let logSink: (@MainActor (String) -> Void)?
	private let sampleInterval: Duration
	private let processSampler: (pid_t) -> PerformanceProcessUsage?
	private let webProcessesProvider: @MainActor () -> [PerformanceWebProcessSnapshot]
	private let selfPID: pid_t

	private var settingObservation: ObserveToken?
	private var appSnapshotProvider: (@MainActor () -> PerformanceAppSnapshot)?
	private var runLoopObserver: CFRunLoopObserver?
	private var sheetObservers: [NotificationCenter.ObservationToken] = []
	private var sampleTask: Task<Void, Never>?
	private var activeTurn: MainTurn?
	private var stallsLoggedThisInterval = 0
	private var opStats: [String: OpStats] = [:]
	private var eventCounts: [String: Int] = [:]
	private var previousUsageByPID: [pid_t: PerformanceProcessUsage] = [:]
	private var lastSampleInstant: SuspendingClock.Instant?

	init(
		enabled: Bool = false,
		sampleInterval: Duration = .seconds(60),
		processSampler: @escaping (pid_t) -> PerformanceProcessUsage? = PerformanceProcessUsage.sample(pid:),
		webProcesses: @escaping @MainActor () -> [PerformanceWebProcessSnapshot] = MosaicEngineRuntime.currentWebProcesses,
		appSnapshot: (@MainActor () -> PerformanceAppSnapshot)? = nil,
		selfPID: pid_t = getpid(),
		logSink: (@MainActor (String) -> Void)? = nil
	) {
		isEnabled = enabled
		self.sampleInterval = sampleInterval
		self.processSampler = processSampler
		webProcessesProvider = webProcesses
		appSnapshotProvider = appSnapshot
		self.selfPID = selfPID
		self.logSink = logSink
	}

	isolated deinit {
		stop()
	}

	func start(appSnapshot: @escaping @MainActor () -> PerformanceAppSnapshot) {
		appSnapshotProvider = appSnapshot
		@SharedReader(.performanceLogging) var setting
		settingObservation?.cancel()
		settingObservation = observe { [weak self] in
			self?.setEnabled(setting)
		}
	}

	func stop() {
		settingObservation?.cancel()
		settingObservation = nil
		appSnapshotProvider = nil
		stopMonitoring()
		isEnabled = false
	}

	func setEnabled(_ enabled: Bool, startBackgroundMonitoring: Bool = true) {
		let previous = isEnabled
		isEnabled = enabled
		if enabled {
			if sheetObservers.isEmpty {
				let center = NotificationCenter.default
				sheetObservers = [
					center.addObserver(of: NSWindow.self, for: .willBeginSheet) { [weak self] _ in self?.activeTurn?.sheet = "begin" },
					center.addObserver(of: NSWindow.self, for: .didEndSheet) { [weak self] _ in self?.activeTurn?.sheet = "end" },
				]
			}
			if startBackgroundMonitoring {
				startMonitoring()
			}
			guard !previous else { return }
			let info = ProcessInfo.processInfo
			let os = info.operatingSystemVersion
			let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
			let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
			emit("enabled", fields: [
				("enabled", true),
				("version", "\(version)(\(build))"),
				("os", "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"),
				("ram_gb", Int(info.physicalMemory / (1024 * 1024 * 1024))),
				("cores", info.activeProcessorCount),
				("thermal", info.thermalState.perfName),
				("low_power", info.isLowPowerModeEnabled),
				("dns", appSnapshotProvider?().dnsProvider ?? "system"),
			])
		} else {
			if previous {
				emit("enabled", fields: [("enabled", false)])
			}
			stopMonitoring()
		}
	}

	private func stopMonitoring() {
		if let observer = runLoopObserver {
			CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
			runLoopObserver = nil
		}
		sheetObservers.forEach(NotificationCenter.default.removeObserver)
		sheetObservers.removeAll()
		sampleTask?.cancel()
		sampleTask = nil
		activeTurn = nil
		stallsLoggedThisInterval = 0
		previousUsageByPID.removeAll()
		lastSampleInstant = nil
		opStats.removeAll()
		eventCounts.removeAll()
	}

	// MARK: - Measurement Primitives

	func withSignpost<T>(_ name: StaticString, _ body: () async throws -> T) async rethrows -> T {
		let state = signposter.beginInterval(name)
		defer { signposter.endInterval(name, state) }
		return try await body()
	}

	func begin(_ name: StaticString, signpost: Bool = false, mainTurn: Bool = false) -> PerfSpan {
		PerfSpan(
			monitor: self, name: name, start: isEnabled ? .now : nil,
			signpost: signpost ? signposter.beginInterval(name) : nil,
			tracksMainTurn: mainTurn && isEnabled
		)
	}

	func beginMain(_ name: StaticString) -> PerfSpan {
		begin(name, signpost: true, mainTurn: true)
	}

	@discardableResult
	func traceMain<T>(
		_ name: StaticString, minMs: Double? = nil, always: Bool = false, tally: Bool = false,
		_ body: () throws -> T, fields: (T) -> PerfFields = { _ in [:] }
	) rethrows -> T {
		var span = beginMain(name); defer { span.end() }
		let result = try body()
		if minMs != nil || always || tally {
			span.finish(minMs: minMs ?? 0, always: always, tally: tally) { fields(result) }
		}
		return result
	}

	@discardableResult
	func measure<T>(
		_ name: StaticString, signpost: Bool = false, minMs: Double = 0, always: Bool = false, tally: Bool = false,
		_ body: () async -> T, fields: (T) -> PerfFields = { _ in [:] }
	) async -> T {
		var span = begin(name, signpost: signpost); defer { span.end() }
		let result = await body()
		span.finish(minMs: minMs, always: always, tally: tally) { fields(result) }
		return result
	}

	@discardableResult
	func measure<T>(
		_ name: StaticString, signpost: Bool = false, minMs: Double = 0, always: Bool = false, tally: Bool = false,
		_ body: () async throws -> T, outcomeFields: (_ ok: Bool) -> PerfFields
	) async rethrows -> T {
		var span = begin(name, signpost: signpost)
		var ok = false
		defer { span.finish(minMs: minMs, always: always, tally: tally) { outcomeFields(ok) } }
		let result = try await body()
		ok = true
		return result
	}

	func log(_ event: String, ms: Double? = nil, _ fields: () -> PerfFields = { [:] }) {
		guard isEnabled else { return }
		emit(event, ms: ms, fields: Array(fields()))
	}

	func log(_ event: String, ms: Double? = nil, fields: [(String, any PerfValue)]) {
		guard isEnabled else { return }
		emit(event, ms: ms, fields: fields)
	}

	func count(_ key: String, by delta: Int = 1) {
		guard isEnabled else { return }
		eventCounts[key, default: 0] += delta
	}

	func tally(_ prefix: String, ms: Double, slow: Bool = false) {
		guard isEnabled else { return }
		opStats[prefix, default: OpStats()].record(ms: ms, slow: slow)
	}

	fileprivate func recordMainSpan(_ span: StaticString, ms: Double) {
		activeTurn?.record(span, ms: ms)
	}

	fileprivate func complete(
		name: StaticString,
		start: SuspendingClock.Instant,
		minMs: Double,
		always: Bool,
		tally shouldTally: Bool,
		fields: () -> PerfFields
	) {
		let elapsed = Self.ms(since: start)
		let isSlow = elapsed >= minMs
		let event = String(describing: name)
		if shouldTally {
			tally(event.replacing(".", with: "_"), ms: elapsed, slow: minMs > 0 && isSlow)
		}
		guard always || isSlow else { return }
		emit(event, ms: elapsed, fields: Array(fields()))
	}

	// MARK: - Main-Thread Stall Observer & Periodic Sampling

	private func startMonitoring() {
		let mask: CFRunLoopActivity = [.beforeTimers, .beforeSources, .beforeWaiting, .afterWaiting, .exit]
		if runLoopObserver == nil, let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, mask.rawValue, true, 0, { [weak self] _, activity in
			MainActor.assumeIsolated { self?.handleRunLoopActivity(activity, now: .now) }
		}) {
			CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
			runLoopObserver = observer
		}

		guard sampleTask == nil else { return }
		seedResourceBaseline(now: .now)
		let interval = sampleInterval
		sampleTask = Task { [weak self] in
			while !Task.isCancelled {
				try? await Task.sleep(for: interval)
				guard !Task.isCancelled, let self, self.isEnabled else { break }
				self.emitPeriodicSample(now: .now)
			}
		}
	}

	func handleRunLoopActivity(_ activity: CFRunLoopActivity, now: SuspendingClock.Instant) {
		guard isEnabled else { return }
		if activity.contains(.beforeWaiting) || activity.contains(.exit) {
			finishMainTurn(at: now)
		} else if activeTurn == nil, activity.contains(.afterWaiting) || activity.contains(.beforeTimers) || activity.contains(.beforeSources) {
			activeTurn = MainTurn(start: now)
		}
	}

	private func finishMainTurn(at now: SuspendingClock.Instant) {
		guard let turn = activeTurn else { return }
		activeTurn = nil
		let durationMs = Self.ms(since: turn.start, now: now)
		guard let severity = Self.stallSeverity(durationMs: durationMs) else { return }
		tally("stall", ms: durationMs)
		guard stallsLoggedThisInterval < Self.maxLoggedStallsPerInterval else {
			count("stalls_suppressed")
			return
		}
		stallsLoggedThisInterval += 1
		let app = appSnapshotProvider?()
		emit("stall", ms: durationMs, fields: [
			("severity", severity),
			("top_span", turn.topSpan?.name.description ?? "none"),
			("top_span_ms", turn.topSpan?.ms),
			("spans", turn.spanCount),
			("sheet", turn.sheet),
			("active_host", app?.activeHost),
			("live_tabs", app?.liveTabs),
		])
	}

	func seedResourceBaseline(now: SuspendingClock.Instant = .now) {
		var usage: [pid_t: PerformanceProcessUsage] = [:]
		if let app = processSampler(selfPID) { usage[selfPID] = app }
		for proc in webProcessesProvider() where proc.pid > 0 && usage[proc.pid] == nil {
			if let sampled = processSampler(proc.pid) { usage[proc.pid] = sampled }
		}
		previousUsageByPID = usage
		lastSampleInstant = now
	}

	func emitPeriodicSample(now: SuspendingClock.Instant = .now) {
		guard isEnabled else { return }
		let elapsedSeconds = lastSampleInstant.map { max(0.001, Self.ms(since: $0, now: now) / 1000.0) } ?? 0
		let prevMap = previousUsageByPID
		var nextMap: [pid_t: PerformanceProcessUsage] = [:]

		let cpuFor: (PerformanceProcessUsage, PerformanceProcessUsage?) -> Double = { cur, prev in
			prev.map { PerformanceProcessUsage.cpuPercent(previousTicks: $0.cpuTimeTicks, currentTicks: cur.cpuTimeTicks, elapsedSeconds: elapsedSeconds) } ?? 0
		}

		let app = processSampler(selfPID)
		if let app { nextMap[selfPID] = app }
		let prevApp = prevMap[selfPID]
		let appCPU = app.map { cpuFor($0, prevApp) } ?? 0
		let delta: (KeyPath<PerformanceProcessUsage, UInt64>) -> UInt64 = { kp in
			guard let cur = app?[keyPath: kp], let prev = prevApp?[keyPath: kp], cur >= prev else { return 0 }
			return cur - prev
		}

		let snap = appSnapshotProvider?() ?? PerformanceAppSnapshot()
		var webProcs = 0, webMem: UInt64 = 0, webCPU = 0.0, swProcs = 0
		var ranked: [(label: String, memBytes: UInt64, cpuPct: Double, webViewCount: Int)] = []
		for proc in webProcessesProvider() where proc.pid > 0 && nextMap[proc.pid] == nil {
			webProcs += 1
			if proc.runningServiceWorkers { swProcs += 1 }
			guard let cur = processSampler(proc.pid) else { continue }
			nextMap[proc.pid] = cur
			webMem &+= cur.physicalFootprintBytes
			let cpu = cpuFor(cur, prevMap[proc.pid])
			webCPU += cpu
			ranked.append((proc.label, cur.physicalFootprintBytes, cpu, proc.webViewCount))
		}

		previousUsageByPID = nextMap
		lastSampleInstant = now
		stallsLoggedThisInterval = 0

		let drainedOps = opStats
		let drainedCounts = eventCounts
		opStats.removeAll(keepingCapacity: true)
		eventCounts.removeAll(keepingCapacity: true)

		let info = ProcessInfo.processInfo
		var fields: [(String, any PerfValue)] = [
			("interval_s", elapsedSeconds),
			("app_mem_mb", Perf.mb(app?.physicalFootprintBytes ?? 0)),
			("app_cpu_pct", appCPU),
			("app_wakeups", delta(\.idleWakeups)),
			("app_disk_r_kb", Perf.kb(delta(\.diskReadBytes))),
			("app_disk_w_kb", Perf.kb(delta(\.diskWriteBytes))),
			("web_procs", webProcs),
			("web_mem_mb", Perf.mb(webMem)),
			("web_cpu_pct", webCPU),
			("sw_procs", swProcs),
			("tabs_total", snap.totalTabs),
			("tabs_live", snap.liveTabs),
			("tabs_active", snap.activeTabs),
			("tabs_warm", snap.warmTabs),
			("tabs_suspended", snap.suspendedTabs),
			("tabs_hibernated", snap.hibernatedTabs),
			("thermal", info.thermalState.perfName),
			("low_power", info.isLowPowerModeEnabled),
			("dns", snap.dnsProvider),
			("peeks", Perf.nonZero(snap.peekCount)),
			("aux_wins", Perf.nonZero(snap.auxWindowCount)),
			("private_wins", Perf.nonZero(snap.privateWindowCount)),
		]
		for key in drainedOps.keys.sorted() {
			guard let stat = drainedOps[key] else { continue }
			fields.append(("\(key)_ops", stat.count))
			fields.append(("\(key)_slow", Perf.nonZero(stat.slow)))
			fields.append(("\(key)_max_ms", stat.maxMs > 0 ? stat.maxMs : nil as Double?))
		}
		for key in drainedCounts.keys.sorted() {
			fields.append((key, Perf.nonZero(drainedCounts[key] ?? 0)))
		}
		fields.append(("top_procs", Self.formatTopProcesses(ranked, limit: 3)))
		emit("sample", fields: fields)
	}

	nonisolated static func formatTopProcesses(_ procs: [(label: String, memBytes: UInt64, cpuPct: Double, webViewCount: Int)], limit: Int = 3) -> String {
		guard !procs.isEmpty, limit > 0 else { return "" }
		let ranked = procs.sorted { lhs, rhs in
			let (l, r) = (Double(lhs.memBytes) / (1024 * 1024) + lhs.cpuPct * 10, Double(rhs.memBytes) / (1024 * 1024) + rhs.cpuPct * 10)
			return l != r ? l > r : lhs.label < rhs.label
		}
		return ranked.prefix(limit).map { proc in
			"\(proc.label):\(Perf.mb(proc.memBytes))MB/\(formatDecimal(proc.cpuPct))%cpu/\(proc.webViewCount)wv"
		}.joined(separator: ",")
	}

	// MARK: - Formatting & Helpers

	nonisolated static func stallSeverity(durationMs: Double) -> String? {
		if durationMs >= 1000 { return "hang" }
		if durationMs >= 250 { return "stall" }
		if durationMs >= 100 { return "hitch" }
		return nil
	}

	nonisolated static func ms(since start: SuspendingClock.Instant, now: SuspendingClock.Instant = .now) -> Double {
		let (seconds, attoseconds) = start.duration(to: now).components
		return max(0, Double(seconds) * 1_000.0 + Double(attoseconds) / 1e15)
	}

	nonisolated static func safeHost(for url: URL?, isPrivate: Bool) -> String {
		if isPrivate { return "private" }
		guard let url else { return "none" }
		if url.isWebExtension { return "extension" }
		if url.isFileURL { return "file" }
		return url.normalizedHost ?? url.scheme?.lowercased().nonEmptyTrimmed ?? "other"
	}

	nonisolated static func formatDecimal(_ value: Double) -> String {
		String(format: "%.1f", value.isFinite ? max(0, value) : 0)
	}

	nonisolated static func formatLine(_ event: String, ms: Double? = nil, fields: [(String, any PerfValue)] = []) -> String {
		var parts = ["perf.\(event)"]
		if let ms { parts.append("ms=\(formatDecimal(ms))") }
		for (key, value) in fields {
			if let formatted = value.perfFormatted {
				parts.append("\(key)=\(formatted)")
			}
		}
		return parts.joined(separator: " ")
	}

	private func emit(_ event: String, ms: Double? = nil, fields: [(String, any PerfValue)] = []) {
		let line = Self.formatLine(event, ms: ms, fields: fields)
		if let logSink {
			logSink(line)
		} else {
			logger.notice("\(line, privacy: .public)")
		}
	}
}
