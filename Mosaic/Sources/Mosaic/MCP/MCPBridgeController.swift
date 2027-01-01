import MCP
import AppKit
import WebKit
import ImageIO
import WebKitSPI
import Foundation
import Observation
import UniformTypeIdentifiers

@MainActor
protocol MCPBrowserHost: AnyObject {
	func mcpLiveWebView(for tabID: UUID) -> WKWebView?
	func mcpReadyWebView(for tabID: UUID) async -> WKWebView?
	func mcpDataStore(spaceID: UUID?) -> WKWebsiteDataStore?
	func mcpOpenAgentTab(url: URL, spaceID: UUID?) -> TabRecord?
	func mcpNavigateTab(_ tabID: UUID, to url: URL)
	func mcpCloseTab(_ tabID: UUID)
	func mcpFocusTab(_ tabID: UUID)
}

extension MCPBrowserHost {
	func mcpFocusTab(_: UUID) {}
}

extension Value {
	static func fromAny(_ raw: Any?) -> Value {
		switch raw {
			case nil, is NSNull: .null
			case let num as NSNumber where CFGetTypeID(num) == CFBooleanGetTypeID(): .bool(num.boolValue)
			case let i as Int: .int(i)
			case let d as Double: .double(d)
			case let s as String: .string(s)
			case let a as [Any]: .array(a.map(fromAny))
			case let o as [String: Any]: .object(o.mapValues(fromAny))
			case let other?: .string(String(describing: other))
		}
	}
}

enum MCPToolCatalog: Sendable {
	private static let readOnly = Tool.Annotations(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
	private static let readOnlyOpenWorld = Tool.Annotations(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: true)
	private static let mutating = Tool.Annotations(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)
	private static let destructive = Tool.Annotations(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true)

	private static let diffSuffix = " and return an updated snapshot."
	private static let uidProp = ("string", "Numeric uid from snapshot (e.g. \"42\" for uid=42).")
	private static let targetProps: [String: (String, String)] = [
		"nodeID": uidProp,
	]

	static let all: [Tool] = [
		tool("list_spaces", "List spaces in Mosaic.", annotations: readOnly),
		tool("list_tabs", "List open tabs. Tab tools only operate on tabs with owner \"agent\".", ["spaceID": ("string", "Optional Space UUID filter.")], annotations: readOnly),
		tabTool("text", "Extract visible page text.", annotations: readOnly),
		tabTool("snapshot", "Extract a structured page snapshot with URLs, accessibility attributes, and interactive node identifiers (uid=<N>).", annotations: readOnly),
		tabTool("screenshot", "Capture a PNG screenshot of an agent-owned tab.", ["maxWidth": ("number", "Optional maximum screenshot width in points.")], annotations: readOnly),
		tool(
			"fetch",
			"Fetch a URL using the user's browser session without creating a tab.",
			[
				"url": ("string", "URL to fetch."),
				"spaceID": ("string", "Optional Space UUID whose session cookies to use (defaults to the user's currently active Space)."),
			],
			required: ["url"], annotations: readOnlyOpenWorld
		),
		tool(
			"open",
			"Open a new agent tab, wait for it to load, and return its snapshot.",
			[
				"url": ("string", "URL to open."),
				"spaceID": ("string", "Optional target Space UUID (defaults to the user's currently active Space)."),
			],
			required: ["url"], annotations: mutating
		),
		tabTool(
			"navigate",
			"Navigate an agent tab to a URL, wait for it to load, and return its snapshot.",
			["url": ("string", "Destination URL.")],
			required: ["url"], annotations: mutating
		),
		tabTool("click", "Click an element by nodeID or viewport coordinates (x, y)" + diffSuffix, targetProps, annotations: destructive),
		tabTool(
			"type", "Input text into an element by nodeID or the focused element" + diffSuffix,
			["text": ("string", "Text to enter."), "nodeID": uidProp, "replaceAll": ("boolean", "Replace existing value before typing (default false).")],
			required: ["text"], annotations: destructive
		),
		tabTool(
			"choose", "Select an option in a native <select> or custom dropdown by nodeID and option text/value" + diffSuffix,
			["nodeID": uidProp, "option": ("string", "Option label or value to select.")],
			required: ["nodeID", "option"], annotations: destructive
		),
		tabTool(
			"press", "Send a real key press (e.g. \"Enter\", \"Escape\", \"Tab\", \"ArrowDown\", \"Cmd+a\", \"Shift+Enter\") to the focused element or an optional nodeID" + diffSuffix,
			["key": ("string", "Key name or modifier chord."), "nodeID": ("string", "Optional numeric uid from snapshot to focus before pressing.")],
			required: ["key"], annotations: destructive
		),
		tabTool("hover", "Hover over an element by nodeID or viewport coordinates (x, y)" + diffSuffix, targetProps, annotations: mutating),
		tabTool(
			"drag", "Drag from a source element or viewport point to a target element or viewport point" + diffSuffix,
			[
				"fromNodeID": ("string", "Source numeric uid from snapshot."),
				"fromX": ("number", "Source viewport X coordinate (used when fromNodeID is omitted)."),
				"fromY": ("number", "Source viewport Y coordinate (used when fromNodeID is omitted)."),
				"toNodeID": ("string", "Target numeric uid from snapshot."),
				"toX": ("number", "Target viewport X coordinate (used when toNodeID is omitted)."),
				"toY": ("number", "Target viewport Y coordinate (used when toNodeID is omitted)."),
			],
			annotations: destructive
		),
		tabTool(
			"scroll", "Scroll the page or a specific element by (deltaX, deltaY) (+deltaY down, +deltaX right), or scroll nodeID into view when deltas are omitted" + diffSuffix,
			[
				"deltaX": ("number", "Optional horizontal scroll delta in points (+right, -left)."),
				"deltaY": ("number", "Optional vertical scroll delta in points (+down, -up)."),
				"nodeID": ("string", "Optional numeric uid from snapshot (e.g. \"42\" for uid=42)."),
			],
			annotations: mutating
		),
		tabTool(
			"dialog", "Answer an open JavaScript page dialog (alert, confirm, prompt, or beforeunload)" + diffSuffix,
			[
				"accept": ("boolean", "true to accept/OK/leave; false to cancel/dismiss/stay."),
				"text": ("string", "Optional response text for prompt dialogs when accept is true."),
			],
			required: ["accept"], annotations: destructive
		),
		tabTool(
			"upload", "Upload a local file to a file input, upload button, or dropzone by nodeID" + diffSuffix,
			["nodeID": uidProp, "path": ("string", "Absolute (or ~/...) local path to the file to upload.")],
			required: ["nodeID", "path"], annotations: destructive
		),
		tabTool(
			"start_download", "Click a download link or button by nodeID or viewport coordinates (x, y) and wait for the download to start, returning its downloadID and status.",
			targetProps, annotations: destructive
		),
		tool(
			"get_download_progress", "Get the current status, progress, or saved file path of a download started in Mosaic.",
			["downloadID": ("string", "Download ID returned by start_download.")],
			required: ["downloadID"], annotations: readOnly
		),
		tabTool(
			"handoff", "Ask the user to temporarily take over an agent tab. The user is notified and takes over the tab temporarily, and you get control back right after.",
			[
				"reason": ("string", "Short title explaining why you need the user (shown in the notification and handoff banner)."),
				"description": ("string", "Instructions for what the user should do before clicking Done."),
			],
			required: ["reason", "description"], annotations: mutating
		),
		tabTool("show", "Upgrade an agent-owned tab into a normal user tab in the sidebar without focusing it.", annotations: mutating),
		tabTool("close", "Close an agent-owned tab (user tabs cannot be closed).", annotations: destructive),
		tabTool(
			"eval", "Evaluate JavaScript inside an isolated WKContentWorld on an agent-owned tab.",
			["script": ("string", "JavaScript expression or body to evaluate.")],
			required: ["script"], annotations: destructive
		),
	]

	private static func tabTool(
		_ name: String, _ description: String, _ extra: [String: (String, String)] = [:],
		required: [String] = [], annotations: Tool.Annotations = nil
	) -> Tool {
		var props = extra
		props["tabID"] = ("string", "Target agent-owned tab UUID.")
		return tool(name, description, props, required: ["tabID"] + required, annotations: annotations)
	}

	private static func tool(
		_ name: String, _ description: String, _ properties: [String: (String, String)] = [:],
		required: [String] = [], annotations: Tool.Annotations = nil
	) -> Tool {
		var schema: [String: Value] = [
			"type": "object",
			"properties": .object(properties.mapValues { .object(["type": .string($0.0), "description": .string($0.1)]) }),
		]
		if !required.isEmpty {
			schema["required"] = .array(required.map(Value.string))
		}
		return Tool(name: name, description: description, inputSchema: .object(schema), annotations: annotations)
	}
}

@MainActor
@Observable
final class MCPBridgeController {
	private static let maxFetchBytes = 1024 * 1024
	private static let maxUploadBytes: Int64 = 100 * 1024 * 1024

