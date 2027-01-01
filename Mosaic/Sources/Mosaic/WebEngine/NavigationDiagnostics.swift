import os
import WebKit
import Foundation

enum WebSurface: String, Sendable {
	case tab, peek, lite, popup
}

enum PerformanceNavigationTiming {
	private static let allowedKeys = [
		"dns_ms", "connect_ms", "tls_ms", "ttfb_ms", "download_ms",
		"dom_interactive_ms", "dcl_ms", "load_ms",
		"redirects", "redir_ms", "proto", "type",
		"transfer_kb", "decoded_kb", "resources", "slow_resources", "max_res_ms",
	]

	static let collectionScript = """
	(() => {
		const nav = performance.getEntriesByType('navigation')[0];
		if (!nav) return null;
		const res = performance.getEntriesByType('resource') || [];
		let slow = 0, maxRes = 0;
		for (let i = 0; i < res.length; i++) {
			const d = res[i].duration || 0;
			if (d >= 500) slow++;
			if (d > maxRes) maxRes = d;
		}
		const out = {
			transfer_kb: Math.round((nav.transferSize || 0) / 1024),
			decoded_kb: Math.round((nav.decodedBodySize || 0) / 1024),
			resources: res.length
		};
		const addMs = (k, v) => { if (v > 0) out[k] = v; };
		const addDiff = (k, a, b) => { if (a > 0 && b > 0 && a >= b) out[k] = a - b; };
		addDiff('dns_ms', nav.domainLookupEnd, nav.domainLookupStart);
		addDiff('connect_ms', nav.connectEnd, nav.connectStart);
		addDiff('tls_ms', nav.connectEnd, nav.secureConnectionStart);
		addDiff('ttfb_ms', nav.responseStart, nav.requestStart);
		addDiff('download_ms', nav.responseEnd, nav.responseStart);
		addMs('dom_interactive_ms', nav.domInteractive);
		addMs('dcl_ms', nav.domContentLoadedEventEnd);
		addMs('load_ms', nav.loadEventEnd);
		if (nav.redirectCount > 0) {
			out.redirects = nav.redirectCount;
			addDiff('redir_ms', nav.redirectEnd, nav.redirectStart);
		}
		if (nav.nextHopProtocol) out.proto = nav.nextHopProtocol;
		if (nav.type) out.type = nav.type;
		if (slow > 0) {
			out.slow_resources = slow;
			out.max_res_ms = maxRes;
		}
		return out;
	})()
	"""

	static func parseFields(_ raw: Any?) -> [(String, any PerfValue)]? {
		guard let dict = raw as? [String: Any] else { return nil }
		return allowedKeys.compactMap { key -> (String, any PerfValue)? in
			guard let val = dict[key] else { return nil }
			if key == "proto" || key == "type" {
				guard let str = val as? String, !str.isEmpty else { return nil }
				return (key, str)
			}
			if key.hasSuffix("_ms") {
				guard let n = (val as? NSNumber)?.doubleValue, n.isFinite, n >= 0 else { return nil }
				return (key, n)
			}
			guard let n = (val as? NSNumber)?.intValue, n >= 0 else { return nil }
			return (key, n)
		}
	}
}

@MainActor
final class NavigationPerfTracker {
	private struct Active {
		let start: SuspendingClock.Instant
		let startPID: pid_t
		var responseMs: Double?
		var commitMs: Double?
	}

	let surface: WebSurface
	let isPrivate: Bool
	private let monitor: PerformanceMonitor
	private var loadInterval: OSSignpostIntervalState?
	private var active: Active?
	private var timingTask: Task<Void, Never>?

	init(surface: WebSurface, isPrivate: Bool, monitor: PerformanceMonitor = .shared) {
		self.surface = surface
		self.isPrivate = isPrivate
		self.monitor = monitor
	}

	func reset() {
		timingTask?.cancel()
		timingTask = nil
		endLoadInterval()
		active = nil
	}

	func startNavigation(pid: pid_t, now: SuspendingClock.Instant = .now) {
		reset()
		loadInterval = monitor.signposter.beginInterval("PageLoad")
		active = monitor.isEnabled ? Active(start: now, startPID: pid) : nil
	}

	func didReceiveResponse() {
		guard let start = active?.start else { return }
		active?.responseMs = PerformanceMonitor.ms(since: start)
	}

	func didCommit() {
		guard let start = active?.start else { return }
		active?.commitMs = PerformanceMonitor.ms(since: start)
	}

	func fail(url: URL?, provisional: Bool, domain: String, code: Int) {
		let nav = active
		reset()
		guard let nav, !PageError.isIgnorableNavigationError(domain: domain, code: code) else { return }
		monitor.log("nav.fail", ms: PerformanceMonitor.ms(since: nav.start)) { [
			"surface": surface.rawValue,
			"host": Perf.host(url, private: isPrivate),
			"provisional": provisional,
			"domain": domain,
			"code": code,
		] }
	}

	func finish(webView: WKWebView, status: Int?) {
		let url = webView.url
		let pid = webView.webProcessPID
		guard finish(url: url, pid: pid, status: status), webView.isInteractivePage, url?.isHTTPOrHTTPS == true else { return }
		timingTask = Task { [weak self, weak webView] in
			guard let webView, webView.isInteractivePage else { return }
			let ipcStart = SuspendingClock.now
			let raw = try? await webView.evaluateJavaScript(PerformanceNavigationTiming.collectionScript, in: nil, contentWorld: .defaultClient)
			guard !Task.isCancelled, let self, let parsed = PerformanceNavigationTiming.parseFields(raw) else { return }
			self.timingTask = nil
			let fields: [(String, any PerfValue)] = [
				("surface", self.surface.rawValue),
				("host", Perf.host(url, private: self.isPrivate)),
				("pid", pid),
			] + parsed + [("ipc_ms", PerformanceMonitor.ms(since: ipcStart))]
			self.monitor.log("nav.timing", fields: fields)
		}
	}

	@discardableResult
	func finish(url: URL?, pid: pid_t, status: Int?) -> Bool {
		let nav = active
		reset()
		guard let nav, monitor.isEnabled else { return false }
		let totalMs = PerformanceMonitor.ms(since: nav.start)
		let pidChanged = nav.startPID > 0 && pid > 0 && nav.startPID != pid
		monitor.tally("nav", ms: totalMs)
		monitor.log("nav.finish", ms: totalMs) { [
			"surface": surface.rawValue,
			"host": Perf.host(url, private: isPrivate),
			"pid": pid,
			"pid_changed": pidChanged,
			"status": status,
			"response_ms": nav.responseMs,
			"commit_ms": nav.commitMs,
		] }
		return true
	}

	private func endLoadInterval() {
		if let interval = loadInterval {
			monitor.signposter.endInterval("PageLoad", interval)
			loadInterval = nil
		}
	}
}
