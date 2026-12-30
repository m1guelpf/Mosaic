import AppKit
import WebKit
import Testing
import WebKitSPI
import Foundation
@testable import Mosaic

extension LiveSuite {
	@Suite("Keyboard Shortcuts", .serialized)
	@MainActor
	struct KeyboardShortcutEngineTests {
		private static let preventAllHTML = """
		<!doctype html><html><body><script>
		window.__keys = [];
		window.__prevent = true;
		window.addEventListener('keydown', (e) => {
			window.__keys.push({ key: e.key, meta: e.metaKey, shift: e.shiftKey, alt: e.altKey, ctrl: e.ctrlKey });
			if (window.__prevent) e.preventDefault();
		});
		</script></body></html>
		"""

		private func keyEvent(
			_ key: String,
			modifiers: NSEvent.ModifierFlags = [.command],
			keyCode: UInt16 = 0,
			windowNumber: Int = 0
		) throws -> NSEvent {
			try #require(NSEvent.keyEvent(
				with: .keyDown,
				location: .zero,
				modifierFlags: modifiers,
				timestamp: ProcessInfo.processInfo.systemUptime,
				windowNumber: windowNumber,
				context: nil,
				characters: key,
				charactersIgnoringModifiers: key,
				isARepeat: false,
				keyCode: keyCode
			))
		}

		private func withInstalledMenu<T>(
			for controller: MainWindowController,
			_ body: @MainActor (MainMenuController) async throws -> T
		) async throws -> T {
			let previousMainMenu = NSApp.mainMenu
			let menuController = MainMenuController { _ in
				MainMenuContext(
					hasOpenTab: controller.hasOpenTab,
					hasOpenPage: controller.activeTargetWebView != nil,
					activePageURL: controller.activePageURL,
					spaces: controller.isPrivate ? [] : controller.store.spaces.elements,
					activeSpaceID: controller.store.activeSpaceID,
					isPrivate: controller.isPrivate
				)
			}
			menuController.refreshAll()
			NSApp.mainMenu = menuController.mainMenu
			defer { NSApp.mainMenu = previousMainMenu }
			return try await body(menuController)
		}

		@Test func `Browser-reserved shortcuts bypass preventDefault pages while page-overridable and unvalidated shortcuts reach the page`() async throws {
			let store = BrowserStore()
			let space1 = try #require(store.activeSpace)
			try await withMainWindow(store: store) { controller, _, window in
				try await withInstalledMenu(for: controller) { _ in
					let pageURL = try #require(URL(string: "https://example.com/shortcuts"))
					let opened = try #require(controller.openTab(url: URL(string: "about:blank")!, select: true))
					let webView = opened.session.webView
					await webView.waitUntilLoaded()
					try await webView.loadHTMLAndWait(Self.preventAllHTML, baseURL: pageURL)
					#expect(window.makeFirstResponder(webView))

					// Browser-reserved shortcuts bypass WKWebView immediately (including Caps Lock and Cmd+=).
					let reservedEvents = [
						try keyEvent("C", modifiers: [.command, .shift], keyCode: 8),
						try keyEvent("C", modifiers: [.command, .shift, .capsLock], keyCode: 8),
						try keyEvent("t", modifiers: [.command], keyCode: 17),
						try keyEvent("w", modifiers: [.command], keyCode: 13),
						try keyEvent("l", modifiers: [.command], keyCode: 37),
						try keyEvent("r", modifiers: [.command], keyCode: 15),
						try keyEvent("=", modifiers: [.command], keyCode: 24),
					]
					for ev in reservedEvents {
						#expect(!webView.performKeyEquivalent(with: ev))
					}
					let afterReserved: String? = try await webView.js("JSON.stringify(window.__keys)")
					#expect(afterReserved == "[]")

					// Reserved window shortcut (Cmd+Shift+R) executes via MosaicWindow even on a preventDefault page.
					let cmdShiftR = try keyEvent("R", modifiers: [.command, .shift], keyCode: 15)
					#expect(window.performKeyEquivalent(with: cmdShiftR))
					await webView.waitUntilLoaded()
					try await webView.loadHTMLAndWait(Self.preventAllHTML, baseURL: pageURL)
					#expect(window.makeFirstResponder(webView))

					// Conditional browser-reserved shortcuts only bypass when validated.
					let cmdBack = try keyEvent("[", modifiers: [.command], keyCode: 33)
					#expect(!webView.canGoBack)
					#expect(webView.performKeyEquivalent(with: cmdBack))
					await webView.waitForPendingKeyEvents()
					let afterBack: String? = try await webView.js("JSON.stringify(window.__keys.map(k => k.key))")
					#expect(afterBack == #"["["]"#)

					let cmdResetZoom = try keyEvent("0", modifiers: [.command], keyCode: 29)
					#expect(webView.performKeyEquivalent(with: cmdResetZoom))
					webView.pageZoom = 1.25
					#expect(!webView.performKeyEquivalent(with: cmdResetZoom))
					webView.pageZoom = 1.0

					let cmdOptRight = try keyEvent(
						String(NSEvent.SpecialKey.rightArrow.unicodeScalar),
						modifiers: [.command, .option, .numericPad, .function],
						keyCode: 124
					)
					#expect(webView.performKeyEquivalent(with: cmdOptRight))
					_ = try #require(store.createSpace(name: "Work"))
					store.selectSpace(space1.id)
					#expect(await eventually { webView.superview === controller.webHost })
					#expect(window.makeFirstResponder(webView))
					#expect(!webView.performKeyEquivalent(with: cmdOptRight))

					// Cmd+O passes to regular web pages, but bypasses WKWebView when Peek is active.
					let cmdO = try keyEvent("o", modifiers: [.command], keyCode: 31)
					#expect(webView.performKeyEquivalent(with: cmdO))
					await webView.waitForPendingKeyEvents()

					// Page-overridable shortcuts (Cmd+K, Cmd+F, Cmd+S) are still delivered to the page.
					_ = try await webView.js("window.__keys = []") as Any?
					let cmdK = try keyEvent("k", modifiers: [.command], keyCode: 40, windowNumber: window.windowNumber)
					let cmdF = try keyEvent("f", modifiers: [.command], keyCode: 3, windowNumber: window.windowNumber)
					let cmdS = try keyEvent("s", modifiers: [.command], keyCode: 1, windowNumber: window.windowNumber)
					for ev in [cmdK, cmdF, cmdS] {
						#expect(window.performKeyEquivalent(with: ev))
					}
					await webView.waitForPendingKeyEvents()
					let delivered: String? = try await webView.js("JSON.stringify(window.__keys.map(k => k.key))")
					#expect(delivered == #"["k","f","s"]"#)
					#expect(!controller.isCommandPaletteVisible)

					// When the page does not call preventDefault(), WebKit re-dispatches Cmd+K to MosaicWindow.
					window.makeKey()
					_ = try await webView.js("window.__prevent = false") as Any?
					let fallbackCmdK = try keyEvent("k", modifiers: [.command], keyCode: 40, windowNumber: window.windowNumber)
					#expect(window.performKeyEquivalent(with: fallbackCmdK))
					#expect(await eventually { controller.isCommandPaletteVisible })
					controller.dismissCommandPalette(restoreFocus: true)

					// When Peek is presented, Cmd+O validates and bypasses WKWebView.
					controller.presentPeek(url: URL(string: "about:blank")!, profileID: opened.tab.profileID, sourceTabID: opened.tab.id)
					let peekWebView = try #require(controller.activeTargetWebView)
					#expect(peekWebView !== webView)
					#expect(await eventually { window.firstResponder === peekWebView })
					#expect(!peekWebView.performKeyEquivalent(with: cmdO))
				}
			}
		}

		@Test func `Ctrl+1..9 switches spaces on preventDefault pages and passes through when out of range or private`() async throws {
			let store = BrowserStore()
			let space1 = try #require(store.activeSpace)
			let space2 = try #require(store.createSpace(name: "Second"))
			store.selectSpace(space1.id)

			try await withMainWindow(store: store) { controller, _, window in
				try await withInstalledMenu(for: controller) { _ in
					let pageURL = try #require(URL(string: "https://example.com/spaces"))
					let opened = try #require(controller.openTab(url: URL(string: "about:blank")!, select: true))
					let webView = opened.session.webView
					await webView.waitUntilLoaded()
					try await webView.loadHTMLAndWait(Self.preventAllHTML, baseURL: pageURL)
					#expect(window.makeFirstResponder(webView))

					// Out-of-range Ctrl+5 (only 2 spaces) passes through to the page.
					let ctrl5 = try keyEvent("5", modifiers: [.control], keyCode: 23)
					webView.keyDown(with: ctrl5)
					await webView.waitForPendingKeyEvents()
					#expect(store.activeSpaceID == space1.id)
					let afterCtrl5: String? = try await webView.js("JSON.stringify(window.__keys.map(k => k.key))")
					#expect(afterCtrl5 == #"["5"]"#)

					// Valid Ctrl+2 switches to Space 2 without delivering the key to the page.
					_ = try await webView.js("window.__keys = []") as Any?
					let ctrl2 = try keyEvent("2", modifiers: [.control], keyCode: 19)
					webView.keyDown(with: ctrl2)
					#expect(await eventually { store.activeSpaceID == space2.id })
					let afterCtrl2: String? = try await webView.js("JSON.stringify(window.__keys)")
					#expect(afterCtrl2 == "[]")
				}
			}

			// In Private windows, Ctrl+1 is not in the Spaces menu and passes through to the page.
			let privateStore = BrowserStore.makePrivate()
			try await withMainWindow(store: privateStore) { controller, _, window in
				try await withInstalledMenu(for: controller) { _ in
					let pageURL = try #require(URL(string: "https://example.com/private"))
					let opened = try #require(controller.openTab(url: URL(string: "about:blank")!, select: true))
					let webView = opened.session.webView
					await webView.waitUntilLoaded()
					try await webView.loadHTMLAndWait(Self.preventAllHTML, baseURL: pageURL)
					#expect(window.makeFirstResponder(webView))

					let ctrl1 = try keyEvent("1", modifiers: [.control], keyCode: 18)
					webView.keyDown(with: ctrl1)
					await webView.waitForPendingKeyEvents()
					let afterCtrl1: String? = try await webView.js("JSON.stringify(window.__keys.map(k => k.key))")
					#expect(afterCtrl1 == #"["1"]"#)
				}
			}
		}

		@Test func `Suspended and unresponsive web views bypass WebContent for all shortcuts`() async throws {
			let store = BrowserStore()
			try await withMainWindow(store: store) { controller, _, window in
				try await withInstalledMenu(for: controller) { _ in
					let pageURL = try #require(URL(string: "https://example.com/unresponsive"))
					let opened = try #require(controller.openTab(url: URL(string: "about:blank")!, select: true))
					let webView = opened.session.webView
					await webView.waitUntilLoaded()
					try await webView.loadHTMLAndWait(Self.preventAllHTML, baseURL: pageURL)
					#expect(window.makeFirstResponder(webView))

					let cmdK = try keyEvent("k", modifiers: [.command], keyCode: 40)
					let cmdF = try keyEvent("f", modifiers: [.command], keyCode: 3)
					#expect(webView.performKeyEquivalent(with: cmdF))

					// Unresponsive process: page-overridable shortcuts bypass WKWebView immediately.
					opened.session._webViewWebProcessDidBecomeUnresponsive(webView)
					#expect(!webView.performKeyEquivalent(with: cmdF))
					#expect(window.performKeyEquivalent(with: cmdK))
					#expect(controller.isCommandPaletteVisible)
					controller.dismissCommandPalette(restoreFocus: true)

					opened.session._webViewWebProcessDidBecomeResponsive(webView)
					#expect(webView.performKeyEquivalent(with: cmdF))
					await webView.waitForPendingKeyEvents()

					// Suspended page: page-overridable shortcuts also bypass WKWebView immediately.
					#expect(await webView.suspendPage())
					#expect(window.makeFirstResponder(webView))
					#expect(webView.isSuspendedPage)
					#expect(!webView.performKeyEquivalent(with: cmdF))
					#expect(window.performKeyEquivalent(with: cmdK))
					#expect(controller.isCommandPaletteVisible)
					#expect(await webView.resumePage())
				}
			}
		}

		@Test func `Non-web focus excludes MosaicWebView bypass and Command Palette Cmd+W works with Caps Lock`() async throws {
			let store = BrowserStore()
			try await withMainWindow(store: store) { controller, _, window in
				try await withInstalledMenu(for: controller) { _ in
					let opened = try #require(controller.openTab(url: URL(string: "about:blank")!, select: true))
					let webView = opened.session.webView
					await webView.waitUntilLoaded()
					#expect(window.makeFirstResponder(webView))

					let cmdWCaps = try keyEvent("W", modifiers: [.command, .capsLock], keyCode: 13)

					// Command palette focused -> Cmd+W with Caps Lock dismisses the palette without closing the tab.
					controller.presentCommandPalette(mode: .command)
					#expect(controller.isCommandPaletteVisible)
					#expect(window.firstResponder !== webView)
					#expect(window.performKeyEquivalent(with: cmdWCaps))
					#expect(!controller.isCommandPaletteVisible)
					#expect(store.tabs[id: opened.tab.id] != nil)
				}
			}
		}
	}
}
