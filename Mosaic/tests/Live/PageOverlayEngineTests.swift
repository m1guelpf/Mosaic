import os
import AppKit
import WebKit
import Network
import Testing
import WebKitSPI
import Foundation
@testable import Mosaic

extension LiveSuite {
	@Suite("Live Error Pages, History Filtering & Crash Recovery")
	@MainActor
	struct PageOverlayEngineTests {
		@Test func `Empty 500 variants show error overlay without downloading while non-empty 500 renders untouched`() async throws {
			try await withTempDirectory("mosaic-err-dl") { dlDir in
				let server = try await LoopbackHTTPServer.start { req in
					switch req.path {
						case "/empty-500":
							return LoopbackHTTPServer.response(status: "500 Internal Server Error", contentType: "text/html", body: "")
						case "/empty-500-no-cl":
							return Data("HTTP/1.1 500 Internal Server Error\r\nConnection: close\r\n\r\n".utf8)
						case "/empty-500-octet":
							return LoopbackHTTPServer.response(status: "500 Internal Server Error", contentType: "application/octet-stream", body: "")
						case "/body-500":
							return LoopbackHTTPServer.response(status: "500 Internal Server Error", body: "<html><body><h1>Custom 500 Body</h1></body></html>")
						default:
							return LoopbackHTTPServer.response(status: "404 Not Found")
					}
				}
				defer { server.stop() }

				try await withWebView { webView, delegate, _ in
					let downloads = DownloadManager(destinationDirectory: dlDir)
					delegate.downloadManager = downloads

					let empty500 = server.url("/empty-500")
					webView.loadNavigableURL(empty500)
					#expect(await eventually { webView.pageError == .http(500, url: empty500, isProvisional: false) })
					#expect(webView.lastMainFrameHTTPStatus == 500 && !delegate.shouldRecordHistoryForCurrentCommit)

					let noCL = server.url("/empty-500-no-cl")
					webView.loadNavigableURL(noCL)
					#expect(await eventually { webView.pageError == .http(500, url: noCL, isProvisional: false) })

					let octet = server.url("/empty-500-octet")
					webView.loadNavigableURL(octet)
					#expect(await eventually { webView.pageError == .http(500, url: octet, isProvisional: true) })
					#expect(downloads.items.isEmpty)

					webView.loadNavigableURL(server.url("/body-500"))
					await webView.waitUntilLoaded(timeout: .seconds(5))
					let bodyText = try await webView.evaluateJavaScript("document.body.innerText", in: nil, contentWorld: .defaultClient) as? String
					#expect(bodyText?.contains("Custom 500 Body") == true)
					#expect(webView.pageError == nil && webView.lastMainFrameHTTPStatus == 500 && !delegate.shouldRecordHistoryForCurrentCommit)
				}
			}
		}

		@Test func `Reloading a recovered empty 500 clears error overlay without BFCache resurrection`() async throws {
			let recovered = OSAllocatedUnfairLock(initialState: false)
			let server = try await LoopbackHTTPServer.start { _ in
				if recovered.withLock({ $0 }) {
					return LoopbackHTTPServer.response(body: "<html><body><h1>Back Online</h1></body></html>")
				}
				return LoopbackHTTPServer.response(status: "500 Internal Server Error", contentType: "text/html", body: "")
			}
			defer { server.stop() }

			try await withWebView { webView, _, _ in
				let flakyURL = server.url("/flaky")
				webView.loadNavigableURL(flakyURL)
				#expect(await eventually { webView.pageError == .http(500, url: flakyURL, isProvisional: false) })

				recovered.withLock { $0 = true }
				webView.reload()
				#expect(await eventually { webView.pageError == nil && webView.lastMainFrameHTTPStatus == 200 && !webView.isLoading })
				let text = try await webView.evaluateJavaScript("document.body.innerText", in: nil, contentWorld: .defaultClient) as? String
				#expect(text?.contains("Back Online") == true)
			}
		}

		@Test func `Reloading after stopping an uncommitted initial load retries the requested URL`() async throws {
			let state = OSAllocatedUnfairLock(initialState: (attempts: 0, held: [NWConnection]()))
			let server = try await LoopbackHTTPServer.startStreaming { _, conn in
				let attempt = state.withLock { s -> Int in
					s.attempts += 1
					if s.attempts == 1 {
						s.held.append(conn)
					}
					return s.attempts
				}
				if attempt > 1 {
					let reply = LoopbackHTTPServer.response(body: "<html><body><h1>Recovered After Stop</h1></body></html>")
					conn.send(content: reply, completion: .contentProcessed { _ in conn.cancel() })
				}
			}
			defer {
				state.withLock { $0.held }.forEach { $0.cancel() }
				server.stop()
			}

			try await withWebView { webView, _, _ in
				let targetURL = server.url("/slow")
				webView.loadNavigableURL(targetURL)
				#expect(await eventually { state.withLock { $0.attempts >= 1 } })

				webView.stopLoading()
				#expect(await eventually { !webView.isLoading })
				#expect(webView.url == nil && webView.pageError == nil)

				#expect(webView.reload() != nil)
				await webView.waitUntilLoaded(timeout: .seconds(5))
				#expect(webView.url == targetURL && webView.pageError == nil && state.withLock { $0.attempts == 2 })
				let text = try await webView.evaluateJavaScript("document.body.innerText", in: nil, contentWorld: .defaultClient) as? String
				#expect(text?.contains("Recovered After Stop") == true)
			}
		}

