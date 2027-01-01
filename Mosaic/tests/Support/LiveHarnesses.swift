import os
import AppKit
import WebKit
import Network
import Testing
import WebKitSPI
import Foundation
import SQLiteData
@testable import Mosaic
import Dependencies

// MARK: - Loopback HTTP Server

final class LoopbackHTTPServer: @unchecked Sendable {
	struct Request: Sendable {
		let path: String
		let headers: [String: String]
		let raw: String
	}

	let port: UInt16
	private let listener: NWListener

	private init(listener: NWListener, port: UInt16) {
		self.listener = listener
		self.port = port
	}

	static func start(handler: @escaping @Sendable (Request) -> Data) async throws -> LoopbackHTTPServer {
		try await startStreaming { req, conn in
			let reply = handler(req)
			conn.send(content: reply, completion: .contentProcessed { _ in conn.cancel() })
		}
	}

	static func startStreaming(handler: @escaping @Sendable (Request, NWConnection) -> Void) async throws -> LoopbackHTTPServer {
		let params = NWParameters.tcp
		params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
		let listener = try NWListener(using: params)
		let queue = DispatchQueue(label: "mosaic.test.http.\(UUID().uuidString)")
		let port: UInt16 = try await withCheckedThrowingContinuation { cont in
			let resumed = OSAllocatedUnfairLock(initialState: false)
			listener.stateUpdateHandler = { state in
				switch state {
					case .ready:
						if let p = listener.port?.rawValue, resumed.withLock({ let w = $0; $0 = true; return !w }) {
							cont.resume(returning: p)
						}
					case let .failed(err):
						if resumed.withLock({ let w = $0; $0 = true; return !w }) {
							cont.resume(throwing: err)
						}
					default: break
				}
			}
			listener.newConnectionHandler = { conn in
				conn.start(queue: queue)
				conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
					let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
					let lines = raw.split(separator: "\r\n", omittingEmptySubsequences: false)
					let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
					var headers: [String: String] = [:]
					for line in lines.dropFirst() {
						guard let colon = line.firstIndex(of: ":") else { continue }
						headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
					}
					handler(Request(path: path, headers: headers, raw: raw), conn)
				}
			}
			listener.start(queue: queue)
		}
		return LoopbackHTTPServer(listener: listener, port: port)
	}

	static func response(
		status: String = "200 OK",
		contentType: String = "text/html; charset=utf-8",
		extraHeaders: [String] = [],
		body: String = ""
	) -> Data {
		let bodyData = Data(body.utf8)
		let lines = ["HTTP/1.1 \(status)", "Content-Type: \(contentType)", "Content-Length: \(bodyData.count)"] + extraHeaders + ["Connection: close"]
		return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + bodyData
	}

	func url(_ path: String = "/") -> URL {
		URL(string: "http://127.0.0.1:\(port)\(path)")!
	}

	func stop() {
		listener.cancel()
	}
}

// MARK: - WebView & Window Harnesses

@MainActor
final class KeyTestWindow: NSWindow {
	override var canBecomeKey: Bool {
		true
	}

	override var canBecomeMain: Bool {
		true
	}

	override var isKeyWindow: Bool {
		true
	}

	override var isMainWindow: Bool {
		true
	}

	override var occlusionState: NSWindow.OcclusionState {
		[.visible]
	}
}

@MainActor
func hideTestWindow(_ window: NSWindow) {
	NSApplication.shared.setActivationPolicy(.accessory)
	window.alphaValue = 0
	window.ignoresMouseEvents = true
	window.orderBack(nil)
}

