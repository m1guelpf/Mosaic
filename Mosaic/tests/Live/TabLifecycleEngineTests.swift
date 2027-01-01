import os
import AppKit
import WebKit
@testable import Mosaic
import Testing
import Foundation
import Dependencies

extension LiveSuite {
	@Suite("Tab Pool, Lifecycle, Adoption & Background Loading")
	@MainActor
	struct TabLifecycleEngineTests {
		@Test(arguments: [false, true])
		func `Tab presentation waits for resume and measures only the latest switch`(reselect: Bool) async throws {
			try await withMainWindow(store: .makePrivate()) { controller, pool, _ in
				let blank = URL(string: "about:blank")!
				let (tab, session) = try #require(controller.openTab(url: blank, select: false))
				await session.waitUntilReady()
				try #require(await pool.suspendTab(tab.id))

				var presentations: [String] = []
				controller.performanceMonitor = PerformanceMonitor(enabled: true, logSink: { line in
					if line.hasPrefix("perf.tab.switch_present ") { presentations.append(line) }
				})
				session.activationTask = Task {
					defer { session.activationTask = nil }
					try? await Task.sleep(for: .milliseconds(80))
					#expect(presentations.isEmpty)
					await session.resumeOrReload()
				}

				controller.focusTabForDialog(tab.id)
				if reselect {
					_ = try #require(controller.openTab(url: blank))
					controller.focusTabForDialog(tab.id)
				}
				#expect(session.webView.window != nil)
				#expect(session.webView.isSuspendedPage)

				try #require(await eventually { !presentations.isEmpty })
				#expect(session.webView.isInteractivePage)
				try #require(presentations.count == 1)
				#expect(presentations[0].contains(reselect ? "state=warm" : "state=suspended"))
				let ms = try #require(presentations[0].split(separator: " ").first { $0.hasPrefix("ms=") })
				#expect(try #require(Double(ms.dropFirst(3))) >= 80)
			}
		}

		@Test func `Lazy tab pool keeps single live WebView, hibernates to disk, and enforces warning/critical pressure`() async throws {
			try await withTempDirectory("mosaic-tab-state") { tempDir in
				let persistence = TabStatePersistence(directoryURL: tempDir)
				let pool = WebTabPool(runtime: MosaicEngineRuntime(), persistence: persistence)
				let activeID = UUID()
				let session = pool.ensureSession(tabID: activeID, profileID: UUID(), url: nil)
				#expect(pool.liveTabCount == 1)

				try await session.webView.loadHTMLAndWait(
					"""
					<!doctype html><html><head><title>Hibernation Test</title></head>
					<body><script>sessionStorage.setItem('mosaic_key', 'preserved_42');</script></body></html>
					""",
					baseURL: URL(string: "https://example.com/")!
				)

				await pool.hibernateTab(activeID)
				#expect(pool.liveTabCount == 0)
				let persisted = await persistence.load(for: activeID)
				#expect(persisted.interactionState != nil || persisted.sessionStorage != nil)

				let store = BrowserStore()
				let spaceID = try #require(store.activeSpaceID)
				let activeTab = try #require(store.openTab(url: URL(string: "https://active.example.com")!, kind: .today, in: spaceID, select: true))
				let managedPool = WebTabPool(store: store, runtime: MosaicEngineRuntime(), persistence: persistence)
				_ = managedPool.ensureSession(tabID: activeTab.id, profileID: activeTab.profileID, url: nil)
				for i in 1...8 {
					let bg = try #require(store.openTab(url: URL(string: "https://bg\(i).example.com")!, kind: .today, in: spaceID, select: false))
					_ = managedPool.ensureSession(tabID: bg.id, profileID: bg.profileID, url: nil)
					managedPool.markWarm(bg.id, at: testBaseDate.addingTimeInterval(-100))
				}
				#expect(managedPool.liveTabCount == 9)

				let manager = TabLifecycleManager(pool: managedPool)
				#expect(await manager.evaluateNow(pressure: .warning).toHibernate.count == 3)
				#expect(managedPool.liveTabCount == 6)

				#expect(await manager.evaluateNow(pressure: .critical).toHibernate.count == 5)
				#expect(managedPool.liveTabCount == 1)

				managedPool.closeTab(activeTab.id)
				#expect(managedPool.liveTabCount == 0)
			}
		}