	private(set) var isRunning = false
	private(set) var activeSocketPath: String?
	private(set) var lastError: String?

	let store: BrowserStore
	let downloadManager: DownloadManager
	let trustStore: MCPClientTrustStore
	let handoffStore: MCPHandoffStore

	@ObservationIgnored weak var host: (any MCPBrowserHost)?
	@ObservationIgnored let snapshotCache: MCPSnapshotCache
	@ObservationIgnored let dialogStore = MCPDialogStore()
	@ObservationIgnored var downloadStartTimeout: Duration = .seconds(10)
	@ObservationIgnored var handoffTimeout: Duration = MCPHandoffStore.defaultWaitTimeout
	@ObservationIgnored private let socketPath: String
	@ObservationIgnored private var server: MCPUnixServer?
	@ObservationIgnored private var fetchSession: URLSession?
	@ObservationIgnored private var prewarmTask: Task<Void, Never>?
	@ObservationIgnored private let isolatedWorld = WKContentWorld.world(name: "build.miguel.Mosaic.mcp")

	init(
		store: BrowserStore,
		downloadManager: DownloadManager = .shared,
		socketPath: String = MCPUnixServer.defaultSocketPath,
		trustStorage: MCPClientTrustStore.Storage = .keychain(),
		snapshotCache: MCPSnapshotCache = MCPSnapshotCache(),
		notifications: (any NotificationCenterClient)? = nil
	) {
		self.store = store
		self.downloadManager = downloadManager
		self.socketPath = socketPath
		trustStore = MCPClientTrustStore(storage: trustStorage)
		self.snapshotCache = snapshotCache
		handoffStore = MCPHandoffStore(notifications: notifications)
		handoffStore.onFocusTab = { [weak self] tabID in self?.host?.mcpFocusTab(tabID) }
	}

	var activeConnectionCount: Int {
		server?.activeConnectionCount ?? 0
	}

	var mcpExecutablePath: String {
		if let path = Bundle.main.executablePath, path.hasSuffix("/Contents/MacOS/Mosaic") {
			return path
		}
		return "/Applications/Mosaic.app/Contents/MacOS/Mosaic"
	}

