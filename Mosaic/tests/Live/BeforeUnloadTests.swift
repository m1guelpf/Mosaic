import os
import AppKit
import WebKit
import Testing
import WebKitSPI
import Foundation
@testable import Mosaic
import Dependencies

extension LiveSuite {
	@Suite("BeforeUnload Prompts, Lifecycle Protection & Persistent Peek")
	@MainActor
	struct BeforeUnloadTests {
		@MainActor
		private final class PromptProbe {
			var allow = false
			var hosts: [String?] = []
			var count: Int {
				hosts.count
			}

			var isEmpty: Bool {
				hosts.isEmpty
			}

			func makePrompter() -> @MainActor (String?) async -> Bool {
				{ [self] host in hosts.append(host); return allow }
			}
		}

		private nonisolated static let armedHTML = """
		<!doctype html><html><body style="margin:0">
		<button id="arm" style="width:240px;height:120px" onclick="window.__clicked=true">Arm</button>
		<script>
		sessionStorage.setItem('draft', 'unsaved-text');
		history.replaceState({ draft: 42 }, '');
		window.addEventListener('beforeunload', (e) => {
			if (window.__armGuard !== false) { e.preventDefault(); e.returnValue = ''; }
		});
		</script>
		</body></html>
		"""
		private nonisolated static let cleanHTML = "<!doctype html><html><body><h1>Clean Page</h1></body></html>"

		private func activatePage(_ webView: MosaicWebView) async {
			await clickWebView(webView, at: NSPoint(x: 60, y: 40))
			_ = await eventually(timeout: .seconds(1)) { (try? await webView.js("window.__clicked === true")) as Bool? == true }
		}

		private func loadAndActivate(_ webView: MosaicWebView, html: String, url: String = "https://draft.example.com/edit") async throws {
			if webView.frame.isEmpty {
				webView.frame = CGRect(x: 0, y: 0, width: 480, height: 320)
			}
			webView.loadHTMLString(html, baseURL: URL(string: url))
			await webView.waitUntilLoaded(timeout: .seconds(5))
			await activatePage(webView)
		}

		private func startArmedServer() async throws -> LoopbackHTTPServer {
			try await LoopbackHTTPServer.start { req in
				LoopbackHTTPServer.response(body: req.path.hasPrefix("/armed") ? Self.armedHTML : Self.cleanHTML)
			}
		}

		@Test func `beforeunload Stay and Leave control navigation and goBack while preserving history state`() async throws {
			let server = try await startArmedServer()
			defer { server.stop() }

			try await withWebView(mounted: true) { webView, delegate, _ in
				let probe = PromptProbe()
				delegate.beforeUnloadPrompter = probe.makePrompter()

				let (armed1, armed2, clean) = (server.url("/armed"), server.url("/armed2"), server.url("/clean"))
				webView.load(URLRequest(url: armed1))
				await webView.waitUntilLoaded(timeout: .seconds(5))
				await activatePage(webView)
				#expect(webView.hasCommittedNavigation)
				_ = try? await webView.evaluateJavaScript("history.replaceState = () => { window.__patchedCalled = true; };")

				probe.allow = false
				webView.load(URLRequest(url: clean))
				#expect(await eventually { probe.count == 1 && !webView.isLoading && webView.url == armed1 })
				#expect(probe.hosts == ["127.0.0.1"])
				#expect((try? await webView.js("history.state?.draft")) as Int? == 42)
				#expect((try? await webView.js("window.__patchedCalled === undefined")) as Bool? == true)

				probe.allow = true
				webView.load(URLRequest(url: armed2))
				await webView.waitUntilLoaded(timeout: .seconds(5))
				#expect(webView.url == armed2)
				await activatePage(webView)

				probe.allow = false
				webView.goBack()
				#expect(await eventually { probe.count == 3 && !webView.isLoading && webView.url == armed2 })
			}
		}

		@Test(arguments: [0, 150])
		func `beforeunload controls host close across live, suspended, hibernation capture, and clean pages`(delayMS: Int) async throws {
			let server = try await startArmedServer()
			defer { server.stop() }

			try await withWebView(mounted: true) { webView, delegate, _ in
				var closeRequested = false
				delegate.onCloseRequested = { closeRequested = true }
				let probe = PromptProbe()
				delegate.beforeUnloadPrompter = probe.makePrompter()

				webView.load(URLRequest(url: server.url("/armed")))
				await webView.waitUntilLoaded(timeout: .seconds(5))
				await activatePage(webView)
				// The longer delay exceeds the WebKit close timeout.
				_ = try await webView.evaluateJavaScript("""
				addEventListener('beforeunload', () => {
					const end = performance.now() + \(delayMS);
					while (performance.now() < end) {}
				});
				""")

				#expect(await delegate.confirmBeforeUnload(interactive: false) == false)
				#expect(probe.isEmpty)
				#expect(await delegate.confirmBeforeUnload() == false)
				#expect(probe.count == 1 && !webView.isClosedPage && !closeRequested)

				#expect(await webView.suspendPage())
				#expect(webView.tryClosePage() == .suspended)
				#expect(await delegate.confirmBeforeUnload() == false)
				#expect(probe.count == 2 && !closeRequested)

				probe.allow = true
				#expect(await delegate.confirmBeforeUnload() == true)
				#expect(probe.count == 3 && !closeRequested)
				let captured = await webView.captureHibernationData()
				#expect(captured.interactionState != nil && captured.sessionStorage != nil)

				webView.load(URLRequest(url: server.url("/clean")))
				await webView.waitUntilLoaded(timeout: .seconds(5))
				let promptsBeforeClean = probe.count
				#expect(await delegate.confirmBeforeUnload() == true)
				#expect(probe.count == promptsBeforeClean && !closeRequested)
			}
		}

