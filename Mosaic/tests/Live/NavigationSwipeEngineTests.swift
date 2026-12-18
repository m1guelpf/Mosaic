import AppKit
import WebKit
import Testing
import WebKitSPI
import Foundation
import CoreGraphics
@testable import Mosaic

extension LiveSuite {
	@Suite("Navigation Swipe WebKit Engine", .serialized)
	@MainActor
	struct NavigationSwipeEngineTests {
		private static func scrollEvent(
			window: NSWindow, at point: NSPoint, dx: Int32, dy: Int32 = 0,
			precise: Bool = true, phase: NSEvent.Phase = [], time: TimeInterval
		) throws -> NSEvent {
			let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0))
			if precise {
				cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(dy))
				cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: Double(dx))
			}
			cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
			let cgPhase: Int64 = switch phase {
				case .began: Int64(CGScrollPhase.began.rawValue)
				case .changed: Int64(CGScrollPhase.changed.rawValue)
				case .ended: Int64(CGScrollPhase.ended.rawValue)
				case .cancelled: Int64(CGScrollPhase.cancelled.rawValue)
				case .mayBegin: Int64(CGScrollPhase.mayBegin.rawValue)
				default: 0
			}
			cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: cgPhase)
			cg.setIntegerValueField(CGEventField(rawValue: 137)!, value: 1) // natural scrolling
			cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
			cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
			cg.timestamp = CGEventTimestamp(time * 1_000_000_000)
			let screen = window.convertPoint(toScreen: point)
			if let primaryH = NSScreen.screens.first?.frame.height {
				cg.location = CGPoint(x: screen.x, y: primaryH - screen.y)
			}
			return try #require(NSEvent(cgEvent: cg))
		}

		@Test func `Live WKWebView supports Trackpad/Magic Mouse back, forward, hold-to-expand, and diagonal swipes on tall pages`() async throws {
			let server = try await LoopbackHTTPServer.start { req in
				let title = switch req.path { case "/p1": "Page One"; case "/p2": "Page Two"; default: "Page Three" }
				return LoopbackHTTPServer.response(body: "<!doctype html><html><head><title>\(title)</title></head><body style='height:3200px;margin:0'><h1>\(title)</h1></body></html>")
			}
			defer { server.stop() }

			try await withMainWindow { controller, _, window in
				window.setFrameOrigin(.zero)
				let webView = try #require(controller.openTab(url: server.url("/p1"), select: true)).session.webView
				webView.setWindowOcclusionDetectionEnabled(false)
				await webView.waitUntilLoaded()
				#expect(!webView.allowsBackForwardNavigationGestures)

				for path in ["/p2", "/p3"] {
					webView.load(URLRequest(url: server.url(path)))
					#expect(await eventually { webView.url?.path == path && !webView.isLoading })
				}
				await webView.waitForNextPresentationUpdate()

				let swipe = controller.pageOverlay.navigationSwipe
				swipe.titleRevealDelay = .milliseconds(70)
				swipe.holdExpandDelay = .milliseconds(90)
				let mid = webView.convert(NSPoint(x: webView.bounds.midX, y: webView.bounds.midY), to: nil)
				var t = ProcessInfo.processInfo.systemUptime
				#expect(swipe.isHidden)

				// 1) Slightly diagonal horizontal swipe on scrolled tall page triggers pull without vertical scroll
				_ = try await webView.js("window.scrollTo(0, 500); window.scrollY") as Double?
				await webView.waitForNextPresentationUpdate()
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 0, phase: .began, time: t))
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 16, dy: -2, phase: .changed, time: t + 0.01))
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 18, dy: -2, phase: .changed, time: t + 0.02))
				#expect(await eventually(timeout: .seconds(2)) {
					if case .pulling = swipe.state.presentation?.mode { swipe.state.presentation?.direction == .back } else { false }
				})
				#expect(!swipe.isHidden)
				#expect((try await webView.js("window.scrollY") as Double?) == 500)

				// Cross threshold -> ready arrow badge (entries stay lazy on quick swipe) -> release navigates to Page Two
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 60, phase: .changed, time: t + 0.03))
				#expect(swipe.state.presentation?.stage == .ready && swipe.state.entries.isEmpty)
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 0, phase: .ended, time: t + 0.04))
				#expect(await eventually { webView.url?.path == "/p2" && !webView.isLoading })

				// 2) Forward swipe back to Page Three
				t += 0.10
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: -18, phase: .began, time: t))
				#expect(await eventually(timeout: .seconds(2)) {
					if case .pulling = swipe.state.presentation?.mode { swipe.state.presentation?.direction == .forward } else { false }
				})
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: -70, phase: .changed, time: t + 0.01))
				#expect(swipe.state.presentation?.stage == .ready && swipe.state.entries.isEmpty)
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 0, phase: .ended, time: t + 0.02))
				#expect(await eventually { webView.url?.path == "/p3" && !webView.isLoading })
				await webView.waitForNextPresentationUpdate()

				// 3) Magic Mouse hold reveals title pill first, then expands history card -> vertical drag selects Page One without scrolling page
				_ = try await webView.js("window.scrollTo(0, 400); window.scrollY") as Double?
				await webView.waitForNextPresentationUpdate()
				t += 0.10
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 20, phase: .began, time: t))
				#expect(await eventually(timeout: .seconds(2)) { swipe.state.presentation?.stage == .pulling })
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 70, phase: .changed, time: t + 0.01))
				#expect(swipe.state.presentation?.stage == .ready)
				#expect(await eventually(timeout: .seconds(2)) { swipe.state.presentation?.stage == .readyWithTitle })
				#expect(swipe.state.entries.first?.title == "Page Two")
				#expect(await eventually(timeout: .seconds(2)) { swipe.state.presentation?.mode == .expanded(selectedIndex: 0) })
				#expect(swipe.state.entries.map(\.title) == ["Page Two", "Page One", "Search History"])

				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 0, dy: 32, phase: .changed, time: t + 0.20))
				#expect(swipe.state.presentation?.mode == .expanded(selectedIndex: 1))
				#expect((try await webView.js("window.scrollY") as Double?) == 400)
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 0, phase: .ended, time: t + 0.22))
				#expect(await eventually { webView.url?.path == "/p1" && !webView.isLoading })
				#expect(await eventually { swipe.isHidden && swipe.state.entries.isEmpty })
			}
		}

		@Test func `Horizontal containers and JS preventDefault block swipe, while phaseless wheels and error overlays still navigate`() async throws {
			let server = try await LoopbackHTTPServer.start { req in
				switch req.path {
					case "/start":
						return LoopbackHTTPServer.response(body: "<!doctype html><html><head><title>Start</title></head><body>Start</body></html>")
					case "/carousel":
						return LoopbackHTTPServer.response(body: """
						<!doctype html><html><body style="margin:0;height:100vh">
						<div id="box" style="width:100vw;height:100vh;overflow-x:auto"><div style="width:3000px;height:100%">Wide</div></div>
						<script>document.getElementById('box').scrollLeft = 500;</script></body></html>
						""")
					case "/canvas":
						return LoopbackHTTPServer.response(body: """
						<!doctype html><html><body style="margin:0;height:100vh">
						<script>window.__w = 0; window.addEventListener('wheel', e => { window.__w++; e.preventDefault(); }, { passive: false });</script>
						</body></html>
						""")
					default:
						return LoopbackHTTPServer.response(body: "<!doctype html><html><head><title>Two</title></head><body>Two</body></html>")
				}
			}
			defer { server.stop() }

			try await withMainWindow { controller, _, window in
				window.setFrameOrigin(.zero)
				let webView = try #require(controller.openTab(url: server.url("/start"), select: true)).session.webView
				webView.setWindowOcclusionDetectionEnabled(false)
				await webView.waitUntilLoaded()

				let swipe = controller.pageOverlay.navigationSwipe
				swipe.phaselessIdleTimeout = .milliseconds(80)
				let mid = webView.convert(NSPoint(x: webView.bounds.midX, y: webView.bounds.midY), to: nil)
				var t = ProcessInfo.processInfo.systemUptime

				// 1) Horizontal overflow container consumes scroll -> no swipe takeover
				webView.load(URLRequest(url: server.url("/carousel")))
				#expect(await eventually { webView.url?.path == "/carousel" && !webView.isLoading })
				await webView.waitForNextPresentationUpdate()
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 0, phase: .began, time: t))
				for _ in 0..<4 {
					t += 0.015
					webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 24, phase: .changed, time: t))
					try? await Task.sleep(for: .milliseconds(20))
				}
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 0, phase: .ended, time: t + 0.015))
				try? await Task.sleep(for: .milliseconds(60))
				#expect(swipe.state.presentation == nil && webView.url?.path == "/carousel")
				#expect(((try await webView.js("document.getElementById('box').scrollLeft") as Double?) ?? 500) < 500)

				// 2) JS preventDefault wheel handler -> no swipe takeover
				webView.load(URLRequest(url: server.url("/canvas")))
				#expect(await eventually { webView.url?.path == "/canvas" && !webView.isLoading })
				await webView.waitForNextPresentationUpdate()
				t += 0.05
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 0, phase: .began, time: t))
				for _ in 0..<4 {
					t += 0.015
					webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 25, phase: .changed, time: t))
					try? await Task.sleep(for: .milliseconds(20))
				}
				webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 0, phase: .ended, time: t + 0.015))
				try? await Task.sleep(for: .milliseconds(60))
				#expect(swipe.state.presentation == nil && webView.url?.path == "/canvas")
				#expect(((try await webView.js("window.__w") as Int?) ?? 0) > 0)

				// 3) Phaseless discrete horizontal mouse wheel navigates back after idle timeout
				webView.load(URLRequest(url: server.url("/two")))
				#expect(await eventually { webView.url?.path == "/two" && !webView.isLoading })
				await webView.waitForNextPresentationUpdate()
				for _ in 0..<3 {
					t += 0.02
					webView.scrollWheel(with: try Self.scrollEvent(window: window, at: mid, dx: 1, precise: false, time: t))
					try? await Task.sleep(for: .milliseconds(20))
				}
				#expect(await eventually { webView.url?.path == "/canvas" && !webView.isLoading })

				// 4) Provisional error page covering webView exposes unified history entries, tracks isShowingError, and intercepts diagonal swipe via monitor
				#expect(!controller.pageOverlay.isShowingError)
				webView.pageError = PageError.classify(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost, url: try #require(URL(string: "https://broken.invalid/")), isProvisional: true)
				#expect(await eventually { controller.pageOverlay.isShowingError })
				#expect(webView.backForwardEntries(back: true, limit: 15).first?.target == .provisionalBack)
				try? await Task.sleep(for: .milliseconds(220))
				t = ProcessInfo.processInfo.systemUptime
				#expect(swipe.filterErrorOverlayScrollWheel(try Self.scrollEvent(window: window, at: mid, dx: 18, dy: -3, phase: .began, time: t)) == nil)
				#expect(swipe.state.presentation?.stage == .pulling)
				#expect(swipe.filterErrorOverlayScrollWheel(try Self.scrollEvent(window: window, at: mid, dx: 70, dy: -2, phase: .changed, time: t + 0.01)) == nil)
				#expect(swipe.state.presentation?.stage == .ready)
				_ = swipe.filterErrorOverlayScrollWheel(try Self.scrollEvent(window: window, at: mid, dx: 0, phase: .ended, time: t + 0.02))
				#expect(webView.pageError == nil)
				#expect(await eventually { !controller.pageOverlay.isShowingError })
			}
		}
	}
}