	func start() {
		guard !isRunning else { return }
		lastError = nil
		let unixServer = MCPUnixServer(
			socketPath: socketPath,
			onAuthorize: { [weak self] caller in
				guard let self else { return false }
				return await self.trustStore.authorize(caller: caller)
			},
			onCallTool: { [weak self] params, caller in
				guard let self else { return Self.errorResult("server stopped") }
				return await self.callTool(name: params.name, arguments: params.arguments, callerName: caller.resolvedAgentName)
			}
		)
		do {
			activeSocketPath = try unixServer.start()
			server = unixServer
			isRunning = true
			if prewarmTask == nil {
				prewarmTask = Task { @MainActor [weak self] in
					await WKWebView.prewarmTextExtractionIfNeeded()
					self?.prewarmTask = nil
				}
			}
		} catch {
			unixServer.stop()
			lastError = error.localizedDescription
		}
	}

	func stop() {
		prewarmTask?.cancel()
		prewarmTask = nil
		server?.stop()
		server = nil
		fetchSession?.invalidateAndCancel()
		fetchSession = nil
		activeSocketPath = nil
		isRunning = false
		snapshotCache.clearAll()
		dialogStore.dismissAll()
		handoffStore.cancelAll()
	}

	func revokeClientGrant(key: MCPClientTrustKey) {
		trustStore.revoke(key: key)
		server?.disconnect { $0.trustKey == key }
	}

	func revokeAllClientGrants() {
		trustStore.revokeAll()
		server?.disconnect { _ in true }
	}

	func notifyTabNavigated(tabID: UUID, url: URL?) {
		snapshotCache.invalidateIfURLChanged(tabID: tabID, newURL: url)
	}

	func notifyTabClosed(tabID: UUID) {
		handoffStore.cancel(tabID: tabID)
		notifyTabReset(tabID: tabID)
	}

	func notifyTabReset(tabID: UUID) {
		snapshotCache.invalidate(tabID: tabID)
		dialogStore.dismiss(tabID: tabID)
	}

	func clearSnapshotCache() {
		snapshotCache.clearAll()
	}

	func interceptPageDialog(tabID: UUID, isAgentTab: Bool, request: PageDialogRequest) async -> PageDialogResponse? {
		guard !handoffStore.isHandedOff(tabID) else { return nil }
		guard isAgentTab || dialogStore.isWatching(tabID: tabID) else { return nil }
		return await dialogStore.park(tabID: tabID, request: request)
	}

	func clientConfigSnippet() -> String {
		Self.encodeJSON([
			"mcpServers": [
				"mosaic": [
					"command": .string(mcpExecutablePath),
					"args": .array([.string("--mcp")]),
				],
			],
		], pretty: true)
	}

	private nonisolated static func encodeJSON(_ value: Value, pretty: Bool = false) -> String {
		let encoder = JSONEncoder()
		encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
		return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
	}

	private nonisolated static func jsonResult(_ value: Value) -> CallTool.Result {
		.init(content: [.text(text: encodeJSON(value), annotations: nil, _meta: nil)])
	}

	private nonisolated static func errorResult(_ message: String) -> CallTool.Result {
		.init(content: [.text(text: message, annotations: nil, _meta: nil)], isError: true)
	}

	func callTool(name: String, arguments: [String: Value]? = nil, callerName: String? = nil) async -> CallTool.Result {
		await PerformanceMonitor.shared.measure("mcp.tool") {
			let params = arguments ?? [:]
			var trackedTabID: UUID?
			if let targetTab = params["tabID"]?.stringValue.flatMap(UUID.init(uuidString:)).flatMap({ store.tabs[id: $0] }),
			   targetTab.kind == .agent,
			   let status = activityStatus(tool: name, params: params, tab: targetTab)
			{
				store.beginAgentActivity(tabID: targetTab.id, status: status, agentName: callerName)
				trackedTabID = targetTab.id
			}
			defer {
				if let trackedTabID {
					store.endAgentActivity(tabID: trackedTabID)
				}
			}
			do {
				guard let host else { throw MCPToolError(message: "browser host unavailable") }
				return try await dispatch(name: name, params: params, host: host, callerName: callerName)
			} catch {
				return Self.errorResult(error.localizedDescription)
			}
		} fields: { result in
			["tool": name, "is_error": result.isError == true]
		}
	}

	private func activityStatus(tool: String, params: [String: Value], tab: TabRecord) -> String? {
		let hostLabel = URLResolver.displayHost(for: tab.url).nonEmptyTrimmed ?? "page"
		return switch tool {
			case "text", "snapshot": "Reading \(hostLabel)…"
			case "screenshot": "Capturing \(hostLabel)…"
			case "navigate": "Navigating to \((params["url"]?.stringValue.map(URLResolver.displayHost(for:))?.nonEmptyTrimmed) ?? hostLabel)…"
			case "click": "Clicking on \(hostLabel)…"
			case "type": "Typing on \(hostLabel)…"
			case "choose": "Selecting option on \(hostLabel)…"
			case "press": "Pressing key on \(hostLabel)…"
			case "hover": "Hovering on \(hostLabel)…"
			case "drag": "Dragging on \(hostLabel)…"
			case "scroll": "Scrolling \(hostLabel)…"
			case "dialog": "Answering dialog on \(hostLabel)…"
			case "upload": "Uploading to \(hostLabel)…"
			case "start_download": "Downloading from \(hostLabel)…"
			case "handoff": params["reason"]?.stringValue?.nonEmptyTrimmed ?? "Waiting for you…"
			case "eval": "Running script on \(hostLabel)…"
			default: nil
		}
	}