		@Test func `Script window.close invokes onCloseRequested when no unload probe is active`() async throws {
			try await withWebView { webView, delegate, _ in
				var closeRequested = false
				delegate.onCloseRequested = { closeRequested = true }
				webView.loadHTMLString(Self.cleanHTML, baseURL: URL(string: "https://close.example.com/"))
				await webView.waitUntilLoaded(timeout: .seconds(5))
				_ = try? await webView.evaluateJavaScript("window.close()")
				#expect(await eventually { closeRequested })
			}
		}

		@Test func `Agent tabs suppress beforeunload on navigation and close`() async throws {
			let store = BrowserStore()
			let runtime = MosaicEngineRuntime()
			let tab = try #require(store.openTab(url: URL(string: "https://draft.example.com/edit")!, kind: .agent, select: false))
			let webView = runtime.makeWebView(profileID: tab.profileID, isPrivate: false)
			let session = WebTabSession(tabID: tab.id, profileID: tab.profileID, isPrivate: false, webView: webView, store: store, runtime: runtime, host: nil)
			defer { session.tearDown() }

			let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
			win.contentView = webView
			defer { win.orderOut(nil) }

			let probe = PromptProbe()
			session.beforeUnloadPrompter = probe.makePrompter()
			try await loadAndActivate(webView, html: Self.armedHTML)

			#expect(session.suppressesBeforeUnload)
			#expect(await session.confirmBeforeUnload() == true)
			webView.loadHTMLString(Self.cleanHTML, baseURL: URL(string: "https://next.example.com/"))
			await webView.waitUntilLoaded(timeout: .seconds(5))
			#expect(webView.url?.host == "next.example.com" && probe.isEmpty)
		}

		@Test func `Hibernation and auto-archive silently protect beforeunload tabs and keep suspended tabs suspended`() async throws {
			let currentDate = OSAllocatedUnfairLock(initialState: testBaseDate)
			try await withTempDirectory("mosaic-bu-hib") { tempDir in
				try await withDependencies {
					$0.date = .init { currentDate.withLock { $0 } }
				} operation: {
					let store = BrowserStore()
					let profileID = try #require(store.activeProfile?.id)
					store.updateProfile(profileID, autoArchiveHours: 12)
					let pool = WebTabPool(store: store, runtime: MosaicEngineRuntime(), persistence: TabStatePersistence(directoryURL: tempDir))
					let lifecycle = TabLifecycleManager(pool: pool)

					let protectedTab = try #require(store.openTab(url: URL(string: "https://draft.example.com/edit")!, kind: .today, select: false))
					let normalTab = try #require(store.openTab(url: URL(string: "https://clean.example.com/")!, kind: .today, select: false))
					let protectedSession = pool.ensureSession(tabID: protectedTab.id, profileID: profileID, url: nil, restoreFromDisk: false)
					let normalSession = pool.ensureSession(tabID: normalTab.id, profileID: profileID, url: nil, restoreFromDisk: false)
					defer { pool.closeTab(protectedTab.id); pool.closeTab(normalTab.id) }

					let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
					win.contentView = protectedSession.webView
					defer { win.orderOut(nil) }

					let probe = PromptProbe()
					protectedSession.beforeUnloadPrompter = probe.makePrompter()
					try await loadAndActivate(protectedSession.webView, html: Self.armedHTML)

					win.contentView = normalSession.webView
					normalSession.webView.loadHTMLString(Self.cleanHTML, baseURL: URL(string: "https://clean.example.com/"))
					await normalSession.webView.waitUntilLoaded(timeout: .seconds(5))

					pool.markWarm(protectedTab.id)
					#expect(await pool.suspendTab(protectedTab.id))
					#expect(await pool.hibernateTab(protectedTab.id, captureSnapshot: false, checkBeforeUnload: true) == false)
					#expect(probe.isEmpty && protectedSession.isHibernationProtected)
					#expect(pool.session(for: protectedTab.id) === protectedSession && protectedSession.webView.tryClosePage() == .suspended)

					currentDate.withLock { $0 = testBaseDate.addingTimeInterval(24 * 3600) }
					await lifecycle.runAutoArchiveNow()
					#expect(probe.isEmpty && store.tabs[id: protectedTab.id] != nil && store.tabs[id: normalTab.id] == nil)

					_ = pool.ensureSession(tabID: protectedTab.id, profileID: profileID, url: nil)
					await protectedSession.activationTask?.value
					#expect(!protectedSession.isHibernationProtected)
					_ = try? await protectedSession.webView.evaluateJavaScript("window.__armGuard = false")
					#expect(await pool.hibernateTab(protectedTab.id, captureSnapshot: false, checkBeforeUnload: true) == true)
					#expect(pool.session(for: protectedTab.id) == nil)
				}
			}
		}

