import AppKit

enum MainMenuKind { case file, view, spaces, extensions }

struct MainMenuExtensionEntry {
	let id: UUID
	let name: String
	let icon: NSImage?
}

struct MainMenuContext {
	var hasOpenTab = false
	var hasOpenPage = false
	var activePageURL: URL?
	var spaces: [Space] = []
	var activeSpaceID: UUID?
	var isPrivate = false
	var extensions: [MainMenuExtensionEntry] = []
}

@MainActor
final class MainMenuController: NSObject, NSMenuDelegate {
	private struct SpaceMenuSignature: Equatable { let id: UUID; let label: String; let selected: Bool }
	private struct ExtensionMenuSignature: Equatable { let id: UUID; let name: String; let iconID: ObjectIdentifier? }

	let mainMenu = NSMenu()
	let fileMenu = NSMenu(title: "File")
	let editMenu = NSMenu(title: "Edit")
	let viewMenu = NSMenu(title: "View")
	let spacesMenu = NSMenu(title: "Spaces")
	let tabsMenu = NSMenu(title: "Tabs")
	let historyMenu = NSMenu(title: "History")
	let extensionsMenu = NSMenu(title: "Extensions")
	let windowMenu = NSMenu(title: "Window")

	private let closeWindowItem = MainMenuController.sys("Close Window", #selector(NSWindow.performClose(_:)), "W", [.command, .shift])
	private let closeTabItem = MainAction.closeTab.makeMenuItem("Close Tab", key: "w")
	private var shareItem = NSMenuItem.makeShareItem(for: [], enabled: false)
	private var lastShareURL: URL?
	private let clearCookiesItem = PageAction.clearCookies.makeMenuItem("Clear Cookies and Refresh")
	private let clearCacheItem = PageAction.clearCache.makeMenuItem("Clear Cache and Refresh")
	private let translatePageItem = PageAction.translatePage.makeMenuItem("Translate Page")
	private let translatePageSeparator = NSMenuItem.separator()
	private let spacesTrailingSeparator = NSMenuItem.separator()
	private let spacesStaticCount: Int
	private var lastSpacesSignature: [SpaceMenuSignature]?
	private var lastExtensionsSignature: [ExtensionMenuSignature]?
	private let contextProvider: @MainActor (MainMenuKind) -> MainMenuContext

	init(contextProvider: @escaping @MainActor (MainMenuKind) -> MainMenuContext) {
		self.contextProvider = contextProvider
		let appMenu = Self.build(NSMenu(title: "Mosaic"), [
			Self.sys("About Mosaic", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), .separator(),
			AppAction.showSettings.makeMenuItem("Settings…", key: ","),
			AppAction.importBrowserData.makeMenuItem("Import from Another Browser…"),
			AppAction.checkForUpdates.makeMenuItem("Check for Updates"), .separator(),
			Self.sys("Hide Mosaic", #selector(NSApplication.hide(_:)), "h"),
			Self.sys("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
			Self.sys("Show All", #selector(NSApplication.unhideAllApplications(_:))), .separator(),
			Self.sys("Quit Mosaic", #selector(NSApplication.terminate(_:)), "q"),
		])
		_ = Self.build(fileMenu, [
			MainAction.newTab.makeMenuItem("New Tab…", key: "t"),
			AppAction.newPrivateWindow.makeMenuItem("New Incognito Window", key: "N", modifiers: [.command, .shift]),
			AppAction.newMosaicLite.makeMenuItem("New Mosaic Lite Window", key: "n", modifiers: [.command, .option]),
			MainAction.reopenClosedTab.makeMenuItem("Restore Last Closed Tab", key: "T", modifiers: [.command, .shift]), .separator(),
			PageAction.focusAddress.makeMenuItem("Open Command Bar", key: "l"), .separator(),
			AppAction.newProfile.makeMenuItem("New Profile"), .separator(),
			closeWindowItem, closeTabItem, .separator(),
			shareItem,
			PageAction.savePageAs.makeMenuItem("Save Page As", key: "S", modifiers: [.command, .shift]),
			PageAction.printPage.makeMenuItem("Print", key: "p"),
		])
		let findItem = Self.wrap(Self.build(NSMenu(title: "Find"), [
			PageAction.findInPage.makeMenuItem("Find…", key: "f"),
			PageAction.findNext.makeMenuItem("Find Next", key: "g"),
			PageAction.findPrevious.makeMenuItem("Find Previous", key: "G", modifiers: [.command, .shift]),
		]))
		findItem.setVisibleImage(NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Find"))
		_ = Self.build(editMenu, [
			AppAction.smartUndo.makeMenuItem("Undo", key: "z"),
			AppAction.smartRedo.makeMenuItem("Redo", key: "Z", modifiers: [.command, .shift]), .separator(),
			Self.sys("Cut", #selector(NSText.cut(_:)), "x"),
			Self.sys("Copy", #selector(NSText.copy(_:)), "c"),
			PageAction.copyURL.makeMenuItem("Copy URL", key: "C", modifiers: [.command, .shift]),
			Self.sys("Paste", #selector(NSText.paste(_:)), "v"),
			Self.sys("Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), "V", [.command, .shift]),
			Self.sys("Delete", #selector(NSText.delete(_:))),
			Self.sys("Select All", #selector(NSText.selectAll(_:)), "a"), .separator(),
			findItem,
		])
		let devMenu = Self.build(NSMenu(title: "Developer"), [
			PageAction.viewSource.makeMenuItem("View Source", key: "u", modifiers: [.command, .option]),
			PageAction.toggleInspector.makeMenuItem("Developer Tools", key: "i", modifiers: [.command, .option]),
			PageAction.inspectElements.makeMenuItem("Inspect Elements", key: "c", modifiers: [.command, .option]),
			PageAction.showJSConsole.makeMenuItem("JavaScript Console", key: "j", modifiers: [.command, .option]),
			PageAction.showNetworkInspector.makeMenuItem("Network Inspector"),
		])
		_ = Self.build(viewMenu, [
			MainAction.toggleSidebar.makeMenuItem("Hide Sidebar", key: "s"),
			MainAction.togglePinnedCollapsed.makeMenuItem("Collapse Pinned Tabs"), .separator(),
			PageAction.stopLoading.makeMenuItem("Stop Loading", key: "."),
			PageAction.reload.makeMenuItem("Refresh the Page", key: "r"),
			clearCookiesItem, clearCacheItem, .separator(),
			translatePageItem, translatePageSeparator,
			PageAction.resetZoom.makeMenuItem("Zoom to Actual Size", key: "0"),
			PageAction.zoomIn.makeMenuItem("Zoom In", key: "+"),
			PageAction.zoomOut.makeMenuItem("Zoom Out", key: "-"), .separator(),
			Self.wrap(devMenu), .separator(),
			Self.sys("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
		])
		_ = Self.build(spacesMenu, [
			MainAction.newSpace.makeMenuItem("New Space…"), .separator(),
			MainAction.nextSpace.makeMenuItem("Next Space", key: String(NSEvent.SpecialKey.rightArrow.unicodeScalar), modifiers: [.command, .option]),
			MainAction.previousSpace.makeMenuItem("Previous Space", key: String(NSEvent.SpecialKey.leftArrow.unicodeScalar), modifiers: [.command, .option]),
			spacesTrailingSeparator,
		])
		spacesStaticCount = spacesMenu.items.count
		_ = Self.build(tabsMenu, [
			MainAction.newTab.makeMenuItem("New Tab", key: "t"),
			MainAction.togglePin.makeMenuItem("Pin Tab", key: "d"),
			MainAction.newFolder.makeMenuItem("New Folder…"), .separator(),
			MainAction.nextTab.makeMenuItem("Next Tab", key: String(NSEvent.SpecialKey.downArrow.unicodeScalar), modifiers: [.command, .option]),
			MainAction.previousTab.makeMenuItem("Previous Tab", key: String(NSEvent.SpecialKey.upArrow.unicodeScalar), modifiers: [.command, .option]),
			MainAction.revealTab.makeMenuItem("Reveal Tab in Sidebar"), .separator(),
			MainAction.clearToday.makeMenuItem("Clear Today", key: "K", modifiers: [.command, .shift]),
			MainAction.resetSpaceTabs.makeMenuItem("Reset all tabs in this Space"),
		])
		_ = Self.build(historyMenu, [
			PageAction.goBack.makeMenuItem("Go Back", key: "["),
			PageAction.goForward.makeMenuItem("Go Forward", key: "]"), .separator(),
			AppAction.showHistory.makeMenuItem("View History", key: "y"),
			AppAction.clearHistory.makeMenuItem("Clear History"),
		])
		_ = Self.build(windowMenu, [
			AppAction.toggleStayOnTop.makeMenuItem("Stay on Top"),
			Self.sys("Minimize Window", #selector(NSWindow.performMiniaturize(_:)), "m"), .separator(),
			AppAction.showDownloads.makeMenuItem("View Downloads", key: "J", modifiers: [.command, .shift]),
		])
		for menu in [appMenu, fileMenu, editMenu, viewMenu, spacesMenu, tabsMenu, historyMenu, extensionsMenu, windowMenu] {
			mainMenu.addItem(Self.wrap(menu))
		}
		super.init()
		for menu in [fileMenu, viewMenu, spacesMenu, extensionsMenu] {
			menu.delegate = self
		}
	}

	func refreshAll() {
		for menu in [fileMenu, viewMenu, spacesMenu, extensionsMenu] {
			menuNeedsUpdate(menu)
		}
	}

	func install() {
		refreshAll()
		NSApp.mainMenu = mainMenu
		NSApp.windowsMenu = windowMenu
	}

	func menuNeedsUpdate(_ menu: NSMenu) {
		switch menu {
			case fileMenu:
				let ctx = contextProvider(.file)
				syncCloseItems(hasOpenTab: ctx.hasOpenTab)
				if lastShareURL != ctx.activePageURL {
					lastShareURL = ctx.activePageURL
					let replacement = NSMenuItem.makeShareItem(for: ctx.activePageURL.map { [$0] } ?? [], enabled: ctx.activePageURL != nil)
					let index = fileMenu.index(of: shareItem)
					if index >= 0 {
						fileMenu.removeItem(at: index); fileMenu.insertItem(replacement, at: index)
					}
					shareItem = replacement
				}

			case viewMenu:
				let ctx = contextProvider(.view)
				clearCookiesItem.isHidden = !ctx.hasOpenPage
				clearCacheItem.isHidden = !ctx.hasOpenPage
				translatePageItem.isHidden = !ctx.hasOpenPage
				translatePageSeparator.isHidden = !ctx.hasOpenPage

			case spacesMenu:
				let ctx = contextProvider(.spaces)
				let signature = ctx.spaces.map { SpaceMenuSignature(id: $0.id, label: $0.displayLabel, selected: !ctx.isPrivate && $0.id == ctx.activeSpaceID) }
				guard lastSpacesSignature != signature else { return }
				lastSpacesSignature = signature
				while spacesMenu.items.count > spacesStaticCount {
					spacesMenu.removeItem(at: spacesMenu.items.count - 1)
				}
				spacesTrailingSeparator.isHidden = ctx.spaces.isEmpty
				for (index, entry) in signature.enumerated() {
					let key = index < 9 ? "\(index + 1)" : ""
					let item = Self.sys(entry.label, #selector(MainWindowController.selectSpaceByTag(_:)), key, key.isEmpty ? [] : [.control])
					item.tag = index
					item.state = entry.selected ? .on : .off
					spacesMenu.addItem(item)
				}

			case extensionsMenu:
				let ctx = contextProvider(.extensions)
				let signature = ctx.extensions.map { ExtensionMenuSignature(id: $0.id, name: $0.name, iconID: $0.icon.map(ObjectIdentifier.init)) }
				guard lastExtensionsSignature != signature else { return }
				lastExtensionsSignature = signature
				extensionsMenu.removeAllItems()
				for ext in ctx.extensions {
					let item = Self.sys(ext.name, #selector(MosaicAppDelegate.triggerExtensionFromMenu(_:)))
					item.representedObject = ext.id
					item.setVisibleImage(ext.icon ?? NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: ext.name), size: NSSize(width: 16, height: 16))
					extensionsMenu.addItem(item)
				}
				if !ctx.extensions.isEmpty {
					extensionsMenu.addItem(.separator())
				}
				extensionsMenu.addItem(AppAction.openChromeWebStore.makeMenuItem("Add Extension…"))
				extensionsMenu.addItem(AppAction.showExtensionsSettings.makeMenuItem("Manage Extensions…"))

			default: break
		}
	}

	func menuHasKeyEquivalent(
		_ menu: NSMenu, for event: NSEvent,
		target _: AutoreleasingUnsafeMutablePointer<AnyObject?>, action _: UnsafeMutablePointer<Selector?>
	) -> Bool {
		if menu === fileMenu {
			syncCloseItems(hasOpenTab: contextProvider(.file).hasOpenTab)
		} else if menu === spacesMenu, event.modifierFlags.contains(.control) {
			menuNeedsUpdate(spacesMenu)
		}
		return false
	}

	private func syncCloseItems(hasOpenTab: Bool) {
		guard closeTabItem.isHidden == hasOpenTab else { return }
		closeTabItem.isHidden = !hasOpenTab
		closeTabItem.keyEquivalent = hasOpenTab ? "w" : ""
		closeWindowItem.keyEquivalent = hasOpenTab ? "W" : "w"
		closeWindowItem.keyEquivalentModifierMask = hasOpenTab ? [.command, .shift] : [.command]
	}

	private static func build(_ menu: NSMenu, _ items: [NSMenuItem]) -> NSMenu {
		items.forEach(menu.addItem)
		return menu
	}

	private static func wrap(_ menu: NSMenu) -> NSMenuItem {
		let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
		item.submenu = menu
		return item
	}

	private static func sys(_ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
		let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
		if !key.isEmpty {
			item.keyEquivalentModifierMask = modifiers
		}
		return item
	}
}

@MainActor
extension NSMenu {
	func matchingKeyEquivalentItem(for event: NSEvent) -> NSMenuItem? {
		guard let key = event.shortcutKey, !event.shortcutModifiers.subtracting(.shift).isEmpty else { return nil }
		return matchingItem(key: key, modifiers: event.shortcutModifiers, event: event)
	}

	private func matchingItem(key: String, modifiers: NSEvent.ModifierFlags, event: NSEvent) -> NSMenuItem? {
		var target: AnyObject?; var action: Selector?
		_ = delegate?.menuHasKeyEquivalent?(self, for: event, target: &target, action: &action)
		for item in items where !item.isHidden {
			if let submenu = item.submenu {
				if let match = submenu.matchingItem(key: key, modifiers: modifiers, event: event) { return match }
			} else if !item.keyEquivalent.isEmpty {
				let itemKey = item.keyEquivalent.lowercased()
				let itemMods = item.keyEquivalentModifierMask.intersection(.shortcutModifiers).union(item.keyEquivalent != itemKey ? .shift : [])
				if itemKey == "+", itemMods == .command,
				   (key == "+" && modifiers.subtracting(.shift) == .command) || (key == "=" && modifiers == .command)
				{
					return item
				}
				if itemKey == key, itemMods == modifiers { return item }
			}
		}
		return nil
	}
}
