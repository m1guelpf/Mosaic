import AppKit
import WebKit
import WebKitSPI
import Foundation

struct ExtensionTabInfo {
	let title: String?
	let urlString: String?
	let isPinned: Bool
	let isPlayingAudio: Bool
	let isMuted: Bool
	let isLoading: Bool

	var url: URL? {
		urlString.flatMap(URL.init(string:))
	}
}

@MainActor
protocol ExtensionBrowserHost: AnyObject {
	func extensionHostWindow() -> NSWindow?
	func extensionTabIDs(for profileID: UUID) -> [UUID]
	func extensionTabIndex(of tabID: UUID, for profileID: UUID) -> Int?
	func extensionActiveTabID(for profileID: UUID) -> UUID?
	func extensionWebView(for tabID: UUID) -> WKWebView?
	func extensionTabInfo(for tabID: UUID) -> ExtensionTabInfo?
	func extensionOpenTab(url: URL?, profileID: UUID, activate: Bool, pinned: Bool) -> UUID?
	func extensionActivateTab(_ tabID: UUID)
	func extensionCloseTab(_ tabID: UUID)
	func extensionSetPinned(_ pinned: Bool, tabID: UUID)
	func extensionSetMuted(_ muted: Bool, tabID: UUID)
	func extensionLoadURL(_ url: URL, in tabID: UUID)
	func extensionPopupAnchor(for extensionID: UUID) -> NSView?
}

extension ExtensionBrowserHost {
	func extensionTabIndex(of tabID: UUID, for profileID: UUID) -> Int? {
		extensionTabIDs(for: profileID).firstIndex(of: tabID)
	}
}

@MainActor
final class MosaicExtensionWindowAdapter: NSObject, WKWebExtensionWindow {
	let profileID: UUID
	let hostProfileID: UUID
	let kind: WKWebExtension.WindowType
	let isPrivate: Bool
	let popupTabID: UUID?
	weak var host: (any ExtensionBrowserHost)?
	private weak var popupWindow: NSWindow?
	private let tabLookup: (UUID) -> MosaicExtensionTabAdapter?
	private var kvoTokens: [NSKeyValueObservation] = []
	private var notificationTokens: [any NSObjectProtocol] = []

	init(
		profileID: UUID, hostProfileID: UUID? = nil, kind: WKWebExtension.WindowType = .normal,
		isPrivate: Bool = false, host: (any ExtensionBrowserHost)? = nil, popupWindow: NSWindow? = nil,
		popupTabID: UUID? = nil, tabLookup: @escaping (UUID) -> MosaicExtensionTabAdapter?
	) {
		self.profileID = profileID; self.hostProfileID = hostProfileID ?? profileID; self.kind = kind
		self.isPrivate = isPrivate; self.host = host; self.popupWindow = popupWindow
		self.popupTabID = popupTabID; self.tabLookup = tabLookup
	}

	var backingWindow: NSWindow? {
		kind == .popup ? popupWindow : host?.extensionHostWindow()
	}

	var isPrivateNormal: Bool {
		isPrivate && kind == .normal
	}

	var isKeyWindow: Bool {
		backingWindow?.isKeyWindow == true
	}

	func tabs(for _: WKWebExtensionContext) -> [any WKWebExtensionTab] {
		if let popupTabID {
			return tabLookup(popupTabID).map { [$0] } ?? []
		}
		return host?.extensionTabIDs(for: hostProfileID).compactMap(tabLookup) ?? []
	}

	func activeTab(for _: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
		(popupTabID ?? host?.extensionActiveTabID(for: hostProfileID)).flatMap(tabLookup)
	}

	func windowType(for _: WKWebExtensionContext) -> WKWebExtension.WindowType {
		kind
	}

	func isPrivate(for _: WKWebExtensionContext) -> Bool {
		isPrivate
	}

	func frame(for _: WKWebExtensionContext) -> CGRect {
		backingWindow?.frame ?? .zero
	}

	func screenFrame(for _: WKWebExtensionContext) -> CGRect {
		backingWindow?.screen?.frame ?? NSScreen.main?.frame ?? .zero
	}

