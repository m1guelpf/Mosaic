import AppKit
import SwiftUI
import Testing
@testable import Mosaic

extension CoreSuite {
	@Suite("Keyboard Shortcuts")
	@MainActor
	struct KeyboardShortcutTests {
		private func keyEvent(
			_ key: String,
			characters: String? = nil,
			modifiers: NSEvent.ModifierFlags = [.command],
			keyCode: UInt16 = 0
		) throws -> NSEvent {
			try #require(NSEvent.keyEvent(
				with: .keyDown,
				location: .zero,
				modifierFlags: modifiers,
				timestamp: 0,
				windowNumber: 0,
				context: nil,
				characters: characters ?? key,
				charactersIgnoringModifiers: key,
				isARepeat: false,
				keyCode: keyCode
			))
		}

		private func resolveItem(for event: NSEvent, in menu: NSMenu) -> NSMenuItem? {
			CommandRegistry.windowShortcut(for: event)?.probeItem() ?? menu.matchingKeyEquivalentItem(for: event)
		}

		@Test func `Menu bar and window shortcuts classify browser-reserved vs page-overridable actions and track dynamic menu state`() throws {
			@MainActor final class MenuState {
				var hasOpenTab = true
				var isPrivate = false
			}
			let profileID = UUID()
			let space1 = Space(id: UUID(), profileID: profileID, name: "Personal")
			let space2 = Space(id: UUID(), profileID: profileID, name: "Work")
			let state = MenuState()
			let menuController = MainMenuController { _ in
				MainMenuContext(
					hasOpenTab: state.hasOpenTab,
					hasOpenPage: true,
					activePageURL: URL(string: "https://example.com"),
					spaces: state.isPrivate ? [] : [space1, space2],
					activeSpaceID: space1.id,
					isPrivate: state.isPrivate
				)
			}
			menuController.refreshAll()
			let menu = menuController.mainMenu

			let left = String(NSEvent.SpecialKey.leftArrow.unicodeScalar)
			let right = String(NSEvent.SpecialKey.rightArrow.unicodeScalar)
			let up = String(NSEvent.SpecialKey.upArrow.unicodeScalar)
			let down = String(NSEvent.SpecialKey.downArrow.unicodeScalar)

			let reserved: [(String, NSEvent.ModifierFlags)] = [
				(",", [.command]),
				("h", [.command]),
				("h", [.command, .option]),
				("q", [.command]),
				("f", [.command, .control]),
				("m", [.command]),
				("t", [.command]),
				("N", [.command, .shift]),
				("n", [.command, .option]),
				("T", [.command, .shift]),
				("l", [.command]),
				("w", [.command]),
				("W", [.command, .shift]),
				("J", [.command, .shift]),
				("o", [.command]),
				("m", [.command, .option]),
				("s", [.command, .option]),
				("C", [.command, .shift]),
				(".", [.command]),
				("r", [.command]),
				("R", [.command, .shift]),
				("0", [.command]),
				("=", [.command]),
				("+", [.command]),
				("+", [.command, .shift]),
				("-", [.command]),
				("u", [.command, .option]),
				("i", [.command, .option]),
				("c", [.command, .option]),
				("j", [.command, .option]),
				("[", [.command]),
				("]", [.command]),
				(right, [.command, .option]),
				(left, [.command, .option]),
				(down, [.command, .option]),
				(up, [.command, .option]),
				("1", [.control]),
				("2", [.control]),
			]
			for (key, mods) in reserved {
				let item = try #require(resolveItem(for: try keyEvent(key, modifiers: mods), in: menu), "Expected match for \(key)")
				#expect(!item.yieldsToWebPage, "Expected browser-reserved for \(key)")
			}

			let pageOverridable: [(String, NSEvent.ModifierFlags)] = [
				("z", [.command]),
				("Z", [.command, .shift]),
				("x", [.command]),
				("c", [.command]),
				("v", [.command]),
				("V", [.command, .shift]),
				("a", [.command]),
				("k", [.command]),
				("f", [.command]),
				("g", [.command]),
				("G", [.command, .shift]),
				("s", [.command]),
				("S", [.command, .shift]),
				("p", [.command]),
				("P", [.command, .shift]),
				("d", [.command]),
				("K", [.command, .shift]),
				("y", [.command]),
			]
			for (key, mods) in pageOverridable {
				let item = try #require(resolveItem(for: try keyEvent(key, modifiers: mods), in: menu), "Expected match for \(key)")
				#expect(item.yieldsToWebPage, "Expected page-overridable for \(key)")
			}

			let unbound: [(String, NSEvent.ModifierFlags)] = [
				("b", [.command]),
				("i", [.command]),
				("u", [.command]),
				("a", [.control]),
				("e", [.control]),
				("5", [.control]),
				("a", []),
				("A", [.shift]),
			]
			for (key, mods) in unbound {
				#expect(resolveItem(for: try keyEvent(key, modifiers: mods), in: menu) == nil, "Expected unbound for \(key)")
			}

			// Dynamic File menu close items: when no tab is open, Cmd+W closes the window and Cmd+Shift+W is unbound.
			state.hasOpenTab = false
			let closeWinItem = try #require(menu.matchingKeyEquivalentItem(for: try keyEvent("w", modifiers: [.command])))
			#expect(closeWinItem.action == #selector(NSWindow.performClose(_:)))
			#expect(menu.matchingKeyEquivalentItem(for: try keyEvent("W", modifiers: [.command, .shift])) == nil)

			// Dynamic Spaces menu: private windows expose no Ctrl+1..9 space shortcuts.
			state.isPrivate = true
			#expect(menu.matchingKeyEquivalentItem(for: try keyEvent("1", modifiers: [.control])) == nil)

			let click = try #require(NSEvent.mouseEvent(
				with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
				windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
			))
			#expect(click.shortcutKey == nil)
			#expect(menu.matchingKeyEquivalentItem(for: click) == nil)
		}

		@Test func `Shortcut matching ignores Caps Lock, NumericPad, Function modifiers and handles non-Latin Command fallbacks`() throws {
			let space1 = Space(id: UUID(), profileID: UUID(), name: "One")
			let space2 = Space(id: UUID(), profileID: UUID(), name: "Two")
			let menuController = MainMenuController { _ in
				MainMenuContext(hasOpenTab: true, hasOpenPage: true, spaces: [space1, space2], activeSpaceID: space1.id)
			}
			let menu = menuController.mainMenu

			let capsK = try keyEvent("K", modifiers: [.command, .capsLock])
			#expect(CommandRegistry.windowShortcut(for: capsK)?.id == CommandRegistry.commandPalette.id)

			let capsHardReload = try keyEvent("R", modifiers: [.command, .shift, .capsLock])
			#expect(CommandRegistry.windowShortcut(for: capsHardReload)?.id == "hardReloadPage")

			let capsCopyURL = try keyEvent("C", modifiers: [.command, .shift, .capsLock])
			let copyItem = try #require(menu.matchingKeyEquivalentItem(for: capsCopyURL))
			#expect(PageAction(sender: copyItem) == .copyURL && !copyItem.yieldsToWebPage)

			let arrowMods: NSEvent.ModifierFlags = [.command, .option, .numericPad, .function]
			let nextSpace = try keyEvent(String(NSEvent.SpecialKey.rightArrow.unicodeScalar), modifiers: arrowMods)
			let nextSpaceItem = try #require(menu.matchingKeyEquivalentItem(for: nextSpace))
			#expect(MainAction(sender: nextSpaceItem) == .nextSpace)

			let ctrl2Caps = try keyEvent("2", modifiers: [.control, .capsLock])
			let spaceItem = try #require(menu.matchingKeyEquivalentItem(for: ctrl2Caps))
			#expect(spaceItem.action == #selector(MainWindowController.selectSpaceByTag(_:)) && spaceItem.tag == 1)

			// Cyrillic 'с' (U+0441) with Command+Shift falls back to ASCII `characters` ("C").
			let cyrillicCopyURL = try keyEvent("С", characters: "C", modifiers: [.command, .shift])
			#expect(cyrillicCopyURL.shortcutKey == "c")
			#expect(PageAction(sender: menu.matchingKeyEquivalentItem(for: cyrillicCopyURL)) == .copyURL)

			// FloatingGlassPanel Cmd+W dismissal ignores Caps Lock.
			let panel = FloatingGlassPanel(body: EmptyView())
			var dismissed = false
			panel.onKeyCommand = { selector, _ in
				if selector == #selector(NSResponder.cancelOperation(_:)) {
					dismissed = true
					return true
				}
				return false
			}
			#expect(panel.performKeyEquivalent(with: try keyEvent("W", modifiers: [.command, .capsLock])))
			#expect(dismissed)
		}

		@Test func `MosaicWindow dispatches validated window shortcuts with Caps Lock and respects responder validation`() throws {
			final class StubController: NSWindowController, NSMenuItemValidation {
				var invokedMain: [MainAction] = []
				var invokedPage: [PageAction] = []
				var allowExpandToTab = false

				@objc func performMainAction(_ sender: Any?) {
					if let action = MainAction(sender: sender) {
						invokedMain.append(action)
					}
				}

				@objc func performPageAction(_ sender: Any?) {
					if let action = PageAction(sender: sender) {
						invokedPage.append(action)
					}
				}

				func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
					if menuItem.action == PageAction.selector, PageAction(sender: menuItem) == .expandToTab {
						return allowExpandToTab
					}
					return true
				}
			}

			let window = MosaicWindow(
				contentRect: NSRect(x: -10000, y: -10000, width: 320, height: 240),
				styleMask: [.titled, .closable],
				backing: .buffered,
				defer: false
			)
			window.isReleasedWhenClosed = false
			let controller = StubController(window: window)
			window.windowController = controller

			#expect(window.performKeyEquivalent(with: try keyEvent("K", modifiers: [.command, .capsLock])))
			#expect(controller.invokedMain == [.commandPalette])

			#expect(window.performKeyEquivalent(with: try keyEvent("R", modifiers: [.command, .shift, .capsLock])))
			#expect(controller.invokedPage == [.hardReload])

			// Cmd+O is disabled when expandToTab does not validate, and runs once enabled.
			#expect(!window.performKeyEquivalent(with: try keyEvent("o", modifiers: [.command])))
			#expect(controller.invokedPage == [.hardReload])
			controller.allowExpandToTab = true
			#expect(window.performKeyEquivalent(with: try keyEvent("o", modifiers: [.command])))
			#expect(controller.invokedPage == [.hardReload, .expandToTab])

			// Explicit target & manual autoenablesItems == false are respected.
			let manualMenu = NSMenu()
			manualMenu.autoenablesItems = false
			let explicitItem = MainAction.newTab.makeMenuItem("Explicit", target: controller)
			manualMenu.addItem(explicitItem)
			#expect(window.validatedTarget(for: explicitItem) === controller)
			explicitItem.isEnabled = false
			#expect(window.validatedTarget(for: explicitItem) == nil)
		}
	}
}