		@Test func `Pinned Cmd+W prompts beforeunload and sleeps on Leave`() async throws {
			let store = BrowserStore()
			try await withMainWindow(store: store) { controller, pool, _ in
				let pinned = try #require(store.openTab(url: URL(string: "https://pinned.example.com/")!, kind: .pinned, select: true))
				let pinnedSession = controller.ensureTabSession(for: pinned, restoreFromDisk: false)
				controller.focusTabForDialog(pinned.id)
				let probe = PromptProbe()
				pinnedSession.beforeUnloadPrompter = probe.makePrompter()
				try await loadAndActivate(pinnedSession.webView, html: Self.armedHTML, url: "https://pinned.example.com/draft")

				controller.closeTab(pinned.id, forceDelete: false)
				#expect(await eventually { probe.count == 1 })
				#expect(pool.session(for: pinned.id) != nil && store.tabs[id: pinned.id] != nil)

				probe.allow = true
				controller.closeTab(pinned.id, forceDelete: false)
				#expect(await eventually { pool.session(for: pinned.id) == nil })
				#expect(probe.count == 2 && store.tabs[id: pinned.id] != nil && store.runtimeState(for: pinned.id).sleepState == .hibernated)
			}
		}

		@Test func `Per-tab Peek stays parked across tab switches and prompts on dismiss or owning-tab close`() async throws {
			let store = BrowserStore()
			try await withMainWindow(store: store) { controller, _, _ in
				let tabA = try #require(store.openTab(url: URL(string: "https://a.example.com/")!, kind: .today, select: true))
				let tabB = try #require(store.openTab(url: URL(string: "https://b.example.com/")!, kind: .today, select: false))

				controller.presentPeek(url: URL(string: "https://draft.example.com/edit")!, profileID: tabA.profileID, sourceTabID: tabA.id)
				#expect(controller.hasOpenPeek(for: tabA.id) && controller.sidebarController.peekIndicators[tabA.id] != nil)
				let peekWebView = try #require(controller.activeTargetWebView)
				let peekDelegate = try #require(peekWebView.uiDelegate as? MosaicWebViewDelegate)

				let peekProbe = PromptProbe()
				peekDelegate.beforeUnloadPrompter = peekProbe.makePrompter()
				try await loadAndActivate(peekWebView, html: Self.armedHTML)

				store.selectTab(tabB.id)
				#expect(await eventually { controller.activeTargetWebView !== peekWebView })
				#expect(controller.hasOpenPeek(for: tabA.id) && controller.sidebarController.peekIndicators[tabA.id] != nil)

				controller.closeTab(tabA.id, forceDelete: false)
				#expect(await eventually { peekProbe.count == 1 })
				#expect(store.tabs[id: tabA.id] != nil && store.activeTabID == tabA.id && controller.activeTargetWebView === peekWebView)

				controller.handleMainAction(.closeTab)
				#expect(await eventually { peekProbe.count == 2 })
				#expect(controller.hasOpenPeek(for: tabA.id))

				peekProbe.allow = true
				controller.handleMainAction(.closeTab)
				#expect(await eventually { !controller.hasOpenPeek(for: tabA.id) })
				#expect(controller.sidebarController.peekIndicators[tabA.id] == nil)
			}
		}

		@Test func `Popup window honors beforeunload on windowShouldClose`() async throws {
			let runtime = MosaicEngineRuntime()
			let profileID = UUID()
			let popup = try PopupWindowController(
				profileID: profileID, isPrivate: true, initialURL: #require(URL(string: "https://draft.example.com/edit")),
				configuration: runtime.makeConfiguration(profileID: profileID, isPrivate: true),
				features: WKWindowFeatures(), palette: .default, parentWindow: nil, runtime: runtime
			)
			let window = try #require(popup.window)
			hideTestWindow(window)
			defer {
				if window.isVisible {
					popup.close()
				}
			}

			let probe = PromptProbe()
			popup.webDelegate.beforeUnloadPrompter = probe.makePrompter()
			try await loadAndActivate(popup.webView, html: Self.armedHTML)

			#expect(popup.windowShouldClose(window) == false)
			#expect(await eventually { probe.count == 1 && !popup.isConfirmingClose })
			#expect(window.isVisible)

			probe.allow = true
			#expect(popup.windowShouldClose(window) == false)
			#expect(await eventually { !window.isVisible })
			#expect(probe.count == 2)
		}
	}
}