	private func dispatch(name: String, params: [String: Value], host: any MCPBrowserHost, callerName: String?) async throws -> CallTool.Result {
		if name == "screenshot" {
			return try await handleScreenshot(params, host: host)
		}
		let payload: Value = switch name {
			case "list_spaces":
				[
					"active": store.activeSpaceID.map { .string($0.uuidString) } ?? .null,
					"spaces": .array(store.spaces.map {
						["id": .string($0.id.uuidString), "name": .string($0.name), "profileID": .string($0.profileID.uuidString)]
					}),
				]
			case "list_tabs": try handleListTabs(params)
			case "text": try await handleExtract(params, includeStructure: false, host: host)
			case "snapshot": try await handleExtract(params, includeStructure: true, host: host)
			case "fetch": try await handleFetch(params, host: host)
			case "open": try await handleOpen(params, host: host, callerName: callerName)
			case "navigate": try await handleNavigate(params, host: host)
			case "click": try await handleNativeInteraction(params, action: .click, host: host)
			case "type": try await handleNativeInteraction(params, action: .textInput, host: host)
			case "hover": try await handleNativeInteraction(params, action: .hover, host: host)
			case "scroll": try await handleNativeInteraction(params, action: .scroll, host: host)
			case "choose": try await handleChoose(params, host: host)
			case "press": try await handlePress(params, host: host)
			case "drag": try await handleDrag(params, host: host)
			case "dialog": try await handleDialog(params, host: host)
			case "upload": try await handleUpload(params, host: host)
			case "start_download": try await handleStartDownload(params, host: host)
			case "get_download_progress": try handleGetDownloadProgress(params)
			case "handoff": try await handleHandoff(params, host: host, callerName: callerName)
			case "show": try handleShow(params)
			case "close": try handleClose(params, host: host)
			case "eval": try await handleEval(params, host: host)
			default: throw MCPToolError(message: "unknown method: \(name)")
		}
		return Self.jsonResult(payload)
	}

	// MARK: - Tabs & Navigation

	private func handleListTabs(_ params: [String: Value]) throws -> Value {
		let filterSpace = try optionalSpaceID(from: params)
		let space = filterSpace.flatMap { store.spaces[id: $0] }
		let fetchedTabs = store.tabs.filter { space.map($0.belongs) ?? (filterSpace == nil) }
		let activeID = store.activeTabID.flatMap { id in fetchedTabs.contains { $0.id == id } ? id : nil }
		return [
			"activeTab": activeID.map { .string($0.uuidString) } ?? .null,
			"tabs": .array(fetchedTabs.map { tab in
				var item: [String: Value] = [
					"id": .string(tab.id.uuidString),
					"url": .string(tab.url),
					"title": .string(tab.displayTitle),
					"owner": .string(tab.kind == .agent ? "agent" : "user"),
					"lastVisitedAt": .string(tab.lastActiveAt.formatted(.iso8601)),
				]
				if let spaceID = tab.spaceID, tab.kind != .favorite {
					item["spaceID"] = .string(spaceID.uuidString)
				} else {
					item["profileID"] = .string(tab.profileID.uuidString)
				}
				if handoffStore.isHandedOff(tab.id) {
					item["handedOff"] = true
				}
				return .object(item)
			}),
		]
	}

	private func handleOpen(_ params: [String: Value], host: any MCPBrowserHost, callerName: String?) async throws -> Value {
		let url = try requireWebURL(params)
		let spaceID = try optionalSpaceID(from: params)
		guard let created = host.mcpOpenAgentTab(url: url, spaceID: spaceID) else {
			throw MCPToolError(message: "failed to open tab")
		}
		let hostLabel = URLResolver.displayHost(for: created.url).nonEmptyTrimmed ?? "page"
		store.beginAgentActivity(tabID: created.id, status: "Opening \(hostLabel)…", agentName: callerName)
		defer { store.endAgentActivity(tabID: created.id) }
		var result: [String: Value] = [
			"tabID": .string(created.id.uuidString),
			"spaceID": created.spaceID.map { .string($0.uuidString) } ?? .null,
		]
		switch try await captureLoadedSnapshot(tabID: created.id, fallbackURL: url, host: host) {
			case let .dialog(req):
				result["snapshot"] = .null
				result["dialog"] = req.mcpValue
			case let .ready(snapshot, webView, _):
				result["snapshot"] = snapshot.map(Value.string) ?? .null
				attachLoadStatus(from: webView, to: &result)
		}
		return .object(result)
	}

	private func handleNavigate(_ params: [String: Value], host: any MCPBrowserHost) async throws -> Value {
		let tab = try requireTab(params)
		let url = try requireWebURL(params)
		try requireNoPendingDialog(for: tab.id)
		snapshotCache.invalidate(tabID: tab.id)
		host.mcpNavigateTab(tab.id, to: url)
		switch try await captureLoadedSnapshot(tabID: tab.id, fallbackURL: url, host: host) {
			case let .dialog(req):
				return ["navigated": false, "snapshot": .null, "dialog": req.mcpValue]
			case let .ready(snapshot, webView, finalURL):
				var result: [String: Value] = [
					"navigated": true,
					"url": .string(finalURL.absoluteString),
					"snapshot": snapshot.map(Value.string) ?? .null,
				]
				attachLoadStatus(from: webView, to: &result)
				return .object(result)
		}
	}

	private func handleShow(_ params: [String: Value]) throws -> Value {
		let tab = try requireTab(params)
		guard let promoted = store.promoteAgentTab(tab.id) else {
			throw MCPToolError(message: "failed to show tab")
		}
		notifyTabReset(tabID: tab.id)
		return [
			"shown": true,
			"tabID": .string(promoted.id.uuidString),
			"spaceID": promoted.spaceID.map { .string($0.uuidString) } ?? .null,
		]
	}

	private func handleClose(_ params: [String: Value], host: any MCPBrowserHost) throws -> Value {
		let tab = try requireTab(params)
		host.mcpCloseTab(tab.id)
		notifyTabClosed(tabID: tab.id)
		return ["closed": true]
	}

