import AppKit
import Foundation

extension NSEvent.ModifierFlags {
	static let shortcutModifiers: NSEvent.ModifierFlags = [.command, .shift, .option, .control]
}

extension NSEvent {
	var shortcutModifiers: NSEvent.ModifierFlags {
		modifierFlags.intersection(.shortcutModifiers)
	}

	var shortcutKey: String? {
		guard type == .keyDown || type == .keyUp,
		      let raw = charactersIgnoringModifiers?.lowercased(), !raw.isEmpty else { return nil }
		if modifierFlags.contains(.command),
		   let scalar = raw.unicodeScalars.first, !scalar.isASCII, !(0xF700...0xF8FF).contains(scalar.value),
		   let ascii = characters?.lowercased(), !ascii.isEmpty, ascii.unicodeScalars.allSatisfy(\.isASCII)
		{
			return ascii
		}
		return raw
	}
}

protocol TaggedAction: RawRepresentable, Sendable where RawValue == Int {
	static var selector: Selector { get }
}

@MainActor
extension TaggedAction {
	init?(sender: Any?) {
		let tag: Int? = if let item = sender as? NSMenuItem {
			item.tag
		} else if let control = sender as? NSControl {
			control.tag
		} else {
			nil
		}
		guard let tag else { return nil }
		self.init(rawValue: tag)
	}

	func makeMenuItem(
		_ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = [.command],
		symbol: String? = nil, target: AnyObject? = nil
	) -> NSMenuItem {
		let item = NSMenuItem(title: title, action: Self.selector, keyEquivalent: key)
		item.tag = rawValue
		item.target = target
		if !key.isEmpty {
			item.keyEquivalentModifierMask = modifiers
		}
		if let symbol {
			item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
		}
		return item
	}

	func send() {
		NSApp.sendAction(Self.selector, to: nil, from: makeMenuItem(""))
	}
}

enum PageAction: Int, TaggedAction {
	case reload, hardReload, stopLoading, clearCookies, clearCache, savePageAs, printPage
	case goBack, goForward
	case findInPage, findNext, findPrevious
	case zoomIn, zoomOut, resetZoom
	case viewSource, toggleInspector, inspectElements, showJSConsole, showNetworkInspector
	case togglePiP, copyURL, focusAddress, expandToTab, translatePage

	static var selector: Selector {
		#selector(BrowserWindowController.performPageAction(_:))
	}
}

enum MainAction: Int, TaggedAction {
	case newTab, closeTab, commandPalette, reopenClosedTab
	case toggleSidebar, togglePinnedCollapsed
	case newSpace, nextSpace, previousSpace
	case newFolder, togglePin, toggleFavorite, toggleMute
	case nextTab, previousTab, revealTab, clearToday, resetSpaceTabs
	case sleepTab, toggleAdblock, updateAdblock

	static var selector: Selector {
		#selector(MainWindowController.performMainAction(_:))
	}
}

enum AppAction: Int, TaggedAction {
	case newPrivateWindow, newMosaicLite, newProfile
	case smartUndo, smartRedo, showHistory, clearHistory, toggleStayOnTop, showDownloads
	case openChromeWebStore, showExtensionsSettings, showProfilesSettings, showSettings, importBrowserData, checkForUpdates, showMainWindow

	static var selector: Selector {
		#selector(MosaicAppDelegate.performAppAction(_:))
	}
}

struct BrowserCommand: Equatable, Hashable, Identifiable, Sendable {
	let id: String
	let title: String
	let keywords: [String]
	let symbolName: String
	let selector: Selector
	let actionTag: Int
	let keyEquivalent: String
	let modifierRawValue: UInt
	let availableInPrivate: Bool
	let isWindowShortcut: Bool
	let shortcutDisplay: String

	var modifierFlags: NSEvent.ModifierFlags {
		NSEvent.ModifierFlags(rawValue: modifierRawValue)
	}

	@MainActor
	func probeItem() -> NSMenuItem {
		let item = NSMenuItem(title: title, action: selector, keyEquivalent: keyEquivalent)
		item.tag = actionTag
		return item
	}