		@Test func `WebTabPool.adoptWebView promotes a live WKWebView with zero reload`() async throws {
			try await withTempDirectory("mosaic-adopt") { tempDir in
				let runtime = MosaicEngineRuntime()
				let pool = WebTabPool(runtime: runtime, persistence: TabStatePersistence(directoryURL: tempDir))
				let profileID = UUID()
				let liveView = MosaicWebView(configuration: runtime.makeConfiguration(profileID: profileID, isPrivate: false))
				try await liveView.loadHTMLAndWait(
					"<!doctype html><html><head><title>Peeked</title></head><body><script>window.__mosaicToken = 98765;</script></body></html>",
					baseURL: URL(string: "https://example.com/")!
				)

				let tabID = UUID()
				let adopted = pool.adoptWebView(liveView, tabID: tabID, profileID: profileID)
				#expect(adopted.webView === liveView && pool.webView(for: tabID) === liveView && pool.liveTabCount == 1)
				#expect(pool.ensureSession(tabID: tabID, profileID: profileID, url: URL(string: "https://example.com/")).webView === liveView)
				#expect(try await liveView.js("window.__mosaicToken") as Int? == 98765)

				pool.closeTab(tabID)
				#expect(pool.liveTabCount == 0)
			}
		}

		@Test func `Hibernated and suspended tab snapshots reload from disk without waking WebViews`() async throws {
			try await withTempDirectory("mosaic-snapshots") { stateDir in
				let store = BrowserStore()
				let persistence = TabStatePersistence(directoryURL: stateDir)
				let pool = WebTabPool(store: store, runtime: MosaicEngineRuntime(), persistence: persistence)
				let hostWindow = NSWindow(
					contentRect: NSRect(x: -4000, y: -4000, width: 640, height: 400),
					styleMask: [.titled], backing: .buffered, defer: false
				)
				hostWindow.isReleasedWhenClosed = false
				hideTestWindow(hostWindow)
				defer {
					for session in pool.liveSessions {
						pool.closeTab(session.tabID)
					}
					hostWindow.close()
				}

				let spaceID = try #require(store.activeSpaceID)
				let tab2 = try #require(store.openTab(url: URL(string: "https://two.example")!, title: "Suspended Tab", kind: .pinned, in: spaceID))
				let tab3 = try #require(store.openTab(url: URL(string: "https://three.example")!, title: "Hibernated Favorite", kind: .favorite, in: spaceID))

				for (tab, color) in [(tab2, "#1c64f2"), (tab3, "#16a34a")] {
					let session = pool.ensureSession(tabID: tab.id, profileID: tab.profileID, url: nil)
					session.webView.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
					hostWindow.contentView?.addSubview(session.webView)
					try await session.webView.loadHTMLAndWait(
						"<html><body style='margin:0;background:\(color);color:#fff;font:48px sans-serif'>\(tab.title)</body></html>",
						baseURL: try #require(URL(string: tab.url))
					)
					#expect(await pool.captureSnapshot(for: tab.id) != nil)
					session.webView.removeFromSuperview()
					pool.markWarm(tab.id)
				}

				#expect(await eventually { await persistence.loadSnapshot(for: tab3.id) != nil })
				_ = await pool.suspendTab(tab2.id)
				#expect(pool.session(for: tab2.id)?.runtimeState.sleepState == .suspended)
				#expect(await pool.hibernateTab(tab3.id))
				#expect(pool.webView(for: tab3.id) == nil)

				let coldPool = WebTabPool(store: store, runtime: pool.runtime, persistence: persistence)
				#expect(await coldPool.resolveSnapshot(for: tab3.id, preferLive: false, isPrivate: false) != nil)
				#expect(coldPool.webView(for: tab3.id) == nil)
				#expect(await pool.resolveSnapshot(for: tab2.id, preferLive: false, isPrivate: false) != nil)
			}
		}

