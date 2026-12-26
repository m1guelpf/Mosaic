import AppKit
import WebKit
import Testing
@testable import Mosaic

extension CoreSuite {
	@Suite("Fullscreen Activation")
	@MainActor
	struct FullscreenActivationTests {
		private final class StubWindow: NSWindow {
			var stubVisible = true
			var stubCanBecomeKey = true
			override var isVisible: Bool { stubVisible }
			override var canBecomeKey: Bool { stubCanBecomeKey }
		}

		private func activationEvent(windowNumber: Int = 0, flags: Int = 0x10) throws -> NSEvent {
			try #require(NSEvent.otherEvent(
				with: .appKitDefined,
				location: .zero,
				modifierFlags: [],
				timestamp: 0,
				windowNumber: windowNumber,
				context: nil,
				subtype: NSEvent.EventSubtype.applicationActivated.rawValue,
				data1: 0,
				data2: flags
			))
		}

		@Test func `App-switch activation detection distinguishes Cmd+Tab from clicks, AppleEvents, and modals`() throws {
			let cmdTab = try activationEvent()
			#expect(MosaicAppDelegate.isAppSwitchActivation(event: cmdTab, pressedMouseButtons: 0))

			// Clicking a specific window sets windowNumber; mouse-down or held button also blocks restore.
			#expect(!MosaicAppDelegate.isAppSwitchActivation(event: try activationEvent(windowNumber: 42), pressedMouseButtons: 0))
			#expect(!MosaicAppDelegate.isAppSwitchActivation(event: cmdTab, pressedMouseButtons: 1))
			#expect(!MosaicAppDelegate.isAppSwitchActivation(event: cmdTab, pressedMouseButtons: 0, hasPendingMouseDown: true))

			// External URL / Dock reopen (0x400), Mission Control suppress-recent (0x800), and modals block restore.
			#expect(!MosaicAppDelegate.isAppSwitchActivation(event: try activationEvent(flags: 0x410), pressedMouseButtons: 0))
			#expect(!MosaicAppDelegate.isAppSwitchActivation(event: try activationEvent(flags: 0x810), pressedMouseButtons: 0))
			#expect(!MosaicAppDelegate.isAppSwitchActivation(event: cmdTab, pressedMouseButtons: 0, hasModalWindow: true))

			// Non-activation events (including mouse events whose .subtype would otherwise throw) return false safely.
			let click = try #require(NSEvent.mouseEvent(
				with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
				windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
			))
			#expect(!MosaicAppDelegate.isAppSwitchActivation(event: click, pressedMouseButtons: 0))
			#expect(!MosaicAppDelegate.isAppSwitchActivation(event: nil, pressedMouseButtons: 0))
		}

		@Test func `Active fullscreen window resolution checks visibility, style mask, child parent, and hosted WKWebView state`() {
			let rect = NSRect(x: -10000, y: -10000, width: 320, height: 240)
			let fsWindow = StubWindow(contentRect: rect, styleMask: [.titled, .fullScreen], backing: .buffered, defer: false)
			let regularWindow = StubWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
			let childWindow = StubWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
			for win in [fsWindow, regularWindow, childWindow] {
				win.isReleasedWhenClosed = false
			}

			#expect(MosaicAppDelegate.activeFullscreenWindow(from: fsWindow) === fsWindow)
			#expect(MosaicAppDelegate.activeFullscreenWindow(from: regularWindow) == nil)
			#expect(MosaicAppDelegate.activeFullscreenWindow(from: nil) == nil)

			// Hidden or non-keyable fullscreen windows are ineligible.
			fsWindow.stubVisible = false
			#expect(MosaicAppDelegate.activeFullscreenWindow(from: fsWindow) == nil)
			fsWindow.stubVisible = true
			fsWindow.stubCanBecomeKey = false
			#expect(MosaicAppDelegate.activeFullscreenWindow(from: fsWindow) == nil)
			fsWindow.stubCanBecomeKey = true

			// Child window attached to a fullscreen window resolves to its fullscreen parent.
			fsWindow.addChildWindow(childWindow, ordered: .above)
			defer { fsWindow.removeChildWindow(childWindow) }
			#expect(MosaicAppDelegate.activeFullscreenWindow(from: childWindow) === fsWindow)

			// A non-MosaicWindow hosting a WKWebView not in element fullscreen (e.g. WebCoreFullScreenWindow exiting) is rejected.
			let config = WKWebViewConfiguration()
			config.websiteDataStore = .nonPersistent()
			let webView = WKWebView(frame: rect, configuration: config)
			let wrapper = NSView(frame: rect)
			wrapper.addSubview(webView)
			fsWindow.contentView = wrapper
			#expect(!MosaicAppDelegate.isActiveFullscreenWindow(fsWindow))
		}
	}
}