	static func formatShortcut(key: String, modifiers: NSEvent.ModifierFlags) -> String {
		guard !key.isEmpty else { return "" }
		let mods = [
			modifiers.contains(.control) ? "⌃" : "",
			modifiers.contains(.option) ? "⌥" : "",
			modifiers.contains(.shift) ? "⇧" : "",
			modifiers.contains(.command) ? "⌘" : "",
		].joined()
		let display = switch key {
			case String(NSEvent.SpecialKey.upArrow.unicodeScalar): "↑"
			case String(NSEvent.SpecialKey.downArrow.unicodeScalar): "↓"
			case String(NSEvent.SpecialKey.leftArrow.unicodeScalar): "←"
			case String(NSEvent.SpecialKey.rightArrow.unicodeScalar): "→"
			default: key.uppercased()
		}
		return mods + display
	}
}

enum CommandRegistry: Sendable {
	private static func cmd<A: TaggedAction>(
		_ id: String, _ title: String, symbol: String, action: A,
		key: String = "", modifiers: NSEvent.ModifierFlags = [.command],
		keywords: [String] = [], inPrivate: Bool = true, windowShortcut: Bool = false
	) -> BrowserCommand {
		BrowserCommand(
			id: id, title: title, keywords: keywords, symbolName: symbol,
			selector: A.selector, actionTag: action.rawValue,
			keyEquivalent: key, modifierRawValue: key.isEmpty ? 0 : modifiers.rawValue,
			availableInPrivate: inPrivate, isWindowShortcut: windowShortcut,
			shortcutDisplay: BrowserCommand.formatShortcut(key: key, modifiers: modifiers)
		)
	}

	static let newTab = cmd("newTab", "New Tab", symbol: "plus.square", action: MainAction.newTab, key: "t", keywords: ["open", "create"])
	static let newSpace = cmd("newSpace", "New Space…", symbol: "square.stack.3d.up", action: MainAction.newSpace, keywords: ["workspace", "profile", "theme"], inPrivate: false)
	static let commandPalette = cmd("commandPalette", "Command Palette…", symbol: "command", action: MainAction.commandPalette, key: "k", keywords: ["actions", "switch", "jump"], windowShortcut: true)
	static let findInPage = cmd("findInPage", "Find in Page…", symbol: "text.magnifyingglass", action: PageAction.findInPage, key: "f", keywords: ["search", "text"])
	static let toggleSidebar = cmd("toggleSidebar", "Toggle Sidebar", symbol: "sidebar.left", action: MainAction.toggleSidebar, key: "s", keywords: ["collapse", "hide", "show"])
	static let toggleWebInspector = cmd("toggleWebInspector", "Toggle Web Inspector", symbol: "wrench.and.screwdriver", action: PageAction.toggleInspector, key: "i", modifiers: [.command, .option], keywords: ["devtools", "console", "debug"])
	static let showHistory = cmd("showHistory", "View History", symbol: "clock.arrow.trianglehead.counterclockwise.rotate.90", action: AppAction.showHistory, key: "y", keywords: ["history", "visited", "recent"], inPrivate: false)
	static let manageExtensions = cmd("manageExtensions", "Manage Extensions…", symbol: "puzzlepiece.extension", action: AppAction.showExtensionsSettings, keywords: ["chrome", "crx", "addons", "plugins", "side panel"], inPrivate: false)