		@Test func `Background links load immediately across entry points and reveal without a second HTTP request`() async throws {
			let hitCounts = OSAllocatedUnfairLock(initialState: [String: Int]())
			let server = try await LoopbackHTTPServer.start { req in
				hitCounts.withLock { $0[req.path, default: 0] += 1 }
				let title = "Loaded \(req.path)"
				return LoopbackHTTPServer.response(body: """
				<!doctype html><html><head><title>\(title)</title></head>
				<body><script>window.__bgLoaded = true; window.__bgWidth = window.innerWidth;</script><p>\(title)</p></body></html>
				""")
			}
			defer { server.stop() }

			let store = BrowserStore()
			let sourceTab = try #require(store.openTab(url: URL(string: "about:blank")!, kind: .today, select: true))
			let runtime = MosaicEngineRuntime()
			try await withMainWindow(store: store, runtime: runtime) { controller, pool, window in
				let sourceSession = controller.ensureTabSession(for: sourceTab, restoreFromDisk: false)
				let sourceURL = server.url("/source")

				@MainActor func expectBackgroundLoaded(path: String, tabID: UUID) async throws -> WebTabSession {
					guard let session = pool.session(for: tabID) else {
						Issue.record("Missing session for \(path)")
						throw CancellationError()
					}
					#expect(store.runtimeState(for: tabID).sleepState == .warm && session.warmSince != nil)
					#expect(session.webView.window == nil && session.webView.frame.width > 0 && session.webView.frame.height > 0)
					#expect(await eventually {
						hitCounts.withLock { $0[path, default: 0] } >= 1 && !session.webView.isLoading && store.tabs[id: tabID]?.title == "Loaded \(path)"
					})
					#expect(hitCounts.withLock { $0[path, default: 0] } == 1)
					return session
				}

				// 1. Cmd-click loads immediately in background without switching active tab.
				let cmdURL = server.url("/bg-cmd")
				#expect(controller.handleActivatedLink(from: sourceTab.id, fromURL: sourceURL, toURL: cmdURL, modifiers: .command, isMainTarget: true))
				#expect(store.activeTabID == sourceTab.id)
				let cmdTab = try #require(store.tabs.last { $0.url == cmdURL.absoluteString })
				let cmdSession = try await expectBackgroundLoaded(path: "/bg-cmd", tabID: cmdTab.id)
				#expect(try await cmdSession.webView.js("window.__bgLoaded === true") as Bool? == true)
				#expect(try (await cmdSession.webView.js("window.__bgWidth") as Double? ?? 0) > 0)
				#expect(try await cmdSession.webView.js("document.visibilityState") as String? == "hidden")

				// 2. Context menu loads in background; re-ensuring keeps .warm and resumes suspended.
				let ctxURL = server.url("/bg-ctx")
				sourceSession.openURLInNewTab(ctxURL)
				#expect(store.activeTabID == sourceTab.id)
				let ctxTab = try #require(store.tabs.last { $0.url == ctxURL.absoluteString })
				let ctxSession = try await expectBackgroundLoaded(path: "/bg-ctx", tabID: ctxTab.id)

				let originalWarmSince = try #require(ctxSession.warmSince)
				#expect(controller.ensureTabSession(for: ctxTab, activate: false) === ctxSession)
				#expect(store.runtimeState(for: ctxTab.id).sleepState == .warm && ctxSession.warmSince == originalWarmSince)
				#expect(await pool.suspendTab(ctxTab.id))
				#expect(store.runtimeState(for: ctxTab.id).sleepState == .suspended)
				#expect(controller.ensureTabSession(for: ctxTab, activate: false) === ctxSession)
				#expect(store.runtimeState(for: ctxTab.id).sleepState == .warm)
				await ctxSession.waitUntilReady(timeout: .seconds(5))

				// 3. Peek background link loads without closing Peek or switching tabs.
				controller.presentPeek(url: server.url("/peek-src"), profileID: sourceTab.profileID, sourceTabID: sourceTab.id)
				let peekDelegate = try #require(controller.activeTargetWebView?.uiDelegate as? MosaicWebViewDelegate)
				let peekBgURL = server.url("/bg-peek")
				peekDelegate.openURLInNewTab(peekBgURL)
				#expect(store.activeTabID == sourceTab.id && controller.hasOpenPeek(for: sourceTab.id))
				let peekBgTab = try #require(store.tabs.last { $0.url == peekBgURL.absoluteString })
				_ = try await expectBackgroundLoaded(path: "/bg-peek", tabID: peekBgTab.id)