	func windowState(for _: WKWebExtensionContext) -> WKWebExtension.WindowState {
		guard let window = backingWindow else { return .normal }
		if window.styleMask.contains(.fullScreen) {
			return .fullscreen
		}
		if window.isMiniaturized {
			return .minimized
		}
		return window.isZoomed ? .maximized : .normal
	}

	func focus(for _: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
		backingWindow?.makeKeyAndOrderFront(nil); completionHandler(nil)
	}

	func observePopup(
		webView: WKWebView, window: NSWindow, observeWindowEvents: Bool,
		onTabChanged: @escaping @MainActor (WKWebExtension.TabChangedProperties) -> Void,
		onFocused: @escaping @MainActor (MosaicExtensionWindowAdapter) -> Void,
		onWillClose: @escaping @MainActor () -> Void
	) {
		kvoTokens = [
			webView.observe(\.url, options: [.new]) { _, _ in MainActor.assumeIsolated { onTabChanged(.URL) } },
			webView.observe(\.title, options: [.new]) { _, _ in MainActor.assumeIsolated { onTabChanged(.title) } },
		]
		guard observeWindowEvents else { return }
		let nc = NotificationCenter.default
		notificationTokens = [
			nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: nil) { [weak self] _ in
				MainActor.assumeIsolated {
					if let self {
						onFocused(self)
					}
				}
			},
			nc.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { _ in
				MainActor.assumeIsolated { onWillClose() }
			},
		]
	}

	func stopObserving() {
		kvoTokens.removeAll()
		notificationTokens.forEach(NotificationCenter.default.removeObserver)
		notificationTokens.removeAll()
	}
}

@MainActor
final class MosaicExtensionTabAdapter: NSObject, WKWebExtensionTab {
	let tabID: UUID
	let profileID: UUID
	weak var host: (any ExtensionBrowserHost)?
	weak var windowAdapter: MosaicExtensionWindowAdapter?
	private(set) weak var popupWebView: WKWebView?
	private let initialPopupURL: URL?
	private let onClose: (@MainActor () -> Void)?

	init(
		tabID: UUID, profileID: UUID, host: (any ExtensionBrowserHost)? = nil,
		windowAdapter: MosaicExtensionWindowAdapter, popupWebView: WKWebView? = nil,
		initialPopupURL: URL? = nil, onClose: (@MainActor () -> Void)? = nil
	) {
		self.tabID = tabID; self.profileID = profileID; self.host = host; self.windowAdapter = windowAdapter
		self.popupWebView = popupWebView; self.initialPopupURL = initialPopupURL; self.onClose = onClose
	}

	private var info: ExtensionTabInfo? {
		host?.extensionTabInfo(for: tabID)
	}

	func window(for _: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
		windowAdapter
	}

	func webView(for context: WKWebExtensionContext) -> WKWebView? {
		MosaicTrackWebExtensionMenuContext(context.uniqueIdentifier)
		guard let controller = context.webExtensionController,
		      let webView = popupWebView ?? host?.extensionWebView(for: tabID),
		      webView.configuration.webExtensionController === controller else { return nil }
		return webView
	}

	func title(for _: WKWebExtensionContext) -> String? {
		popupWebView?.title ?? info?.title
	}

	var popupURL: URL? {
		popupWebView?.url ?? initialPopupURL
	}

	func url(for _: WKWebExtensionContext) -> URL? {
		windowAdapter?.kind == .popup ? popupURL : info?.url
	}

	func indexInWindow(for _: WKWebExtensionContext) -> Int {
		windowAdapter?.kind == .popup ? 0 : (host?.extensionTabIndex(of: tabID, for: windowAdapter?.hostProfileID ?? profileID) ?? NSNotFound)
	}

	func isPinned(for _: WKWebExtensionContext) -> Bool {
		info?.isPinned ?? false
	}

	func isPlayingAudio(for _: WKWebExtensionContext) -> Bool {
		info?.isPlayingAudio ?? false
	}

	func isMuted(for _: WKWebExtensionContext) -> Bool {
		info?.isMuted ?? false
	}

	func isLoadingComplete(for _: WKWebExtensionContext) -> Bool {
		!(popupWebView?.isLoading ?? info?.isLoading ?? false)
	}