	static let all: [BrowserCommand] = [
		newTab,
		cmd("newMosaicLite", "New Mosaic Lite Window", symbol: "macwindow.badge.plus", action: AppAction.newMosaicLite, key: "n", modifiers: [.command, .option], keywords: ["popup", "floating", "quick", "peek", "lite"]),
		cmd("newPrivateWindow", "New Incognito Window", symbol: "eye.slash", action: AppAction.newPrivateWindow, key: "n", modifiers: [.command, .shift], keywords: ["incognito", "private", "ephemeral"]),
		newSpace,
		cmd("newFolder", "New Folder…", symbol: "folder.badge.plus", action: MainAction.newFolder, keywords: ["group", "directory"], inPrivate: false),
		cmd("openLocation", "Open Command Bar", symbol: "magnifyingglass", action: PageAction.focusAddress, key: "l", keywords: ["url", "address", "search", "location"]),
		commandPalette,
		cmd("expandOverlay", "Expand to Tab", symbol: "arrow.up.left.and.arrow.down.right", action: PageAction.expandToTab, key: "o", keywords: ["promote", "peek", "mosaic lite", "open in space"], windowShortcut: true),
		cmd("closeTab", "Close Tab", symbol: "xmark", action: MainAction.closeTab, key: "w", keywords: ["dismiss", "sleep", "reset"]),
		cmd("reopenClosedTab", "Restore Last Closed Tab", symbol: "arrow.uturn.backward", action: MainAction.reopenClosedTab, key: "t", modifiers: [.command, .shift], keywords: ["undo", "restore", "reopen"]),
		cmd("copyURL", "Copy URL", symbol: "link", action: PageAction.copyURL, key: "c", modifiers: [.command, .shift], keywords: ["link", "clipboard", "share"]),
		findInPage,
		cmd("findNext", "Find Next", symbol: "chevron.down", action: PageAction.findNext, key: "g"),
		cmd("findPrevious", "Find Previous", symbol: "chevron.up", action: PageAction.findPrevious, key: "g", modifiers: [.command, .shift]),
		toggleSidebar,
		cmd("reloadPage", "Reload Page", symbol: "arrow.clockwise", action: PageAction.reload, key: "r", keywords: ["refresh"]),
		cmd("hardReloadPage", "Reload From Origin", symbol: "arrow.triangle.2.circlepath", action: PageAction.hardReload, key: "r", modifiers: [.command, .shift], keywords: ["hard refresh", "cache"], windowShortcut: true),
		cmd("stopLoading", "Stop Loading", symbol: "xmark.circle", action: PageAction.stopLoading, key: "."),
		cmd("zoomIn", "Zoom In", symbol: "plus.magnifyingglass", action: PageAction.zoomIn, key: "+", keywords: ["bigger", "scale"]),
		cmd("zoomOut", "Zoom Out", symbol: "minus.magnifyingglass", action: PageAction.zoomOut, key: "-", keywords: ["smaller", "scale"]),
		cmd("resetZoom", "Actual Size", symbol: "1.magnifyingglass", action: PageAction.resetZoom, key: "0", keywords: ["zoom reset", "100%"]),
		toggleWebInspector,
		showHistory,
		cmd("showDownloads", "View Downloads", symbol: "arrow.down.circle", action: AppAction.showDownloads, key: "j", modifiers: [.command, .shift], keywords: ["files", "quick look"]),
		cmd("toggleAdblockForSite", "Toggle Adblock for This Site", symbol: "shield.lefthalf.filled", action: MainAction.toggleAdblock, keywords: ["shield", "ads", "tracker", "content blocker", "pause"]),
		cmd("updateAdblockLists", "Update Adblock Lists", symbol: "shield.checkered", action: MainAction.updateAdblock, keywords: ["filters", "dnr", "easylist", "adguard", "ublock"], inPrivate: false),
		manageExtensions,
		cmd("goBack", "Go Back", symbol: "chevron.left", action: PageAction.goBack, key: "["),
		cmd("goForward", "Go Forward", symbol: "chevron.right", action: PageAction.goForward, key: "]"),
		cmd("nextTab", "Next Tab", symbol: "arrow.down", action: MainAction.nextTab, key: String(NSEvent.SpecialKey.downArrow.unicodeScalar), modifiers: [.command, .option]),
		cmd("previousTab", "Previous Tab", symbol: "arrow.up", action: MainAction.previousTab, key: String(NSEvent.SpecialKey.upArrow.unicodeScalar), modifiers: [.command, .option]),
		cmd("togglePin", "Pin / Unpin Tab", symbol: "pin", action: MainAction.togglePin, key: "d", keywords: ["bookmark", "keep"], inPrivate: false),
		cmd("toggleFavorite", "Add / Remove Favorite", symbol: "star", action: MainAction.toggleFavorite, keywords: ["star", "top"], inPrivate: false),
		cmd("toggleMute", "Mute / Unmute Tab", symbol: "speaker.slash", action: MainAction.toggleMute, key: "m", modifiers: [.command, .option], keywords: ["audio", "sound", "silence"], windowShortcut: true),
		cmd("togglePictureInPicture", "Toggle Picture in Picture", symbol: "pip.enter", action: PageAction.togglePiP, key: "p", modifiers: [.command, .shift], keywords: ["pip", "video", "float"], windowShortcut: true),
		cmd("translatePage", "Translate Page", symbol: "translate", action: PageAction.translatePage, keywords: ["translation", "language", "original", "foreign"]),
		cmd("sleepActiveTab", "Sleep Active Tab", symbol: "moon.zzz", action: MainAction.sleepTab, key: "s", modifiers: [.command, .option], keywords: ["hibernate", "suspend", "memory", "ram"], inPrivate: false, windowShortcut: true),
		cmd("clearToday", "Clear Today", symbol: "sparkles", action: MainAction.clearToday, key: "k", modifiers: [.command, .shift], keywords: ["archive", "sweep", "clean"]),
		cmd("showMainWindow", "Main Window", symbol: "macwindow", action: AppAction.showMainWindow),
		cmd("importBrowserData", "Import from Another Browser…", symbol: "square.and.arrow.down", action: AppAction.importBrowserData, keywords: ["arc", "chrome", "safari", "bookmarks", "history", "cookies", "migrate"], inPrivate: false),
		cmd("checkForUpdates", "Check for Updates", symbol: "arrow.down.app", action: AppAction.checkForUpdates, keywords: ["update", "upgrade", "version", "release"]),
		cmd("openSettings", "Settings…", symbol: "gearshape", action: AppAction.showSettings, key: ",", keywords: ["preferences", "mcp", "doh", "proxy", "performance", "adblock"]),
	]