	private func handleEval(_ params: [String: Value], host: any MCPBrowserHost) async throws -> Value {
		guard let script = params["script"]?.stringValue, !script.isEmpty else { throw MCPToolError(message: "missing script") }
		let (tab, webView) = try await readyTabWebView(params, host: host, unavailableMessage: "web view unavailable")
		switch try await dialogStore.race(tabID: tab.id, operation: {
			Value.fromAny(try await webView.evaluateJavaScript(script, in: nil, contentWorld: self.isolatedWorld))
		}) {
			case let .value(value): return ["value": value]
			case let .dialog(req): return ["value": .null, "dialog": req.mcpValue]
		}
	}

	// MARK: - Fetch, Extract & Screenshot

	private func handleFetch(_ params: [String: Value], host: any MCPBrowserHost) async throws -> Value {
		let url = try requireWebURL(params)
		let spaceID = try optionalSpaceID(from: params)
		guard let dataStore = host.mcpDataStore(spaceID: spaceID) else {
			throw MCPToolError(message: spaceID == nil ? "no active space" : "space not found")
		}
		let cookieStore = dataStore.httpCookieStore
		var request = URLRequest(url: url)
		request.httpMethod = "GET"
		request.setValue(ExtensionCompatBridge.defaultBrowserUserAgent, forHTTPHeaderField: "User-Agent")
		ExtensionCompatBridge.applyCookies(await cookieStore.allCookies(), for: url, to: &request)

		let delegate = FetchRedirectDelegate { _, response, nextRequest in
			await ExtensionCompatBridge.redirectRequest(from: response, to: nextRequest, cookieStore: cookieStore)
		}
		let session = fetchSession ?? {
			let s = ExtensionCompatBridge.makeCookielessFetchSession()
			fetchSession = s
			return s
		}()

		let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
		var completed = false
		defer {
			if !completed {
				bytes.task.cancel()
			}
		}
		guard let http = response as? HTTPURLResponse else { throw MCPToolError(message: "non-HTTP response") }

		var data = Data()
		if http.expectedContentLength > 0 {
			data.reserveCapacity(min(Int(http.expectedContentLength), Self.maxFetchBytes))
		}
		var truncated = false
		for try await byte in bytes {
			if data.count >= Self.maxFetchBytes {
				truncated = true
				break
			}
			data.append(byte)
		}
		if !truncated {
			completed = true
		}

		let contentType = http.value(forHTTPHeaderField: "Content-Type")
		var result: [String: Value] = ["status": .int(http.statusCode), "url": .string((http.url ?? url).absoluteString)]
		if let contentType, !contentType.isEmpty {
			result["contentType"] = .string(contentType)
		}
		if let text = String(data: data, encoding: .utf8) {
			result["body"] = .string(text)
		} else if truncated, Self.isTextContentType(contentType) {
			result["body"] = .string(String(decoding: data, as: UTF8.self))
		} else if Self.isTextContentType(contentType), let latin1 = String(data: data, encoding: .isoLatin1) {
			result["body"] = .string(latin1)
		} else {
			result["bodyBase64"] = .string(data.base64EncodedString())
		}
		if truncated {
			result["truncated"] = true
		}
		return .object(result)
	}

	private nonisolated static func isTextContentType(_ contentType: String?) -> Bool {
		guard let mime = contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
		return mime.hasPrefix("text/") || mime.contains("json") || mime.contains("xml") || mime.contains("javascript")
	}

	private func handleExtract(_ params: [String: Value], includeStructure: Bool, host: any MCPBrowserHost) async throws -> Value {
		let tab = try requireTab(params)
		let key = includeStructure ? "snapshot" : "text"
		let outcome = try await dialogStore.race(tabID: tab.id, operation: {
			guard let webView = await host.mcpReadyWebView(for: tab.id) else { throw MCPToolError(message: "tab not found") }
			guard !Task.isCancelled else { return "" }
			guard let text = await webView.extractPageText(includeStructure: includeStructure) else {
				throw MCPToolError(message: includeStructure ? "snapshot unavailable" : "text extraction unavailable")
			}
			return text
		})
		let live = host.mcpLiveWebView(for: tab.id)
		let urlString = live?.url?.absoluteString ?? tab.url
		var result: [String: Value] = [
			"tabID": .string(tab.id.uuidString),
			"title": .string(live?.title ?? tab.title),
			"url": .string(urlString),
		]
		switch outcome {
			case let .dialog(req):
				result[key] = .null
				result["dialog"] = req.mcpValue
			case let .value(text):
				if includeStructure {
					snapshotCache.store(tabID: tab.id, url: urlString, snapshot: text)
				}
				result[key] = .string(text)
		}
		return .object(result)
	}

	private func handleScreenshot(_ params: [String: Value], host: any MCPBrowserHost) async throws -> CallTool.Result {
		let tab = try requireTab(params)
		let maxWidth = params.double("maxWidth")
		switch try await dialogStore.race(tabID: tab.id, operation: {
			guard let webView = await host.mcpReadyWebView(for: tab.id) else { throw MCPToolError(message: "tab not found") }
			let config = WKSnapshotConfiguration()
			if let maxWidth, maxWidth > 0 {
				config.snapshotWidth = NSNumber(value: min(maxWidth, 2400))
			}
			let image = try await webView.takeSnapshot(configuration: config)
			guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
			      let pngBase64 = await Task.detached(priority: .userInitiated, operation: {
			      	let data = NSMutableData()
			      	guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return nil as String? }
			      	CGImageDestinationAddImage(dest, cgImage, nil)
			      	guard CGImageDestinationFinalize(dest) else { return nil }
			      	return (data as Data).base64EncodedString()
			      }).value
			else { throw MCPToolError(message: "PNG encoding failed") }
			return pngBase64
		}) {
			case let .dialog(req): return Self.jsonResult(["screenshot": .null, "dialog": req.mcpValue])
			case let .value(base64): return .init(content: [.image(data: base64, mimeType: "image/png", annotations: nil, _meta: nil)])
		}
	}

