import AppKit
import Sharing
import Testing
import CustomDump
import Foundation
@testable import Mosaic

extension CoreSuite {
	@Suite("Performance Diagnostics & Instrumentation")
	struct PerformanceMonitorTests {
		@Test @MainActor func `Disabled monitor emits nothing and skips lazy field closures`() async {
			@Shared(.performanceLogging) var setting
			#expect(setting == false)

			var lines: [String] = []
			let monitor = PerformanceMonitor(webProcesses: { [] }, logSink: { lines.append($0) })
			#expect(!monitor.isEnabled)

			var evaluatedFields = false
			monitor.traceMain("test.main", minMs: 0, tally: true) { () } fields: { _ in
				evaluatedFields = true; return ["k": "v"]
			}
			await monitor.measure("test.async", signpost: true) { () } fields: { _ in
				evaluatedFields = true; return ["k": "v"]
			}
			var span = monitor.begin("test.span")
			span.finish { evaluatedFields = true; return ["k": "v"] }
			monitor.log("test.direct") { evaluatedFields = true; return ["k": "v"] }
			monitor.simulateStall()
			monitor.count("sidebar_full")
			monitor.tally("db_write", ms: 45, slow: true)
			monitor.emitPeriodicSample()

			#expect(!evaluatedFields && lines.isEmpty)
		}

		@Test func `Host redaction and PerfValue formatting sanitize strings, auto-quote unsafe values, and omit optionals`() throws {
			let sensitive = try #require(URL(string: "https://user:pass@Docs.Example.COM:8443/secret/path?token=abc#frag"))
			#expect(Perf.host(sensitive, private: false) == "docs.example.com")
			#expect(Perf.host(sensitive, private: true) == "private")
			#expect(Perf.host(URL(string: "chrome-extension://abcdefghijklmnopabcdefghijklmnop/popup.html"), private: false) == "extension")
			#expect(Perf.host(URL(fileURLWithPath: "/Users/secret/taxes.pdf"), private: false) == "file")
			#expect(Perf.host(nil, private: false) == "none")

			let longSQL = "SELECT *\n  FROM \"tabs\"\tWHERE id = \(String(repeating: "x", count: 250))"
			let formattedSQL = try #require(longSQL.perfFormatted)
			#expect(formattedSQL.hasPrefix("\"SELECT * FROM 'tabs' WHERE id = ") && formattedSQL.hasSuffix("…\"") && formattedSQL.count == 242)

			let line = PerformanceMonitor.formatLine("test", fields: [
				("host", Perf.host(sensitive, private: false)),
				("ok", true),
				("empty", ""),
				("spaces", "   \n "),
				("safe", "tabs.query"),
				("unsafe", "bad method=1"),
				("zero_omitted", Perf.nonZero(0)),
				("zero_kept", 0),
				("nil_status", nil as Int?),
				("policy_ms", 12.34),
				("bytes_kb", Perf.kb(2048)),
				("bytes_mb", Perf.mb(3 * 1024 * 1024)),
			])
			#expect(line == "perf.test host=docs.example.com ok=true safe=tabs.query unsafe=\"bad method=1\" zero_kept=0 policy_ms=12.3 bytes_kb=2 bytes_mb=3")
		}