@MainActor
func withActiveWindow<T>(for webView: MosaicWebView, _ body: @MainActor () async throws -> T) async throws -> T {
	let app = NSApplication.shared
	app.setActivationPolicy(.accessory)
	let sel = #selector(getter: NSApplication.isActive)
	let method = try #require(class_getInstanceMethod(NSApplication.self, sel))
	let activeBlock: @convention(block) (AnyObject) -> Bool = { _ in true }
	let originalIMP = method_setImplementation(method, imp_implementationWithBlock(activeBlock))
	defer { method_setImplementation(method, originalIMP) }

	webView.frame = NSRect(x: 0, y: 0, width: 480, height: 320)
	let window = KeyTestWindow(contentRect: NSRect(x: 80, y: 80, width: 480, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
	window.isReleasedWhenClosed = false
	window.contentView = webView
	hideTestWindow(window)
	window.makeFirstResponder(webView)
	NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: app)
	NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
	defer { window.orderOut(nil) }
	return try await body()
}

@MainActor
func withWebView<T>(
	profileID: UUID = UUID(),
	isPrivate: Bool = true,
	store: BrowserStore? = nil,
	runtime: MosaicEngineRuntime? = nil,
	downloadManager: DownloadManager = .shared,
	mounted: Bool = false,
	_ body: @MainActor (MosaicWebView, MosaicWebViewDelegate, NSView?) async throws -> T
) async throws -> T {
	let runtime = runtime ?? MosaicEngineRuntime(downloadManager: downloadManager)
	let webView = runtime.makeWebView(profileID: profileID, isPrivate: isPrivate)
	let delegate = MosaicWebViewDelegate(webView: webView, profileID: profileID, isPrivate: isPrivate, store: store, runtime: runtime)
	defer { delegate.detach(closing: true) }

	var window: NSWindow?
	var container: NSView?
	if mounted {
		let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 340), styleMask: [.titled], backing: .buffered, defer: false)
		let host = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 340))
		win.contentView = host
		host.mountAutoresizing(webView)
		window = win
		container = host
	}
	defer { window?.orderOut(nil) }
	return try await body(webView, delegate, container)
}

@MainActor
func withMainWindow<T>(
	store: BrowserStore = BrowserStore(),
	runtime: MosaicEngineRuntime? = nil,
	downloadManager: DownloadManager = .shared,
	_ body: @MainActor (MainWindowController, WebTabPool, NSWindow) async throws -> T
) async throws -> T {
	try await withTempDirectory("mosaic-win") { tempDir in
		let runtime = runtime ?? MosaicEngineRuntime(downloadManager: downloadManager)
		let pool = WebTabPool(store: store, runtime: runtime, persistence: TabStatePersistence(directoryURL: tempDir.appending(path: "state")))
		let adblock = AdblockManager(
			ruleStore: WKContentRuleListStore(url: tempDir.appending(path: "rules")),
			cacheDirectory: tempDir.appending(path: "adblock"),
			builtInLists: []
		)
		let controller = MainWindowController(store: store, pool: pool, adblockManager: adblock)
		controller.start()
		let window = try #require(controller.window)
		hideTestWindow(window)
		defer {
			controller.stop()
			for session in pool.liveSessions {
				pool.closeTab(session.tabID)
			}
			if window.isVisible {
				window.close()
			}
		}
		return try await body(controller, pool, window)
	}
}

@MainActor
func clickWebView(_ webView: MosaicWebView, at point: NSPoint = NSPoint(x: 80, y: 60)) async {
	await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
		webView.performInteraction(.click, nodeIdentifier: nil, location: NSValue(point: point), text: nil, replaceAll: false, scrollDelta: .zero) { _, _ in
			MainActor.assumeIsolated { cont.resume() }
		}
	}
}

@MainActor
extension WKWebView {
	func loadHTMLAndWait(_ html: String, baseURL: URL) async throws {
		final class NavWaiter: NSObject, WKNavigationDelegate {
			var continuation: CheckedContinuation<Void, any Error>?
			func webView(_: WKWebView, didFinish _: WKNavigation!) {
				continuation?.resume(); continuation = nil
			}

			func webView(_: WKWebView, didFail _: WKNavigation!, withError error: any Error) {
				continuation?.resume(throwing: error); continuation = nil
			}

			func webView(_: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: any Error) {
				continuation?.resume(throwing: error); continuation = nil
			}
		}
		let previous = navigationDelegate
		let waiter = NavWaiter()
		navigationDelegate = waiter
		defer { navigationDelegate = previous }
		try await withCheckedThrowingContinuation { cont in
			waiter.continuation = cont
			loadHTMLString(html, baseURL: baseURL)
		}
	}

	func js<T>(_ script: String) async throws -> T? {
		try await evaluateJavaScript(script) as? T
	}

	func asyncJS<T>(_ script: String, arguments: [String: Any] = [:]) async throws -> T? {
		try await callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .page) as? T
	}
}