		@Test func `Provisional connection refusal updates displayedURL and canGoBack KVO and restores prior page on goBack`() async throws {
			let server = try await LoopbackHTTPServer.start { _ in
				LoopbackHTTPServer.response(body: "<html><body><h1>Healthy Page</h1></body></html>")
			}
			defer { server.stop() }

			let closed = try await LoopbackHTTPServer.start { _ in Data() }
			let refusedURL = closed.url("/refused")
			closed.stop()

			try await withWebView { webView, delegate, _ in
				var observedURLs: [URL?] = []
				var observedCanGoBack: [Bool] = []
				let urlObs = webView.observeOnMain(\.displayedURL) { view, _, _ in observedURLs.append(view.displayedURL) }
				let backObs = webView.observeOnMain(\.canGoBack) { view, _, _ in observedCanGoBack.append(view.canGoBack) }
				defer { withExtendedLifetime((urlObs, backObs)) {} }

				let okURL = server.url("/ok")
				webView.loadNavigableURL(okURL)
				await webView.waitUntilLoaded(timeout: .seconds(5))
				#expect(!webView.canGoBack && webView.displayedURL == okURL && delegate.shouldRecordHistoryForCurrentCommit)
				#expect(observedURLs.last == okURL)

				webView.loadNavigableURL(refusedURL)
				#expect(await eventually { webView.pageError?.mcpCode == "ERR_CONNECTION_REFUSED" })
				#expect(webView.pageError?.isProvisional == true && webView.displayedURL == refusedURL && webView.canGoBack)
				#expect(observedURLs.last == refusedURL && observedCanGoBack.last == true)

				webView.goBack()
				#expect(webView.pageError == nil && webView.displayedURL == okURL && !webView.canGoBack)
				#expect(observedURLs.last == okURL && observedCanGoBack.last == false)
			}
		}

		@Test func `Crash auto-reload banner, explicit Exit page, and background termination reasons survive until reveal`() async throws {
			let server = try await LoopbackHTTPServer.start { _ in
				LoopbackHTTPServer.response(body: "<html><body><h1>Crash Test</h1></body></html>")
			}
			defer { server.stop() }

			try await withWebView(mounted: true) { webView, delegate, hostView in
				let container = try #require(hostView)
				let pageURL = server.url("/crash")
				webView.loadNavigableURL(pageURL)
				await webView.waitUntilLoaded(timeout: .seconds(5))

				// Foreground SIGKILL auto-reloads with .reloaded(.problem) banner.
				let initialPID = webView.webProcessPID
				#expect(initialPID > 0)
				kill(initialPID, SIGKILL)
				#expect(await eventually {
					webView.overlayState.banner == .reloaded(.problem) && !webView.isLoading && webView.pageError == nil && webView.webProcessPID != initialPID && webView.webProcessPID > 0
				})
				webView.overlayState.banner = nil

				// Explicit Exit page lands on .repeatedCrash without auto-reloading, then recovers on .reload action.
				let preExitPID = webView.webProcessPID
				delegate.exitUnresponsivePage()
				#expect(await eventually { webView.pageError == .repeatedCrash(url: pageURL) })
				#expect(webView.overlayState.banner == nil)

				delegate.performErrorAction(.reload)
				#expect(await eventually { webView.pageError == nil && !webView.isLoading && webView.lastMainFrameHTTPStatus == 200 })
				#expect(webView.webProcessPID > 0 && webView.webProcessPID != preExitPID)

				// Background SIGKILL defers reload until view is re-mounted; subsequent navigation clears banner.
				let bgPID = webView.webProcessPID
				webView.removeFromSuperview()
				kill(bgPID, SIGKILL)
				#expect(await eventually { delegate.hasPendingRevealReload })
				#expect(webView.pageError == nil)

				container.mountAutoresizing(webView)
				#expect(!delegate.hasPendingRevealReload && webView.overlayState.banner == .reloaded(.problem))
				#expect(await eventually { !webView.isLoading && webView.lastMainFrameHTTPStatus == 200 })