	// MARK: - Interactive Tools, Downloads & Handoff

	private func handleNativeInteraction(
		_ params: [String: Value], action: MosaicTextExtractionAction, host: any MCPBrowserHost
	) async throws -> Value {
		let nodeID = params.nodeID("nodeID")
		let text = params["text"]?.stringValue
		let replaceAll = params["replaceAll"]?.boolValue ?? false
		let pointValue = params.point(x: "x", y: "y").map { NSValue(point: $0) }
		let scrollDelta = CGSize(width: params.double("deltaX") ?? 0, height: params.double("deltaY") ?? 0)
		if action == .scroll, scrollDelta == .zero, nodeID == nil {
			throw MCPToolError(message: "provide deltaX/deltaY or nodeID")
		}
		let fallbackLabel =
			switch action {
				case .click: "Click \(nodeID ?? "coordinates")"
				case .textInput: "Type text into \(nodeID ?? "focused element")"
				case .hover: "Hover \(nodeID ?? "coordinates")"
				case .scroll:
					scrollDelta == .zero ? "Scroll element \(nodeID ?? "") into view" : "Scroll page (\(Int(scrollDelta.width)), \(Int(scrollDelta.height)))"
				default: "Interact with page"
			}
		return try await runInteraction(
			params, host: host, fallbackSummary: fallbackLabel,
			settleDelay: action == .scroll ? .milliseconds(200) : nil
		) { webView in
			if action == .scroll, scrollDelta == .zero, let nodeID {
				return try await webView.scrollNodeIntoView(nodeID: nodeID)
			}
			let (err, summary) = await webView.performInteraction(
				action, nodeIdentifier: nodeID, location: pointValue, text: text, replaceAll: replaceAll, scrollDelta: scrollDelta
			)
			if let err { throw MCPToolError(message: err) }
			return summary ?? fallbackLabel
		}
	}

	private func handleChoose(_ params: [String: Value], host: any MCPBrowserHost) async throws -> Value {
		guard let nodeID = params.nodeID("nodeID") else { throw MCPToolError(message: "missing nodeID") }
		guard let option = params["option"]?.stringValue, !option.isEmpty else { throw MCPToolError(message: "missing option") }
		return try await runInteraction(params, host: host, fallbackSummary: "Select \"\(option)\" on element \(nodeID)") {
			try await $0.chooseOption(option, nodeID: nodeID)
		}
	}

	private func handlePress(_ params: [String: Value], host: any MCPBrowserHost) async throws -> Value {
		guard let key = params["key"]?.stringValue, !key.isEmpty else { throw MCPToolError(message: "missing key") }
		let nodeID = params.nodeID("nodeID")
		return try await runInteraction(params, host: host, fallbackSummary: "Press \(key)" + (nodeID.map { " on element \($0)" } ?? "")) {
			try await $0.pressKey(key, nodeID: nodeID)
		}
	}

	private func handleDrag(_ params: [String: Value], host: any MCPBrowserHost) async throws -> Value {
		let from: MCPDragEndpoint =
			if let id = params.nodeID("fromNodeID") { .node(id) }
			else if let pt = params.point(x: "fromX", y: "fromY") { .point(pt) }
			else { throw MCPToolError(message: "provide fromNodeID or (fromX, fromY)") }
		let to: MCPDragEndpoint =
			if let id = params.nodeID("toNodeID") { .node(id) }
			else if let pt = params.point(x: "toX", y: "toY") { .point(pt) }
			else { throw MCPToolError(message: "provide toNodeID or (toX, toY)") }
		return try await runInteraction(params, host: host, fallbackSummary: "Drag on page") {
			try await $0.drag(from: from, to: to)
		}
	}

	private func handleDialog(_ params: [String: Value], host: any MCPBrowserHost) async throws -> Value {
		let tab = try requireTab(params)
		guard let accept = params["accept"]?.boolValue else { throw MCPToolError(message: "missing accept") }
		guard let pending = dialogStore.resolve(tabID: tab.id, accepted: accept, text: params["text"]?.stringValue) else {
			throw MCPToolError(message: "no open dialog on tab")
		}
		let summary = "\(accept ? "Accepted" : "Dismissed") \(pending.kind.rawValue) dialog"
		guard let webView = host.mcpLiveWebView(for: tab.id) else {
			return ["ok": true, "summary": .string(summary)]
		}
		return try await finalizeInteraction(tabID: tab.id, webView: webView, summary: summary)
	}