				// 4. Popup window opens background links into main window.
				final class SizedWindowFeatures: WKWindowFeatures {
					override var width: NSNumber? {
						480
					}

					override var height: NSNumber? {
						400
					}
				}
				_ = controller.openChildWebView(
					from: sourceTab.id, sourceFrameID: 0, url: sourceURL,
					configuration: runtime.makeConfiguration(profileID: sourceTab.profileID, isPrivate: false),
					windowFeatures: SizedWindowFeatures()
				)
				let popup = try #require(controller.auxiliaryWindows.last as? PopupWindowController)
				let popupBgURL = server.url("/bg-popup")
				popup.webDelegate.openURLInNewTab(popupBgURL)
				#expect(store.activeTabID == sourceTab.id)
				let popupBgTab = try #require(store.tabs.last { $0.url == popupBgURL.absoluteString })
				_ = try await expectBackgroundLoaded(path: "/bg-popup", tabID: popupBgTab.id)

				// 5. Extension opening an inactive tab loads immediately in the background.
				let extTabID = try #require(controller.extensionOpenTab(url: server.url("/bg-ext"), profileID: sourceTab.profileID, activate: false, pinned: false))
				#expect(store.activeTabID == sourceTab.id)
				_ = try await expectBackgroundLoaded(path: "/bg-ext", tabID: extTabID)

				// Switching to the preloaded tab reuses the live WebView with zero second HTTP request.
				store.selectTab(cmdTab.id)
				#expect(await eventually { cmdSession.webView.window === window })
				#expect(controller.activeWebView === cmdSession.webView && store.runtimeState(for: cmdTab.id).sleepState == .active)
				#expect(try await cmdSession.webView.js("window.__bgLoaded === true") as Bool? == true)
				#expect(hitCounts.withLock { $0["/bg-cmd", default: 0] } == 1)