	func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool {
		guard let manager = context.webExtensionController?.delegate as? ExtensionManager,
		      let url = url(for: context) else { return false }
		return manager.shouldGrantPermissionsOnUserGesture(for: context, url: url)
	}

	func setPinned(_ pinned: Bool, for _: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
		host?.extensionSetPinned(pinned, tabID: tabID); completionHandler(nil)
	}

	func setMuted(_ muted: Bool, for _: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
		host?.extensionSetMuted(muted, tabID: tabID); completionHandler(nil)
	}

	func loadURL(_ url: URL, for _: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
		if let popupWebView {
			popupWebView.load(URLRequest(url: url))
		} else {
			host?.extensionLoadURL(url, in: tabID)
		}
		completionHandler(nil)
	}

	func activate(for _: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
		if let host {
			host.extensionActivateTab(tabID)
		} else {
			windowAdapter?.backingWindow?.makeKeyAndOrderFront(nil)
		}
		completionHandler(nil)
	}

	func close(for _: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
		if let onClose {
			onClose()
		} else if let host {
			host.extensionCloseTab(tabID)
		} else {
			windowAdapter?.backingWindow?.performClose(nil)
		}
		completionHandler(nil)
	}
}

@MainActor
final class ExtensionWindowRegistry {
	weak var browserHost: (any ExtensionBrowserHost)?
	var controllerLookup: (UUID) -> WKWebExtensionController? = { _ in nil }
	private var windows: [MosaicExtensionWindowAdapter] = []
	private var tabsByID: [UUID: MosaicExtensionTabAdapter] = [:]
	private var openedTabIDs: Set<UUID> = []

	func privateWindow(for profileID: UUID) -> MosaicExtensionWindowAdapter? {
		windows.first { $0.isPrivateNormal && $0.hostProfileID == profileID }
	}

	func resolveProfile(_ profileID: UUID) -> (controllerProfileID: UUID, privateWindow: MosaicExtensionWindowAdapter?) {
		if let priv = privateWindow(for: profileID) {
			return (priv.profileID, priv)
		}
		return (profileID, nil)
	}

	private func controller(for profileID: UUID) -> WKWebExtensionController? {
		controllerLookup(resolveProfile(profileID).controllerProfileID)
	}

	func windowAdapter(for profileID: UUID) -> MosaicExtensionWindowAdapter {
		if let existing = windows.first(where: { !$0.isPrivate && $0.kind == .normal && $0.profileID == profileID }) {
			existing.host = browserHost
			return existing
		}
		let adapter = MosaicExtensionWindowAdapter(profileID: profileID, host: browserHost) { [weak self] in self?.tabAdapter(for: $0, profileID: profileID) }
		windows.append(adapter)
		return adapter
	}

	func tabAdapter(for tabID: UUID, profileID: UUID) -> MosaicExtensionTabAdapter {
		let privWin = privateWindow(for: profileID)
		let resolvedHost = privWin?.host ?? browserHost
		if let existing = tabsByID[tabID], existing.profileID == profileID {
			if existing.windowAdapter?.kind != .popup {
				existing.host = resolvedHost
			}
			return existing
		}
		let adapter = MosaicExtensionTabAdapter(tabID: tabID, profileID: profileID, host: resolvedHost, windowAdapter: privWin ?? windowAdapter(for: profileID))
		tabsByID[tabID] = adapter
		return adapter
	}

	func markTabsOpened(_ ids: [UUID]) {
		openedTabIDs.formUnion(ids)
	}

	private static func appendURLs(current: URL?, webView: WKWebView?, isPrivate: Bool, to result: inout [(URL, Bool)]) {
		if let current {
			result.append((current, isPrivate))
		}
		if let mv = webView as? MosaicWebView, mv.isLoading, let pending = mv.pendingMainFrameURL, pending != current {
			result.append((pending, isPrivate))
		}
	}