	private func handleUpload(_ params: [String: Value], host: any MCPBrowserHost) async throws -> Value {
		guard let nodeID = params.nodeID("nodeID") else { throw MCPToolError(message: "missing nodeID") }
		guard let rawPath = params["path"]?.stringValue?.trimmed, !rawPath.isEmpty else { throw MCPToolError(message: "missing path") }
		let expanded = NSString(string: rawPath).expandingTildeInPath
		guard expanded.hasPrefix("/") else { throw MCPToolError(message: "path must be an absolute path") }
		let fileURL = URL(filePath: expanded).resolvingSymlinksInPath().standardizedFileURL
		let path = fileURL.path(percentEncoded: false)
		var isDir: ObjCBool = false
		guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
			throw MCPToolError(message: "file not found: \(rawPath)")
		}
		guard !isDir.boolValue else { throw MCPToolError(message: "path is a directory: \(rawPath)") }
		guard FileManager.default.isReadableFile(atPath: path) else { throw MCPToolError(message: "file is not readable: \(rawPath)") }
		let fileSize = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0
		guard fileSize <= Self.maxUploadBytes else { throw MCPToolError(message: "file exceeds 100 MB upload limit") }
		return try await runInteraction(params, host: host, fallbackSummary: "Upload \(fileURL.lastPathComponent) to element \(nodeID)") {
			try await $0.uploadFile(at: fileURL, nodeID: nodeID)
		}
	}

	private func handleStartDownload(_ params: [String: Value], host: any MCPBrowserHost) async throws -> Value {
		let nodeID = params.nodeID("nodeID")
		let point = params.point(x: "x", y: "y")
		guard nodeID != nil || point != nil else { throw MCPToolError(message: "provide nodeID or (x, y)") }

		let (tab, webView) = try await readyTabWebView(params, host: host)
		let delegate = webView.navigationDelegate as? MosaicWebViewDelegate
		delegate?.forceDownloadOnNavigationCount += 1
		defer { delegate?.forceDownloadOnNavigationCount -= 1 }

		let timeout = downloadStartTimeout
		switch try await dialogStore.race(tabID: tab.id, operation: {
			try await self.downloadManager.captureWebKitDownload(fromTabID: tab.id, timeout: timeout) {
				try await webView.nativeClick(nodeID: nodeID, location: point)
			}
		}) {
			case let .dialog(req):
				return ["started": false, "dialog": req.mcpValue]
			case let .value(downloadID):
				guard let downloadID, let item = downloadManager.currentItem(for: downloadID) else {
					throw MCPToolError(message: "clicking element did not start a download")
				}
				return downloadPayload(item)
		}
	}

	private func handleGetDownloadProgress(_ params: [String: Value]) throws -> Value {
		guard let raw = params["downloadID"] else { throw MCPToolError(message: "missing downloadID") }
		guard let id = raw.stringValue.flatMap(Int.init) ?? raw.intValue else {
			throw MCPToolError(message: "invalid downloadID")
		}
		guard let item = downloadManager.currentItem(for: id) else {
			throw MCPToolError(message: "download not found")
		}
		return downloadPayload(item)
	}

	private func downloadPayload(_ item: DownloadItem) -> Value {
		var result: [String: Value] = [
			"downloadID": .string(String(item.id)),
			"filename": .string(item.filename),
			"url": .string(item.sourceURL.absoluteString),
			"bytesWritten": .int(Int(item.bytesWritten)),
		]
		if let mime = item.mimeType, !mime.isEmpty {
			result["mimeType"] = .string(mime)
		}
		if item.totalBytes >= 0 {
			result["totalBytes"] = .int(Int(item.totalBytes))
		}
		switch item.status {
			case .inProgress:
				result["status"] = "in_progress"
				if item.totalBytes > 0 {
					result["progress"] = .double(min(1.0, max(0.0, Double(item.bytesWritten) / Double(item.totalBytes))))
				}
			case .completed:
				result["status"] = "completed"
				result["progress"] = .double(1.0)
				if let path = item.destinationURL?.path(percentEncoded: false) {
					result["path"] = .string(path)
				}
			case let .failed(message):
				result["status"] = "failed"
				result["error"] = .string(message)
			case .cancelled:
				result["status"] = "cancelled"
		}
		return .object(result)
	}

	private func handleHandoff(_ params: [String: Value], host: any MCPBrowserHost, callerName: String?) async throws -> Value {
		let tab = try requireTab(params, allowHandedOff: true)
		guard let reason = params["reason"]?.stringValue?.nonEmptyTrimmed else { throw MCPToolError(message: "missing reason") }
		guard let description = params["description"]?.stringValue?.nonEmptyTrimmed else { throw MCPToolError(message: "missing description") }
		dialogStore.dismiss(tabID: tab.id)
		let agentName = callerName?.nonEmptyTrimmed ?? "Agent"
		switch await handoffStore.beginAndWait(tabID: tab.id, agentName: agentName, reason: reason, description: description, timeout: handoffTimeout) {
			case .handedBack:
				snapshotCache.invalidate(tabID: tab.id)
				var result: [String: Value] = ["handedBack": true, "tabID": .string(tab.id.uuidString)]
				guard host.mcpLiveWebView(for: tab.id) != nil else { return .object(result) }
				let fallbackURL = URL(string: tab.url) ?? URL(string: "about:blank")!
				switch try await captureLoadedSnapshot(tabID: tab.id, fallbackURL: fallbackURL, host: host) {
					case let .dialog(req):
						result["dialog"] = req.mcpValue
					case let .ready(snapshot, webView, finalURL):
						if finalURL.isHTTPOrHTTPS {
							result["url"] = .string(finalURL.absoluteString)
						}
						if let snapshot {
							result["snapshot"] = .string(snapshot)
						}
						attachLoadStatus(from: webView, to: &result)
				}
				return .object(result)
			case .timedOut:
				return [
					"handedBack": false,
					"tabID": .string(tab.id.uuidString),
					"message": "The user has not handed back control yet. Tell the user to check Mosaic and click Done when finished.",
				]
			case .cancelled:
				throw MCPToolError(message: "handoff was cancelled")
		}
	}

	// MARK: - Shared Tab Execution Pipeline

	private enum LoadedSnapshot {
		case dialog(PageDialogRequest)
		case ready(snapshot: String?, webView: WKWebView?, finalURL: URL)
	}

	private func captureLoadedSnapshot(tabID: UUID, fallbackURL: URL, host: any MCPBrowserHost) async throws -> LoadedSnapshot {
		switch try await dialogStore.race(tabID: tabID, operation: {
			let webView = await host.mcpReadyWebView(for: tabID)
			guard !Task.isCancelled else { return nil as String? }
			return await webView?.extractPageText(includeStructure: true)
		}) {
			case let .dialog(req):
				return .dialog(req)
			case let .value(snapshot):
				let webView = host.mcpLiveWebView(for: tabID)
				let finalURL = webView?.url.flatMap { $0.isHTTPOrHTTPS ? $0 : nil } ?? fallbackURL
				if let snapshot {
					snapshotCache.store(tabID: tabID, url: finalURL.absoluteString, snapshot: snapshot)
				}
				return .ready(snapshot: snapshot, webView: webView, finalURL: finalURL)
		}
	}

	private func attachLoadStatus(from webView: WKWebView?, to result: inout [String: Value]) {
		guard let mosaicView = webView as? MosaicWebView else { return }
		if let status = mosaicView.lastMainFrameHTTPStatus {
			result["status"] = .int(status)
		}
		if let err = mosaicView.pageError {
			result["error"] = .string(err.mcpCode)
		}
	}

	private func runInteraction(
		_ params: [String: Value],
		host: any MCPBrowserHost,
		fallbackSummary: String,
		settleDelay: Duration? = nil,
		perform: @escaping @MainActor (WKWebView) async throws -> String
	) async throws -> Value {
		let (tab, webView) = try await readyTabWebView(params, host: host)
		switch try await dialogStore.race(tabID: tab.id, operation: { try await perform(webView) }) {
			case let .dialog(req):
				return ["ok": true, "summary": .string(fallbackSummary), "dialog": req.mcpValue]
			case let .value(summary):
				return try await finalizeInteraction(tabID: tab.id, webView: webView, summary: summary, settleDelay: settleDelay)
		}
	}

	private func finalizeInteraction(
		tabID: UUID,
		webView: WKWebView,
		summary: String,
		settleDelay: Duration? = nil
	) async throws -> Value {
		switch try await dialogStore.race(tabID: tabID, operation: {
			if let settleDelay {
				try? await Task.sleep(for: settleDelay)
			}
			await webView.waitUntilSettled()
			guard !Task.isCancelled, webView.isInteractivePage else { return nil as String? }
			return await webView.extractPageText(includeStructure: true)
		}) {
			case let .dialog(req):
				return ["ok": true, "summary": .string(summary), "dialog": req.mcpValue]
			case let .value(after):
				var result: [String: Value] = ["ok": true, "summary": .string(summary)]
				let afterURL = webView.url.flatMap { $0.isHTTPOrHTTPS ? $0.absoluteString : nil }
				if let afterURL {
					result["url"] = .string(afterURL)
				}
				if let after {
					switch snapshotCache.recordAndDiff(tabID: tabID, url: afterURL, snapshot: after) {
						case .unchanged: result["snapshotChanged"] = false
						case let .diff(diff): result["snapshotDiff"] = .string(diff)
						case let .full(full): result["snapshot"] = .string(full)
					}
				} else {
					snapshotCache.invalidate(tabID: tabID)
					result["snapshot"] = .null
				}
				return .object(result)
		}
	}

	private func readyTabWebView(
		_ params: [String: Value],
		host: any MCPBrowserHost,
		unavailableMessage: String = "tab not found"
	) async throws -> (TabRecord, WKWebView) {
		let tab = try requireTab(params)
		try requireNoPendingDialog(for: tab.id)
		guard let webView = await host.mcpReadyWebView(for: tab.id) else {
			throw MCPToolError(message: unavailableMessage)
		}
		return (tab, webView)
	}

	private func optionalSpaceID(from params: [String: Value]) throws -> UUID? {
		guard let raw = params["spaceID"]?.stringValue, !raw.isEmpty else { return nil }
		guard let id = UUID(uuidString: raw) else { throw MCPToolError(message: "invalid spaceID") }
		return id
	}

	private func requireTab(_ params: [String: Value], allowHandedOff: Bool = false) throws -> TabRecord {
		guard let raw = params["tabID"]?.stringValue, let id = UUID(uuidString: raw), let tab = store.tabs[id: id] else {
			throw MCPToolError(message: "tab not found")
		}
		guard tab.kind == .agent else {
			throw MCPToolError(message: "only agent-owned tabs are supported")
		}
		if !allowHandedOff, let handoff = handoffStore.request(for: tab.id) {
			throw MCPToolError(message: "Tab is handed off to the user (\"\(handoff.reason)\"). Ask the user to check Mosaic and click Done before calling tools on this tab.")
		}
		return tab
	}

	private func requireNoPendingDialog(for tabID: UUID) throws {
		if let pending = dialogStore.pendingRequest(for: tabID) {
			throw MCPToolError(message: "A \(pending.kind.rawValue) dialog is open (\"\(pending.message)\"). Call dialog(tabID, accept, text?) first.")
		}
	}

	private func requireWebURL(_ params: [String: Value]) throws -> URL {
		guard let raw = params["url"]?.stringValue, let url = URL(string: raw.trimmed), url.isHTTPOrHTTPS else {
			throw MCPToolError(message: "url must be an http:// or https:// URL")
		}
		return url
	}
}

private extension [String: Value] {
	func double(_ key: String) -> Double? {
		self[key].flatMap { Double($0) }
	}

	func point(x: String, y: String) -> CGPoint? {
		double(x).flatMap { vx in double(y).map { CGPoint(x: vx, y: $0) } }
	}

	func nodeID(_ key: String) -> String? {
		guard let raw = self[key]?.stringValue?.trimmed, !raw.isEmpty else { return nil }
		return raw.hasPrefix("uid=") ? String(raw.dropFirst(4)) : raw
	}
}