				try await ctxSession.webView.evaluateJavaScript("document.body.append(new Audio('/media'))")
				#expect(await pool.suspendTab(ctxTab.id))
				#expect(hitCounts.withLock { $0["/media"] == nil })
				store.selectTab(ctxTab.id)
				#expect(await eventually { hitCounts.withLock { $0["/media"] != nil } })
				#expect(hitCounts.withLock { $0["/bg-ctx", default: 0] } == 1)
			}
		}

		@Test func `Mosaic Lite stays single-view on links and palette navigation without creating tabs`() async throws {
			let server = try await LoopbackHTTPServer.start { req in
				LoopbackHTTPServer.response(body: "<!doctype html><html><body><p>\(req.path)</p></body></html>")
			}
			defer { server.stop() }

			let store = BrowserStore()
			try await withMainWindow(store: store) { controller, _, _ in
				let tabCountBefore = store.tabs.count
				controller.openMosaicLite(url: server.url("/start"))
				let lite = try #require(controller.auxiliaryWindows.last as? MosaicLiteWindowController)
				#expect(lite.webDelegate.onOpenURLInNewTab == nil)

				let linkURL = server.url("/lite-link")
				lite.webDelegate.openURLInNewTab(linkURL)
				#expect(await eventually { lite.webView.url == linkURL && !lite.webView.isLoading })
				#expect(store.tabs.count == tabCountBefore)

				let paletteURL = server.url("/lite-palette")
				lite.navigatePaletteURL(paletteURL, openInNewTab: true)
				#expect(await eventually { lite.webView.url == paletteURL && !lite.webView.isLoading })
				#expect(store.tabs.count == tabCountBefore)
			}
		}

		@Test func `Mosaic Lite updates URL bar host across cross-host links, target blank, redirects, back, and palette`() async throws {
			let portBox = OSAllocatedUnfairLock(initialState: UInt16(0))
			let server = try await LoopbackHTTPServer.start { req in
				let port = portBox.withLock { $0 }
				switch req.path {
					case "/start":
						return LoopbackHTTPServer.response(body: """
						<!doctype html><html><body>
						<a id="cross" href="http://localhost:\(port)/other">Other</a>
						</body></html>
						""")
					case "/other":
						return LoopbackHTTPServer.response(body: """
						<!doctype html><html><body>
						<a id="blank" href="http://127.0.0.1:\(port)/from-blank" target="_blank">Blank</a>
						</body></html>
						""")
					case "/from-blank":
						return LoopbackHTTPServer.response(body: """
						<!doctype html><html><body>
						<a id="redir" href="http://127.0.0.1:\(port)/redirect">Redirect</a>
						</body></html>
						""")
					case "/redirect":
						return LoopbackHTTPServer.response(
							status: "302 Found",
							extraHeaders: ["Location: http://localhost:\(port)/redirected"],
							body: ""
						)
					default:
						return LoopbackHTTPServer.response(body: "<!doctype html><html><body><p>\(req.path)</p></body></html>")
				}
			}
			portBox.withLock { $0 = server.port }
			defer { server.stop() }

			let store = BrowserStore()
			try await withMainWindow(store: store) { controller, _, _ in
				let startURL = server.url("/start")
				let otherURL = URL(string: "http://localhost:\(server.port)/other")!
				let fromBlankURL = server.url("/from-blank")
				let redirectedURL = URL(string: "http://localhost:\(server.port)/redirected")!
				let paletteURL = server.url("/palette")

				controller.openMosaicLite(url: startURL)
				let lite = try #require(controller.auxiliaryWindows.last as? MosaicLiteWindowController)
				#expect(await eventually { lite.webView.url == startURL && !lite.webView.isLoading })
				#expect(lite.addressBarLabel.hostStringValue == "127.0.0.1")

				_ = try await lite.webView.evaluateJavaScript("document.getElementById('cross').click()")
				#expect(await eventually { lite.webView.url == otherURL && !lite.webView.isLoading })
				#expect(lite.addressBarLabel.hostStringValue == "localhost")

				_ = try await lite.webView.evaluateJavaScript("document.getElementById('blank').click()")
				#expect(await eventually { lite.webView.url == fromBlankURL && !lite.webView.isLoading })
				#expect(lite.addressBarLabel.hostStringValue == "127.0.0.1")

				_ = try await lite.webView.evaluateJavaScript("document.getElementById('redir').click()")
				#expect(await eventually { lite.webView.url == redirectedURL && !lite.webView.isLoading })
				#expect(lite.addressBarLabel.hostStringValue == "localhost")

				lite.webView.goBack()
				#expect(await eventually { lite.webView.url == fromBlankURL && !lite.webView.isLoading })
				#expect(lite.addressBarLabel.hostStringValue == "127.0.0.1")

				lite.navigatePaletteURL(otherURL, openInNewTab: false)
				#expect(await eventually { lite.webView.url == otherURL && !lite.webView.isLoading })
				#expect(lite.addressBarLabel.hostStringValue == "localhost")

				lite.navigatePaletteURL(paletteURL, openInNewTab: false)
				#expect(await eventually { lite.webView.url == paletteURL && !lite.webView.isLoading })
				#expect(lite.addressBarLabel.hostStringValue == "127.0.0.1")
			}
		}

		@Test func `Suspending a page right after load skips deferred translation detection, snapshots, and permission pushes`() async throws {
			let server = try await LoopbackHTTPServer.start { _ in
				LoopbackHTTPServer.response(body: "<!doctype html><html lang=\"es\"><body><p>Hola mundo, esta es una pagina de prueba para deteccion de idioma.</p></body></html>")
			}
			defer { server.stop() }

			try await withWebView(mounted: true) { webView, _, _ in
				webView.load(URLRequest(url: server.url("/es")))
				await webView.waitUntilLoaded(timeout: .seconds(5))
				#expect(await webView.suspendPage())
				#expect(webView.isSuspendedPage && !webView.isInteractivePage)
				#expect(await webView.snapshot() == nil)
				WebNotificationManager.syncPermission(.granted, for: "127.0.0.1", on: webView, live: true)
				try await Task.sleep(for: .milliseconds(400))
				#expect(webView.isSuspendedPage && webView.translation.state == .none)
			}
		}
	}
}