	func liveURLs(for controllerProfileID: UUID) -> [(url: URL, isPrivate: Bool)] {
		var result: [(URL, Bool)] = []
		for win in windowAdapters(for: controllerProfileID, includePrivate: true) {
			if let popupTabID = win.popupTabID {
				if let tab = tabsByID[popupTabID] {
					Self.appendURLs(current: tab.popupURL, webView: tab.popupWebView, isPrivate: win.isPrivate, to: &result)
				}
			} else if let host = win.host {
				for tabID in host.extensionTabIDs(for: win.hostProfileID) {
					let webView = host.extensionWebView(for: tabID)
					Self.appendURLs(current: webView?.url ?? host.extensionTabInfo(for: tabID)?.url, webView: webView, isPrivate: win.isPrivate, to: &result)
				}
			}
		}
		return result
	}

	func registerPrivateWindow(host: any ExtensionBrowserHost, sourceProfileID: UUID, privateProfileID: UUID, controller: WKWebExtensionController) {
		guard privateWindow(for: privateProfileID) == nil else { return }
		let adapter = MosaicExtensionWindowAdapter(profileID: sourceProfileID, hostProfileID: privateProfileID, kind: .normal, isPrivate: true, host: host) { [weak self] in
			self?.tabAdapter(for: $0, profileID: privateProfileID)
		}
		windows.append(adapter)
		controller.didOpenWindow(adapter)
	}

	func unregisterPrivateWindow(privateProfileID: UUID) {
		guard let adapter = privateWindow(for: privateProfileID) else { return }
		closeWindows(matching: { $0.hostProfileID == privateProfileID }, tabPredicate: { $1.profileID == privateProfileID }, controllerProfileID: adapter.profileID, notify: true)
	}

	func registerPopupWindow(tabID: UUID, profileID: UUID, window: NSWindow, webView: WKWebView, url: URL, onClose: (@MainActor () -> Void)?) {
		let (controllerPID, privWin) = resolveProfile(profileID)
		let popupWin = MosaicExtensionWindowAdapter(profileID: controllerPID, hostProfileID: profileID, kind: .popup, isPrivate: privWin != nil, popupWindow: window, popupTabID: tabID) { [weak self] in self?.tabsByID[$0] }
		let popupTab = MosaicExtensionTabAdapter(tabID: tabID, profileID: profileID, windowAdapter: popupWin, popupWebView: webView, initialPopupURL: url, onClose: onClose)
		popupWin.observePopup(
			webView: webView, window: window, observeWindowEvents: window !== (privWin?.backingWindow ?? browserHost?.extensionHostWindow()),
			onTabChanged: { [weak self] in self?.notifyTabChanged(tabID, profileID: profileID, properties: $0) },
			onFocused: { [weak self] in self?.controllerLookup(controllerPID)?.didFocusWindow($0) },
			onWillClose: { [weak self] in self?.unregisterPopupWindow(tabID: tabID, profileID: profileID) }
		)
		tabsByID[tabID] = popupTab
		windows.append(popupWin)
		let ctrl = controllerLookup(controllerPID)
		ctrl?.didOpenWindow(popupWin)
		ctrl?.didOpenTab(popupTab)
	}

	func unregisterPopupWindow(tabID: UUID, profileID: UUID) {
		closeWindows(matching: { $0.kind == .popup && $0.popupTabID == tabID }, tabPredicate: { id, _ in id == tabID }, controllerProfileID: resolveProfile(profileID).controllerProfileID, notify: true)
	}

	func removeProfile(_ profileID: UUID) {
		closeWindows(matching: { $0.profileID == profileID }, tabPredicate: { $1.profileID == profileID }, controllerProfileID: profileID, notify: false)
	}

	private func closeWindows(matching predicate: (MosaicExtensionWindowAdapter) -> Bool, tabPredicate: (UUID, MosaicExtensionTabAdapter) -> Bool, controllerProfileID: UUID, notify: Bool) {
		let removed = windows.filter(predicate)
		windows.removeAll(where: predicate)
		removed.forEach { $0.stopObserving() }
		var closedTabs: [MosaicExtensionTabAdapter] = []
		for (tabID, tab) in tabsByID where tabPredicate(tabID, tab) {
			tabsByID.removeValue(forKey: tabID); openedTabIDs.remove(tabID); closedTabs.append(tab)
		}
		guard notify, let ctrl = controllerLookup(controllerProfileID) else { return }
		closedTabs.forEach { ctrl.didCloseTab($0, windowIsClosing: true) }
		removed.sorted { ($0.kind == .popup ? 0 : 1) < ($1.kind == .popup ? 0 : 1) }.forEach { ctrl.didCloseWindow($0) }
		if !removed.isEmpty || !closedTabs.isEmpty {
			if let keyPriv = windows.first(where: { $0.isPrivateNormal && $0.profileID == controllerProfileID && $0.isKeyWindow }) {
				ctrl.didFocusWindow(keyPriv)
			} else if browserHost?.extensionHostWindow()?.isKeyWindow == true {
				ctrl.didFocusWindow(windowAdapter(for: controllerProfileID))
			}
		}
	}