	static let windowShortcuts: [BrowserCommand] = all.filter(\.isWindowShortcut)
	private static let standardPaletteCommands: [BrowserCommand] = all.filter { $0.id != commandPalette.id }
	private static let privatePaletteCommands: [BrowserCommand] = standardPaletteCommands.filter(\.availableInPrivate)

	static func paletteCommands(isPrivate: Bool) -> [BrowserCommand] {
		isPrivate ? privatePaletteCommands : standardPaletteCommands
	}

	static func windowShortcut(for event: NSEvent) -> BrowserCommand? {
		guard let key = event.shortcutKey else { return nil }
		let modifiers = event.shortcutModifiers
		return windowShortcuts.first { $0.keyEquivalent == key && $0.modifierFlags == modifiers }
	}
}

@MainActor
extension NSMenuItem {
	/// Shortcuts that responsive web apps may claim via `keydown` `preventDefault()`
	/// before Mosaic handles them. All other menu and window shortcuts stay browser-reserved.
	var yieldsToWebPage: Bool {
		switch action {
			case PageAction.selector:
				PageAction(sender: self).map { [.findInPage, .findNext, .findPrevious, .savePageAs, .printPage, .togglePiP].contains($0) } ?? false
			case MainAction.selector:
				MainAction(sender: self).map { [.commandPalette, .toggleSidebar, .togglePin, .clearToday].contains($0) } ?? false
			case AppAction.selector:
				AppAction(sender: self).map { [.smartUndo, .smartRedo, .showHistory].contains($0) } ?? false
			case #selector(NSText.cut(_:)), #selector(NSText.copy(_:)), #selector(NSText.paste(_:)),
			     #selector(NSTextView.pasteAsPlainText(_:)), #selector(NSText.selectAll(_:)):
				true
			default: false
		}
	}
}