				webView.loadNavigableURL(server.url("/next"))
				await webView.waitUntilLoaded(timeout: .seconds(5))
				#expect(webView.overlayState.banner == nil)

				// Background CPU and memory terminations preserve exact banner reasons until reveal.
				for (reason, expectedBanner): (MosaicProcessTerminationReason, PageBanner) in [
					(.exceededCPULimit, .reloaded(.significantEnergy)),
					(.exceededMemoryLimit, .reloaded(.significantMemory)),
				] {
					webView.removeFromSuperview()
					delegate._webView(webView, webContentProcessDidTerminateWithReason: reason)
					#expect(delegate.hasPendingRevealReload)
					container.mountAutoresizing(webView)
					#expect(!delegate.hasPendingRevealReload && webView.overlayState.banner == expectedBanner)
					#expect(await eventually { !webView.isLoading && webView.lastMainFrameHTTPStatus == 200 })
				}
			}
		}

		@Test func `Suspended background tab whose process dies reloads once on reveal without double-reloading`() async throws {
			let requestCount = OSAllocatedUnfairLock(initialState: 0)
			let server = try await LoopbackHTTPServer.start { _ in
				requestCount.withLock { $0 += 1 }
				return LoopbackHTTPServer.response(body: "<html><body><h1>Suspended Tab</h1></body></html>")
			}
			defer { server.stop() }

			let store = BrowserStore()
			let pool = WebTabPool(store: store, runtime: MosaicEngineRuntime())
			let pageURL = server.url("/suspended")
			let tab = try #require(store.openTab(url: pageURL, kind: .today))
			let session = pool.ensureSession(tabID: tab.id, profileID: tab.profileID, url: pageURL, isPrivate: true, restoreFromDisk: false)
			defer { pool.closeTab(tab.id) }

			let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
			let container = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
			win.contentView = container
			container.mountAutoresizing(session.webView)
			defer { win.orderOut(nil) }

			await session.webView.waitUntilLoaded(timeout: .seconds(5))
			let pidBeforeSuspend = session.webView.webProcessPID
			#expect(pidBeforeSuspend > 0)

			session.webView.removeFromSuperview()
			pool.markWarm(tab.id)
			#expect(await pool.suspendTab(tab.id))
			#expect(session.runtimeState.sleepState == .suspended)

			let requestsBeforeKill = requestCount.withLock { $0 }
			kill(pidBeforeSuspend, SIGKILL)
			#expect(await eventually { session.hasPendingRevealReload })
			#expect(requestCount.withLock { $0 } == requestsBeforeKill)

			let restored = pool.ensureSession(tabID: tab.id, profileID: tab.profileID, url: pageURL, isPrivate: true, restoreFromDisk: false)
			#expect(restored !== session && restored.activationTask != nil)
			container.mountAutoresizing(restored.webView)
			await restored.waitUntilReady(timeout: .seconds(5))
			#expect(!restored.hasPendingRevealReload && restored.webView.overlayState.banner == .reloaded(.problem))
			#expect(restored.webView.webProcessPID > 0 && restored.webView.webProcessPID != pidBeforeSuspend)
			#expect(requestCount.withLock { $0 } == requestsBeforeKill + 1)
		}

		@Test func `HTTP 500 error pages are excluded from history and tab snapshots`() async throws {
			let server = try await LoopbackHTTPServer.start { req in
				if req.path == "/ok" {
					return LoopbackHTTPServer.response(body: "<html><body><h1>Recorded</h1></body></html>")
				}
				return LoopbackHTTPServer.response(status: "500 Internal Server Error", contentType: "text/html", body: "")
			}
			defer { server.stop() }

			let store = BrowserStore()
			let pool = WebTabPool(store: store, runtime: MosaicEngineRuntime())
			let errURL = server.url("/err")
			let tab = try #require(store.openTab(url: errURL, kind: .today))
			let session = pool.ensureSession(tabID: tab.id, profileID: tab.profileID, url: errURL, isPrivate: true, restoreFromDisk: false)
			defer { pool.closeTab(tab.id) }

			let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
			win.contentView = session.webView
			defer { win.orderOut(nil) }

			#expect(await eventually { session.webView.pageError == .http(500, url: errURL, isProvisional: false) })
			#expect(!session.shouldRecordHistoryForCurrentCommit)
			#expect(await pool.captureSnapshot(for: tab.id) == nil && pool.cachedSnapshot(for: tab.id) == nil)

			session.webView.loadNavigableURL(server.url("/ok"))
			await session.webView.waitUntilLoaded(timeout: .seconds(5))
			#expect(session.webView.pageError == nil && session.shouldRecordHistoryForCurrentCommit)
		}
	}
}