	func notifyWindowFocused(profileID: UUID) {
		let (controllerPID, privWin) = resolveProfile(profileID)
		controllerLookup(controllerPID)?.didFocusWindow(privWin ?? windowAdapter(for: controllerPID))
	}

	func notifyTabOpened(_ tabID: UUID, profileID: UUID) {
		guard let ctrl = controller(for: profileID), openedTabIDs.insert(tabID).inserted else { return }
		ctrl.didOpenTab(tabAdapter(for: tabID, profileID: profileID))
	}

	func notifyTabClosed(_ tabID: UUID, profileID: UUID) {
		openedTabIDs.remove(tabID)
		guard let adapter = tabsByID.removeValue(forKey: tabID), let ctrl = controller(for: profileID) else { return }
		ctrl.didCloseTab(adapter, windowIsClosing: false)
	}

	func notifyTabActivated(_ tabID: UUID, previousTabID: UUID?, profileID: UUID) {
		guard let ctrl = controller(for: profileID) else { return }
		notifyTabOpened(tabID, profileID: profileID)
		let previous = previousTabID.flatMap { tabsByID[$0] }.flatMap { $0.profileID == profileID ? $0 : nil }
		ctrl.didActivateTab(tabAdapter(for: tabID, profileID: profileID), previousActiveTab: previous)
	}

	func notifyTabChanged(_ tabID: UUID, profileID: UUID, properties: WKWebExtension.TabChangedProperties) {
		guard let tab = tabsByID[tabID], tab.profileID == profileID else { return }
		controller(for: profileID)?.didChangeTabProperties(properties, for: tab)
	}

	private func windowAdapters(for profileID: UUID, includePrivate: Bool) -> [MosaicExtensionWindowAdapter] {
		(browserHost != nil ? [windowAdapter(for: profileID)] : [])
			+ windows.filter { $0.profileID == profileID && ($0.kind == .popup || $0.isPrivate) && (includePrivate || !$0.isPrivate) }
	}

	func openWindows(for profileID: UUID, includePrivate: Bool) -> [any WKWebExtensionWindow] {
		windowAdapters(for: profileID, includePrivate: includePrivate)
	}

	func focusedWindow(for profileID: UUID, includePrivate: Bool) -> (any WKWebExtensionWindow)? {
		let visible = windows.filter { $0.profileID == profileID && (includePrivate || !$0.isPrivate) }
		return visible.first(where: { $0.kind == .popup && $0.isKeyWindow })
			?? visible.first(where: { $0.isPrivateNormal && $0.isKeyWindow })
			?? (browserHost?.extensionHostWindow() != nil ? windowAdapter(for: profileID) : nil)
	}

	func tabMeta(for tabID: UUID, profileID: UUID, url: URL?) -> [String: Any] {
		let (controllerPID, privWin) = resolveProfile(profileID)
		let popups = windows.filter { $0.profileID == controllerPID && $0.kind == .popup }
		if let popupIndex = popups.firstIndex(where: { $0.popupTabID == tabID }) {
			var meta: [String: Any] = ["isPopup": true, "popupIndex": popupIndex, "incognito": privWin != nil]
			if let url {
				meta["url"] = url.absoluteString
			}
			return meta
		}
		let host = privWin?.host ?? browserHost
		return [
			"isPopup": false,
			"tabIndex": host?.extensionTabIndex(of: tabID, for: profileID) ?? -1,
			"isActive": host?.extensionActiveTabID(for: profileID) == tabID,
			"incognito": privWin != nil,
		]
	}
}