		@Test func `Stall severity classification and navigation timing allowlist handle boundaries cleanly`() throws {
			#expect(PerformanceMonitor.stallSeverity(durationMs: 0) == nil)
			#expect(PerformanceMonitor.stallSeverity(durationMs: 99.9) == nil)
			#expect(PerformanceMonitor.stallSeverity(durationMs: 100.0) == "hitch")
			#expect(PerformanceMonitor.stallSeverity(durationMs: 249.9) == "hitch")
			#expect(PerformanceMonitor.stallSeverity(durationMs: 250.0) == "stall")
			#expect(PerformanceMonitor.stallSeverity(durationMs: 999.9) == "stall")
			#expect(PerformanceMonitor.stallSeverity(durationMs: 1000.0) == "hang")

			#expect(PerformanceNavigationTiming.parseFields(nil) == nil)
			let parsed = try #require(PerformanceNavigationTiming.parseFields([
				"dns_ms": 12.5, "connect_ms": 24.0, "tls_ms": -1.0, "ttfb_ms": 140.2, "download_ms": 18.4,
				"dom_interactive_ms": 380.0, "dcl_ms": 420.5, "load_ms": 890.1, "redirects": 2, "redir_ms": 55.0,
				"transfer_kb": 100, "decoded_kb": 300, "proto": "h2", "type": "navigate",
				"resources": 48, "slow_resources": 3, "max_res_ms": 742.6,
				"injected_key": "evil",
			]))
			#expect(
				PerformanceMonitor.formatLine("nav.timing", fields: parsed)
					== "perf.nav.timing dns_ms=12.5 connect_ms=24.0 ttfb_ms=140.2 download_ms=18.4 dom_interactive_ms=380.0 dcl_ms=420.5 load_ms=890.1 redirects=2 redir_ms=55.0 proto=h2 type=navigate transfer_kb=100 decoded_kb=300 resources=48 slow_resources=3 max_res_ms=742.6"
			)
		}

		@Test func `Process CPU percent calculation handles timebases and PID reuse safely`() {
			let siliconPct = PerformanceProcessUsage.cpuPercent(
				previousTicks: 10_000_000, currentTicks: 34_000_000, elapsedSeconds: 2.0, numer: 125, denom: 3
			)
			#expect(abs(siliconPct - 50.0) < 0.01)

			let multiCorePct = PerformanceProcessUsage.cpuPercent(
				previousTicks: 0, currentTicks: 1_500_000_000, elapsedSeconds: 1.0, numer: 1, denom: 1
			)
			#expect(abs(multiCorePct - 150.0) < 0.01)

			#expect(PerformanceProcessUsage.cpuPercent(previousTicks: 500, currentTicks: 100, elapsedSeconds: 1.0, numer: 1, denom: 1) == 0)
			#expect(PerformanceProcessUsage.cpuPercent(previousTicks: 0, currentTicks: 500, elapsedSeconds: 0, numer: 1, denom: 1) == 0)
		}

		@Test @MainActor func `RunLoop turn tracking attributes stalls without querying webProcesses, ignores modal sleeps, and caps bursts`() {
			var lines: [String] = []
			var webProcessCalls = 0
			let monitor = PerformanceMonitor(
				webProcesses: { webProcessCalls += 1; return [] },
				appSnapshot: { PerformanceAppSnapshot(activeHost: "github.com", totalTabs: 10, activeTabs: 2, warmTabs: 3, suspendedTabs: 2, dnsProvider: "quad9") },
				logSink: { lines.append($0) }
			)
			monitor.setEnabled(true, startBackgroundMonitoring: false)
			defer { monitor.setEnabled(false, startBackgroundMonitoring: false) }
			#expect(webProcessCalls == 0 && lines.first?.contains("dns=quad9") == true)
			lines.removeAll()

			let t0 = SuspendingClock.now
			monitor.traceMain("outside.span") {}

			// Fast turn (10ms) and modal sleep after beforeWaiting -> zero false stalls.
			monitor.handleRunLoopActivity(.afterWaiting, now: t0)
			monitor.handleRunLoopActivity(.beforeWaiting, now: t0 + .milliseconds(10))
			monitor.handleRunLoopActivity(.afterWaiting, now: t0 + .milliseconds(20))
			monitor.handleRunLoopActivity(.beforeWaiting, now: t0 + .milliseconds(25))
			monitor.handleRunLoopActivity(.afterWaiting, now: t0 + .seconds(10))
			monitor.handleRunLoopActivity(.beforeWaiting, now: t0 + .seconds(10) + .milliseconds(5))
			#expect(lines.isEmpty)

			// Slow turn (320ms) with attributed traceMain -> logged once as stall without WebKit XPC.
			monitor.handleRunLoopActivity(.afterWaiting, now: t0 + .seconds(11))
			monitor.traceMain("tab.switch") {}
			monitor.handleRunLoopActivity(.beforeWaiting, now: t0 + .seconds(11) + .milliseconds(320))
			#expect(lines.count == 1 && webProcessCalls == 0)
			#expect(lines[0].hasPrefix("perf.stall ms=320.0 "))
			#expect(lines[0].contains("severity=stall") && lines[0].contains("top_span=tab.switch") && lines[0].contains("spans=1"))
			#expect(lines[0].contains("active_host=github.com") && lines[0].contains("live_tabs=7"))

			// Burst cap suppresses excessive individual stall lines and reports count in periodic sample.
			lines.removeAll()
			for _ in 0..<(PerformanceMonitor.maxLoggedStallsPerInterval + 5) {
				monitor.simulateStall()
			}
			#expect(lines.count == PerformanceMonitor.maxLoggedStallsPerInterval - 1 && webProcessCalls == 0)
			lines.removeAll()
			monitor.emitPeriodicSample()
			let sample = lines.first ?? ""
			#expect(sample.hasPrefix("perf.sample ") && sample.contains("stalls_suppressed=6") && sample.contains("stall_ops=36") && webProcessCalls == 1)
		}

		@Test @MainActor func `A stall includes only the sheet transition from its own turn`() throws {
			let center = NotificationCenter.default
			let window = NSWindow()
			var lines: [String] = []
			let monitor = PerformanceMonitor(webProcesses: { [] }, logSink: { lines.append($0) })
			monitor.setEnabled(true, startBackgroundMonitoring: false)
			defer { monitor.stop() }
			lines.removeAll()

			monitor.simulateStall { center.post(name: NSWindow.willBeginSheetNotification, object: window) }
			monitor.simulateStall { center.post(name: NSWindow.didEndSheetNotification, object: window) }
			monitor.simulateStall()

			try #require(lines.count == 3)
			#expect(lines[0].contains("sheet=begin"))
			#expect(lines[1].contains("sheet=end"))
			#expect(!lines[2].contains("sheet="))
		}

		@Test @MainActor func `Periodic sample aggregates resource deltas, ranks processes, and drains OpStats`() throws {
			var lines: [String] = []
			let (appPID, heavyPID, swPID, lightPID): (pid_t, pid_t, pid_t, pid_t) = (100, 201, 202, 203)
			let (mib, kib): (UInt64, UInt64) = (1024 * 1024, 1024)
			var samplePhase = 0
			let (numer, denom) = PerformanceProcessUsage.machTimebase
			let oneSecondTicks = (1_000_000_000 * denom) / max(1, numer)

			let monitor = PerformanceMonitor(
				processSampler: { pid in
					switch (pid, samplePhase) {
						case (appPID, 0): PerformanceProcessUsage(physicalFootprintBytes: 200 * mib, cpuTimeTicks: 0, idleWakeups: 100, diskReadBytes: 10 * kib, diskWriteBytes: 20 * kib)
						case (appPID, _): PerformanceProcessUsage(physicalFootprintBytes: 256 * mib, cpuTimeTicks: oneSecondTicks * 3, idleWakeups: 240, diskReadBytes: 110 * kib, diskWriteBytes: 70 * kib)
						case (heavyPID, 0): PerformanceProcessUsage(physicalFootprintBytes: 500 * mib, cpuTimeTicks: 0, idleWakeups: 0, diskReadBytes: 0, diskWriteBytes: 0)
						case (heavyPID, _): PerformanceProcessUsage(physicalFootprintBytes: 600 * mib, cpuTimeTicks: oneSecondTicks * 6, idleWakeups: 0, diskReadBytes: 0, diskWriteBytes: 0)
						case (swPID, 0): PerformanceProcessUsage(physicalFootprintBytes: 120 * mib, cpuTimeTicks: 0, idleWakeups: 0, diskReadBytes: 0, diskWriteBytes: 0)
						case (swPID, _): PerformanceProcessUsage(physicalFootprintBytes: 120 * mib, cpuTimeTicks: oneSecondTicks * 45, idleWakeups: 0, diskReadBytes: 0, diskWriteBytes: 0)
						case (lightPID, _): PerformanceProcessUsage(physicalFootprintBytes: 40 * mib, cpuTimeTicks: 0, idleWakeups: 0, diskReadBytes: 0, diskWriteBytes: 0)
						default: nil
					}
				},
				webProcesses: {
					[
						PerformanceWebProcessSnapshot(pid: heavyPID, label: "figma.com", webViewCount: 1, runningServiceWorkers: false),
						PerformanceWebProcessSnapshot(pid: swPID, label: "idle", webViewCount: 0, runningServiceWorkers: true),
						PerformanceWebProcessSnapshot(pid: lightPID, label: "example.com", webViewCount: 2, runningServiceWorkers: false),
					]
				},
				appSnapshot: {
					PerformanceAppSnapshot(
						activeHost: "figma.com", totalTabs: 12, activeTabs: 1, warmTabs: 2, suspendedTabs: 1,
						peekCount: 1, auxWindowCount: 2, privateWindowCount: 1, dnsProvider: "cloudflare"
					)
				},
				selfPID: appPID,
				logSink: { lines.append($0) }
			)

			monitor.setEnabled(true, startBackgroundMonitoring: false)
			defer { monitor.setEnabled(false, startBackgroundMonitoring: false) }

			let t0 = SuspendingClock.now
			monitor.seedResourceBaseline(now: t0)
			lines.removeAll()

			monitor.tally("db_write", ms: 2.0)
			monitor.tally("db_write", ms: 18.5, slow: true)
			monitor.traceMain("palette.open", minMs: 0, tally: true) { () } fields: { _ in ["mode": "openLocation"] }
			monitor.count("sidebar_full", by: 2)
			monitor.tally("tab_present", ms: 42.0)

			samplePhase = 1
			monitor.emitPeriodicSample(now: t0 + .seconds(60))

			let sampleLine = try #require(lines.last)
			#expect(lines.contains { $0.hasPrefix("perf.palette.open ms=") && $0.contains("mode=openLocation") })
			#expect(sampleLine.hasPrefix("perf.sample interval_s=60.0 "))
			#expect(sampleLine.contains("app_mem_mb=256") && sampleLine.contains("app_cpu_pct=5.0"))
			#expect(sampleLine.contains("app_wakeups=140") && sampleLine.contains("app_disk_r_kb=100") && sampleLine.contains("app_disk_w_kb=50"))
			#expect(sampleLine.contains("web_procs=3") && sampleLine.contains("web_mem_mb=760") && sampleLine.contains("web_cpu_pct=85.0") && sampleLine.contains("sw_procs=1"))
			#expect(sampleLine.contains("tabs_total=12") && sampleLine.contains("tabs_live=4") && sampleLine.contains("tabs_hibernated=8"))
			#expect(sampleLine.contains("db_write_ops=2") && sampleLine.contains("db_write_slow=1") && sampleLine.contains("db_write_max_ms=18.5"))
			#expect(sampleLine.contains("palette_open_ops=1") && sampleLine.contains("sidebar_full=2") && sampleLine.contains("tab_present_max_ms=42.0"))
			#expect(sampleLine.contains("dns=cloudflare") && sampleLine.contains("peeks=1") && sampleLine.contains("aux_wins=2") && sampleLine.contains("private_wins=1"))
			#expect(sampleLine.contains("top_procs=\"idle:120MB/75.0%cpu/0wv,figma.com:600MB/10.0%cpu/1wv,example.com:40MB/0.0%cpu/2wv\""))

			lines.removeAll()
			monitor.emitPeriodicSample(now: t0 + .seconds(120))
			let secondLine = try #require(lines.first)
			#expect(!secondLine.contains("db_write_ops=") && !secondLine.contains("palette_open_ops=") && !secondLine.contains("sidebar_full="))
		}

		@Test @MainActor func `Toggle lifecycle, thresholds, and scoped measure handle success and failure cleanly`() async throws {
			struct Boom: Error {}
			var lines: [String] = []
			let monitor = PerformanceMonitor(webProcesses: { [] }, logSink: { lines.append($0) })

			monitor.setEnabled(true, startBackgroundMonitoring: false)
			#expect(lines.last?.hasPrefix("perf.enabled enabled=true") == true)

			lines.removeAll()
			await monitor.measure("below.threshold", minMs: 5_000) {} fields: { _ in ["k": "skip"] }
			await monitor.measure("forced.event", minMs: 5_000, always: true) {} fields: { _ in ["state": "hibernated", "optional": nil as String?] }
			do {
				_ = try await monitor.measure("throwing.event") { () async throws -> Int in throw Boom() } outcomeFields: { ok in
					["ok": ok]
				}
			} catch is Boom {}

			#expect(lines.count == 2)
			#expect(lines[0].hasPrefix("perf.forced.event ms=") && lines[0].hasSuffix(" state=hibernated"))
			#expect(lines[1].hasPrefix("perf.throwing.event ms=") && lines[1].hasSuffix(" ok=false"))

			lines.removeAll()
			monitor.setEnabled(false, startBackgroundMonitoring: false)
			#expect(lines == ["perf.enabled enabled=false"])
		}

		@Test @MainActor func `NavigationPerfTracker emits nav.finish synchronously, ignores cancellations, and logs real failures`() throws {
			var lines: [String] = []
			let monitor = PerformanceMonitor(webProcesses: { [] }, logSink: { lines.append($0) })
			monitor.setEnabled(true, startBackgroundMonitoring: false)
			defer { monitor.setEnabled(false, startBackgroundMonitoring: false) }
			lines.removeAll()

			let tracker = NavigationPerfTracker(surface: .lite, isPrivate: false, monitor: monitor)
			let urlA = try #require(URL(string: "https://example.com/a"))
			let urlB = try #require(URL(string: "https://other.org/b"))

			#expect(!tracker.finish(url: urlA, pid: 100, status: 200))
			tracker.startNavigation(pid: 100)
			tracker.didReceiveResponse()
			tracker.didCommit()
			#expect(tracker.finish(url: urlA, pid: 101, status: 200))
			let finished = try #require(lines.first)
			#expect(lines.count == 1)
			#expect(finished.hasPrefix("perf.nav.finish ms=") && finished.contains("surface=lite host=example.com pid=101 pid_changed=true status=200 response_ms=") && finished.contains("commit_ms="))

			lines.removeAll()
			tracker.startNavigation(pid: 101)
			tracker.fail(url: urlA, provisional: true, domain: NSURLErrorDomain, code: NSURLErrorCancelled)
			#expect(lines.isEmpty)

			tracker.startNavigation(pid: 101)
			tracker.fail(url: urlB, provisional: true, domain: NSURLErrorDomain, code: -1009)
			let failed = try #require(lines.first)
			#expect(failed.hasPrefix("perf.nav.fail ms=") && failed.contains("surface=lite host=other.org provisional=true domain=\(NSURLErrorDomain) code=-1009"))
		}
	}
}

private extension PerformanceMonitor {
	func simulateStall(_ body: () -> Void = {}) {
		let start = SuspendingClock.now
		handleRunLoopActivity(.afterWaiting, now: start)
		body()
		handleRunLoopActivity(.beforeWaiting, now: start + .milliseconds(300))
	}
}