// MARK: - Notifications & Extension Harnesses

@MainActor
final class TestNotificationClient: NotificationCenterClient {
	private var handlers: [String: @MainActor (String, String) -> Void] = [:]
	private(set) var authRequestCount = 0
	private(set) var deliveries: [MosaicNotificationRequest] = []
	private(set) var delivered: [String: MosaicNotificationRequest] = [:]
	private(set) var removedIDs: [String] = []

	func registerHandler(prefix: String, handler: @escaping @MainActor (String, String) -> Void) {
		handlers[prefix] = handler
	}

	func requestAuthorizationIfNeeded() async {
		authRequestCount += 1
	}

	func isAuthorized() async -> Bool {
		true
	}

	func deliver(_ request: MosaicNotificationRequest) async throws {
		deliveries.append(request)
		delivered[request.identifier] = request
	}

	func remove(identifiers: [String]) {
		removedIDs.append(contentsOf: identifiers)
		identifiers.forEach { delivered.removeValue(forKey: $0) }
	}

	func simulateAction(_ actionID: String, identifier: String) {
		for (prefix, handler) in handlers where identifier.hasPrefix(prefix) {
			handler(identifier, actionID)
			return
		}
	}
}

@MainActor
final class TestExtensionTabHost: ExtensionBrowserHost {
	let profileID: UUID
	var hostWindow: NSWindow?
	var tabIDs: [UUID]
	var activeTabID: UUID?
	var webViews: [UUID: WKWebView] = [:]
	var urls: [UUID: URL] = [:]
	var onOpenTab: ((URL?, UUID) -> UUID?)?

	init(profileID: UUID, tabID: UUID = UUID()) {
		self.profileID = profileID
		tabIDs = [tabID]
		activeTabID = tabID
	}

	func extensionHostWindow() -> NSWindow? {
		hostWindow
	}

	func extensionTabIDs(for pid: UUID) -> [UUID] {
		pid == profileID ? tabIDs : []
	}

	func extensionActiveTabID(for pid: UUID) -> UUID? {
		pid == profileID ? activeTabID : nil
	}

	func extensionWebView(for id: UUID) -> WKWebView? {
		webViews[id]
	}

	func extensionTabInfo(for id: UUID) -> ExtensionTabInfo? {
		ExtensionTabInfo(title: "Test Tab", urlString: urls[id]?.absoluteString ?? "https://auth.example/private", isPinned: false, isPlayingAudio: false, isMuted: false, isLoading: false)
	}

	func extensionOpenTab(url: URL?, profileID: UUID, activate _: Bool, pinned _: Bool) -> UUID? {
		onOpenTab?(url, profileID)
	}

	func extensionActivateTab(_: UUID) {}
	func extensionCloseTab(_: UUID) {}
	func extensionSetPinned(_: Bool, tabID _: UUID) {}
	func extensionSetMuted(_: Bool, tabID _: UUID) {}
	func extensionLoadURL(_: URL, in _: UUID) {}
	func extensionPopupAnchor(for _: UUID) -> NSView? {
		nil
	}
}

@MainActor
struct ExtensionContext {
	let manager: ExtensionManager
	let record: InstalledExtension
	let profileID: UUID
	let notifications: TestNotificationClient
	let dataStore: WKWebsiteDataStore

	var controller: WKWebExtensionController {
		manager.controller(for: profileID)
	}

	var wkContext: WKWebExtensionContext? {
		controller.extensionContexts.first { $0.uniqueIdentifier == record.id.uuidString }
	}

	func notificationKey(_ id: String) -> String {
		ExtensionCompatBridge.systemNotificationID(record.id, id)
	}

	func waitForNotification(_ id: String, errorID: String? = "err", timeout: Duration = .seconds(15)) async throws -> MosaicNotificationRequest {
		let okKey = notificationKey(id)
		let errKey = errorID.map { notificationKey($0) }
		_ = await eventually(timeout: timeout) {
			notifications.delivered[okKey] != nil || (errKey.flatMap { notifications.delivered[$0] } != nil)
		}
		if let errKey, let err = notifications.delivered[errKey] {
			Issue.record("Worker error: \(err.body)")
		}
		return try #require(notifications.delivered[okKey])
	}
}

enum ExtensionHarness {
	static func writeFiles(_ files: [String: String], to directory: URL) throws {
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		for (relativePath, content) in files {
			let dest = directory.appending(path: relativePath)
			try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
			try Data(content.utf8).write(to: dest)
		}
	}

	static func seededProfileID() async throws -> UUID {
		@Dependency(\.defaultDatabase) var database
		return try #require(try await database.read { try Profile.fetchOne($0)?.id })
	}

	@MainActor
	static func withUnpacked<T>(
		files: [String: String],
		downloadManager: DownloadManager? = nil,
		dataStore: WKWebsiteDataStore = .nonPersistent(),
		browserHost: (any ExtensionBrowserHost)? = nil,
		_ body: @MainActor (ExtensionContext) async throws -> T
	) async throws -> T {
		try await withTempDirectory("mosaic-ext") { root in
			let src = root.appending(path: "src", directoryHint: .isDirectory)
			try writeFiles(files, to: src)
			let profileID = try await seededProfileID()
			let notifications = TestNotificationClient()
			let manager = ExtensionManager(storageRoot: root.appending(path: "store"), downloadManager: downloadManager, notifications: notifications)
			manager.dataStoreProvider = { _ in dataStore }
			manager.browserHost = browserHost
			let record = try await manager.installUnpacked(from: src, profileID: profileID)
			let ctx = ExtensionContext(manager: manager, record: record, profileID: profileID, notifications: notifications, dataStore: dataStore)
			defer { withExtendedLifetime((downloadManager, browserHost)) {} }
			do {
				let result = try await body(ctx)
				await manager.uninstall(record.id)
				return result
			} catch {
				await manager.uninstall(record.id)
				throw error
			}
		}
	}

	/// Runs `probeSnippet` (which must define `async function runChecks(isSW)`) in BOTH the extension page and service worker.
	@MainActor
	static func evalInPageAndWorker(
		manifest: String,
		probeSnippet: String,
		dataStore: WKWebsiteDataStore = .nonPersistent(),
		beforeRun: (@MainActor (ExtensionContext, WKWebExtensionContext) async throws -> Void)? = nil
	) async throws -> (page: [String: Any], sw: [String: Any]) {
		try await withUnpacked(files: [
			"manifest.json": manifest,
			"bg.js": """
			\(probeSnippet)
			chrome.runtime.onMessage.addListener((m, _s, r) => {
			  if (m?.type === 'run') {
			    runChecks(true).then(res => r({ ok: true, res }), e => r({ ok: false, err: String(e) }));
			    return true;
			  }
			});
			""",
			"options.html": #"<!doctype html><html><body><script src="options.js"></script></body></html>"#,
			"options.js": """
			\(probeSnippet)
			globalThis.runAll = async () => ({ page: await runChecks(false), sw: await chrome.runtime.sendMessage({ type: 'run' }) });
			""",
		], dataStore: dataStore) { ext in
			let ctx = try #require(ext.wkContext)
			try await beforeRun?(ext, ctx)
			try await ctx.loadBackgroundContent()
			let webView = try WKWebView(frame: .zero, configuration: #require(ctx.webViewConfiguration))
			webView.load(URLRequest(url: ctx.baseURL.appending(path: "options.html")))
			#expect(await eventually { (try? await webView.asyncJS("return typeof globalThis.runAll === 'function';")) as Bool? == true })

			let raw: String = try #require(try await webView.asyncJS("return JSON.stringify(await globalThis.runAll());"))
			let decoded = try #require(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
			let page = try #require(decoded["page"] as? [String: Any])
			let swEnvelope = try #require(decoded["sw"] as? [String: Any])
			#expect(swEnvelope["ok"] as? Bool == true, "SW error: \(swEnvelope["err"] ?? "")")
			let sw = try #require(swEnvelope["res"] as? [String: Any])
			#expect(ctx.errors.isEmpty && ext.manager.runtimeErrors[ext.record.id] == nil)
			return (page, sw)
		}
	}
}

@MainActor
extension NSView {
	var recursiveSubviews: [NSView] {
		subviews + subviews.flatMap(\.recursiveSubviews)
	}
}
