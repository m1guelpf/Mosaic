import AppKit
import WebKit
import Foundation
import Synchronization
import UserNotifications

@MainActor
extension WKWebExtension.MessagePort {
	func closeSafely(error: (any Swift.Error)? = nil) {
		messageHandler = nil
		disconnectHandler = nil
		if !isDisconnected {
			disconnect(throwing: error)
		}
	}
}

struct CompatBridgeError: LocalizedError {
	let errorDescription: String?
	init(_ message: String) {
		errorDescription = message
	}
}

@MainActor
final class ExtensionCompatBridge {
	static let notificationPrefix = "mosaic.ext."

	struct Registration {
		let permissions: Set<String>
		let bundleDirectory: URL
		let baseURL: URL
		weak var context: WKWebExtensionContext?
	}

	struct SocketKey: Hashable {
		let portKey: ObjectIdentifier
		let id: Int
	}

	struct ActiveWebSocket {
		weak var port: WKWebExtension.MessagePort?
		let task: URLSessionWebSocketTask
		var receiveTask: Task<Void, Never>?
	}

	private struct NotificationRecord {
		var title = "", message = "", type = "basic", silent = false
		var contextMessage: String?, iconPath: String?, imagePath: String?, progress: Int?
		var buttonTitles: [String] = [], listItems: [String] = []

		mutating func apply(_ options: [String: Any], resolve: (String) -> String?) {
			if let v = options["title"] as? String {
				title = v
			}
			if let v = options["message"] as? String {
				message = v
			}
			if let v = options["contextMessage"] as? String {
				contextMessage = v
			}
			if let v = options["type"] as? String {
				type = v
			}
			if let v = (options["iconUrl"] as? String).flatMap(resolve) {
				iconPath = v
			}
			if let v = (options["imageUrl"] as? String).flatMap(resolve) {
				imagePath = v
			}
			if let v = (options["buttons"] as? [[String: Any]])?.compactMap({ $0["title"] as? String }) {
				buttonTitles = v
			}
			if let v = (options["items"] as? [[String: Any]])?.map({ [($0["title"] as? String) ?? "", ($0["message"] as? String) ?? ""].filter { !$0.isEmpty }.joined(separator: " — ") }) {
				listItems = v
			}
			if let v = ExtensionCompatBridge.intValue(options["progress"]) {
				progress = v
			}
			if let v = options["silent"] as? Bool {
				silent = v
			}
		}

		func makeRequest(identifier: String) -> MosaicNotificationRequest {
			var parts = message.isEmpty ? [] : [message]
			if type == "list", !listItems.isEmpty {
				parts.append(listItems.joined(separator: "\n"))
			} else if type == "progress", let progress {
				parts.append("\(max(0, min(100, progress)))%")
			}
			return MosaicNotificationRequest(
				identifier: identifier, title: title, subtitle: contextMessage ?? "",
				body: parts.joined(separator: "\n"), silent: silent, buttonTitles: buttonTitles, attachmentPath: imagePath ?? iconPath
			)
		}
	}

	var hostWindowProvider: () -> NSWindow? = { nil }
	var hostAccessChecker: ((UUID, URL) -> Bool)?
	var dataStoreProvider: ((UUID) -> WKWebsiteDataStore?)?

	private var notifications: (any NotificationCenterClient)?
	private weak var downloadManager: DownloadManager?
	var registrations: [UUID: Registration] = [:]
	var webSockets: [SocketKey: ActiveWebSocket] = [:]
	var webSocketSession: URLSession?
	let fetchSession = BrowserFetchSession(limit: .complete(16 * 1024 * 1024))
	private var portsByExtension: [UUID: [ObjectIdentifier: WKWebExtension.MessagePort]] = [:]
	private var authListeningPorts: Set<ObjectIdentifier> = []
	private var portWaiters: [UUID: [Int: @MainActor () -> Void]] = [:]
	private var authReadyWaiters: [UUID: [Int: @MainActor () -> Void]] = [:]
	private var activeNotifications: [UUID: [String: NotificationRecord]] = [:]
	private var pendingAuthCalls: [Int: (portKey: ObjectIdentifier, resume: @MainActor (WebAuthChallengeResponse) -> Void)] = [:]
	private var nextCallID = 1

	init(downloadManager: DownloadManager? = .shared, notifications: (any NotificationCenterClient)? = nil) {
		self.downloadManager = downloadManager
		if let notifications {
			bind(notifications)
		}
		downloadManager?.onItemCreated = { [weak self] item in
			self?.broadcastDownloadEvent("downloads.onCreated", isPrivate: item.isPrivate) { [Self.encodeDownloadItem(item)] }
		}
		downloadManager?.onItemChanged = { [weak self] prev, curr in
			self?.broadcastDownloadEvent("downloads.onChanged", isPrivate: curr.isPrivate) {
				var delta = Self.downloadDelta(from: prev, to: curr)
				guard !delta.isEmpty else { return nil }
				delta["id"] = curr.id
				return [delta]
			}
		}
		downloadManager?.onItemErased = { [weak self] id, isPrivate in
			self?.broadcastDownloadEvent("downloads.onErased", isPrivate: isPrivate) { [id] }
		}
	}

	private func bind(_ client: any NotificationCenterClient) {
		notifications = client
		client.registerHandler(prefix: Self.notificationPrefix) { [weak self] reqID, actionID in
			guard let self, let (extID, notifID) = Self.parseSystemNotificationID(reqID) else { return }
			if actionID == UNNotificationDefaultActionIdentifier {
				handleNotificationAction(event: "notifications.onClicked", args: [notifID], extensionID: extID)
			} else if actionID == UNNotificationDismissActionIdentifier {
				activeNotifications[extID]?.removeValue(forKey: notifID)
				handleNotificationAction(event: "notifications.onClosed", args: [notifID, true], extensionID: extID)
			} else if actionID.hasPrefix("btn-"), let index = Int(actionID.dropFirst(4)) {
				handleNotificationAction(event: "notifications.onButtonClicked", args: [notifID, index], extensionID: extID)
			}
		}
	}

	private func ensureNotifications() -> any NotificationCenterClient {
		if let notifications {
			return notifications
		}
		let router = UserNotificationRouter.shared
		bind(router)
		return router
	}

	func register(extensionID: UUID, permissions: Set<String>, bundleDirectory: URL, baseURL: URL, context: WKWebExtensionContext? = nil) {
		registrations[extensionID] = Registration(
			permissions: permissions,
			bundleDirectory: bundleDirectory.resolvingSymlinksInPath().standardizedFileURL,
			baseURL: baseURL,
			context: context
		)
	}

	func unregister(extensionID: UUID) {
		registrations.removeValue(forKey: extensionID)
		for (key, port) in portsByExtension.removeValue(forKey: extensionID) ?? [:] {
			cleanupPortResources(for: key)
			port.closeSafely()
		}
		portWaiters.removeValue(forKey: extensionID)?.values.forEach { $0() }
		authReadyWaiters.removeValue(forKey: extensionID)?.values.forEach { $0() }
		if let active = activeNotifications.removeValue(forKey: extensionID), !active.isEmpty {
			notifications?.remove(identifiers: active.keys.map { Self.systemNotificationID(extensionID, $0) })
		}
	}

	func attach(port: WKWebExtension.MessagePort, extensionID: UUID) {
		let key = ObjectIdentifier(port)
		portsByExtension[extensionID, default: [:]][key] = port
		port.messageHandler = { [weak self, weak port] message, error in
			guard let self, let port, error == nil, let dict = message as? [String: Any] else { return }
			handleIncoming(dict, from: port, portKey: key, extensionID: extensionID)
		}
		port.disconnectHandler = { [weak self] _ in
			self?.portsByExtension[extensionID]?.removeValue(forKey: key)
			if self?.portsByExtension[extensionID]?.isEmpty == true {
				self?.portsByExtension.removeValue(forKey: extensionID)
			}
			self?.cleanupPortResources(for: key)
		}
		portWaiters.removeValue(forKey: extensionID)?.values.forEach { $0() }
	}

	private func cleanupPortResources(for portKey: ObjectIdentifier) {
		authListeningPorts.remove(portKey)
		for id in pendingAuthCalls.filter({ $0.value.portKey == portKey }).map(\.key) {
			pendingAuthCalls.removeValue(forKey: id)?.resume(.defaultHandling)
		}
		cleanupWebSockets(for: portKey)
	}

	func stop() {
		Array(registrations.keys).forEach(unregister(extensionID:))
		downloadManager?.onItemCreated = nil
		downloadManager?.onItemChanged = nil
		downloadManager?.onItemErased = nil
		stopNetwork()
	}

	// MARK: - Auth Challenges & Navigation Targets

	func dispatchAuthChallenge(_ challenge: WebAuthChallengeInfo, tabMeta: [String: Any], candidateIDs: [UUID], timeoutSeconds: Double = 5.0) async -> WebAuthChallengeResponse {
		let details: [String: Any] = [
			"requestId": challenge.requestID, "url": challenge.url.absoluteString, "method": "GET",
			"frameId": 0, "parentFrameId": -1, "tabId": -1, "type": challenge.isMainFrame ? "main_frame" : "other",
			"timeStamp": Date().timeIntervalSince1970 * 1000, "scheme": challenge.scheme, "realm": challenge.realm,
			"isProxy": challenge.isProxy, "challenger": ["host": challenge.host, "port": challenge.port],
			"statusCode": challenge.isProxy ? 407 : 401,
			"statusLine": challenge.isProxy ? "HTTP/1.1 407 Proxy Authentication Required" : "HTTP/1.1 401 Unauthorized",
		]
		for extID in candidateIDs where hasPermission("webRequestAuthProvider", for: extID) && hasHostAccess(for: extID, url: challenge.url) {
			if activeAuthPort(for: extID) == nil {
				await ensurePort(for: extID, timeoutMs: 400)
				if activeAuthPort(for: extID) == nil {
					await waitForAuthListener(for: extID, timeoutMs: 120)
				}
			}
			guard let (portKey, port) = activeAuthPort(for: extID) else { continue }
			let response = await awaitWithTimeout(.seconds(timeoutSeconds), defaultValue: WebAuthChallengeResponse.defaultHandling, register: { callID, finish in
				pendingAuthCalls[callID] = (portKey, finish)
				port.sendMessage(["id": callID, "method": "webRequest.onAuthRequired", "params": ["details": details, "tabMeta": tabMeta]]) { error in
					if error != nil {
						Task { @MainActor in finish(.defaultHandling) }
					}
				}
			}, cleanup: { [weak self] in self?.pendingAuthCalls.removeValue(forKey: $0) })
			if response != .defaultHandling {
				return response
			}
		}
		return .defaultHandling
	}

	func emitCreatedNavigationTarget(url: URL, sourceFrameID: Int, sourceTabMeta: [String: Any], targetTabMeta: [String: Any], extensionIDs: [UUID]) {
		let details: [String: Any] = [
			"sourceTabId": -1, "sourceProcessId": -1, "sourceFrameId": sourceFrameID,
			"url": url.absoluteString, "tabId": -1, "timeStamp": Date().timeIntervalSince1970 * 1000,
		]
		for extID in extensionIDs where hasPermission("webNavigation", for: extID) {
			sendEvent("webNavigation.onCreatedNavigationTarget", args: [details, sourceTabMeta, targetTabMeta], to: extID)
		}
	}

	// MARK: - Wire Routing & RPCs

	private func handleIncoming(_ dict: [String: Any], from port: WKWebExtension.MessagePort, portKey: ObjectIdentifier, extensionID: UUID) {
		if let replyTo = Self.intValue(dict["replyTo"]) {
			pendingAuthCalls.removeValue(forKey: replyTo)?.resume(Self.parseAuthResponse(dict["result"] as? [String: Any] ?? [:]))
			return
		}
		if let event = dict["event"] as? String {
			let args = dict["args"] as? [Any] ?? []
			if event == "webRequest.onAuthRequired.listening" {
				if (args.first as? Bool) == true {
					authListeningPorts.insert(portKey)
					authReadyWaiters.removeValue(forKey: extensionID)?.values.forEach { $0() }
				} else {
					authListeningPorts.remove(portKey)
				}
			} else if event.hasPrefix("ws.") {
				handleWebSocketEvent(String(event.dropFirst(3)), args: args, from: port, portKey: portKey, baseURL: registrations[extensionID]?.baseURL)
			}
			return
		}
		guard let reqID = Self.intValue(dict["id"]), let method = dict["method"] as? String else { return }
		let params = dict["params"] as? [String: Any] ?? [:]
		Task { @MainActor [weak self, weak port] in
			guard let self else { return }
			var reply: [String: Any] = ["replyTo": reqID]
			var afterReply: (@MainActor () -> Void)?
			await PerformanceMonitor.shared.measure("ext.rpc", minMs: 30, tally: true) {
				do {
					if let value = try await handleRPC(method: method, params: params, extensionID: extensionID, afterReply: &afterReply) {
						reply["result"] = value
					}
					return true
				} catch {
					reply["error"] = error.localizedDescription
					return false
				}
			} fields: { ok in
				["method": method, "ok": ok]
			}
			if let port, !port.isDisconnected {
				try? await port.sendMessage(reply)
			}
			afterReply?()
		}
	}

	private func handleRPC(
		method: String,
		params: [String: Any],
		extensionID: UUID,
		afterReply: inout (@MainActor () -> Void)?
	) async throws -> Any? {
		let parts = method.split(separator: ".", maxSplits: 1).map(String.init)
		guard parts.count == 2 else { throw CompatBridgeError("Unsupported API method: \(method)") }
		let (namespace, action) = (parts[0], parts[1])
		if namespace == "fetch", action == "send" {
			return try await performCredentialedFetch(params: params, extensionID: extensionID)
		}
		guard hasPermission(namespace, for: extensionID) else { throw CompatBridgeError("Missing required permission: \(namespace).") }
		switch namespace {
			case "notifications": return try await handleNotificationRPC(action: action, params: params, extensionID: extensionID)
			case "downloads": return try await handleDownloadRPC(action: action, params: params, afterReply: &afterReply)
			default: throw CompatBridgeError("Unsupported API method: \(method)")
		}
	}

	private func handleNotificationRPC(action: String, params: [String: Any], extensionID: UUID) async throws -> Any? {
		let notifID = (params["id"] as? String) ?? ""
		switch action {
			case "create", "update":
				let isCreate = action == "create"
				guard var record = isCreate ? NotificationRecord() : activeNotifications[extensionID]?[notifID] else { return false }
				let resolvedID = (isCreate && notifID.isEmpty) ? UUID().uuidString : notifID
				record.apply(params["options"] as? [String: Any] ?? [:]) { resolveBundleResource($0, for: extensionID) }
				try await ensureNotifications().deliver(record.makeRequest(identifier: Self.systemNotificationID(extensionID, resolvedID)))
				activeNotifications[extensionID, default: [:]][resolvedID] = record
				return isCreate ? (resolvedID as Any) : true
			case "clear":
				guard activeNotifications[extensionID]?.removeValue(forKey: notifID) != nil else { return false }
				notifications?.remove(identifiers: [Self.systemNotificationID(extensionID, notifID)])
				sendEvent("notifications.onClosed", args: [notifID, false], to: extensionID)
				return true
			case "getAll":
				return Dictionary(uniqueKeysWithValues: (activeNotifications[extensionID]?.keys ?? [:].keys).map { ($0, true) })
			case "getPermissionLevel":
				return await ensureNotifications().isAuthorized() ? "granted" : "denied"
			default:
				throw CompatBridgeError("Unsupported API method: notifications.\(action)")
		}
	}

	private func handleDownloadRPC(action: String, params: [String: Any], afterReply: inout (@MainActor () -> Void)?) async throws -> Any? {
		switch action {
			case "download":
				guard let manager = downloadManager else { throw CompatBridgeError("Downloads host is unavailable.") }
				guard let url = params["url"] as? String, !url.isEmpty else { throw CompatBridgeError("Missing download URL.") }
				let headers = (params["headers"] as? [[String: Any]] ?? []).compactMap { h -> (String, String)? in
					guard let n = h["name"] as? String, let v = h["value"] as? String else { return nil }
					return (n, v)
				}
				var deferred: (@MainActor () -> Void)?
				let id = try await manager.startProgrammaticDownload(
					urlString: url, filename: params["filename"] as? String,
					conflictAction: (params["conflictAction"] as? String) ?? "uniquify", saveAs: (params["saveAs"] as? Bool) ?? false,
					method: ((params["method"] as? String) ?? "GET").uppercased(), headers: headers,
					body: params["body"] as? String, hostWindow: hostWindowProvider(),
					deferCommit: { deferred = $0 }
				)
				afterReply = deferred
				return id
			case "search":
				guard let manager = downloadManager else { return [[String: Any]]() }
				let matches = manager.currentItems().filter { Self.matchesDownload($0, params: params) }
				return (Self.intValue(params["limit"]).flatMap { $0 > 0 ? Array(matches.prefix($0)) : nil } ?? matches).map(Self.encodeDownloadItem)
			case "cancel", "open", "show":
				if let manager = downloadManager, let id = Self.intValue(params["id"]), let item = manager.currentItem(for: id) {
					if action == "cancel" {
						manager.cancel(id)
					} else if let url = item.destinationURL {
						if action == "open" {
							NSWorkspace.shared.open(url)
						} else {
							NSWorkspace.shared.activateFileViewerSelecting([url])
						}
					}
				}
				return nil
			case "showDefaultFolder":
				downloadManager?.showDefaultFolder()
				return nil
			case "erase":
				return downloadManager?.erase { !$0.isPrivate && Self.matchesDownload($0, params: params) } ?? [Int]()
			case "removeFile":
				guard let id = Self.intValue(params["id"]) else { throw CompatBridgeError("Invalid download ID.") }
				try downloadManager?.removeFile(forID: id, excludePrivate: true)
				return nil
			default:
				throw CompatBridgeError("Unsupported API method: downloads.\(action)")
		}
	}

	// MARK: - Helpers

	func hasHostAccess(for extensionID: UUID, url: URL) -> Bool {
		if let checker = hostAccessChecker {
			return checker(extensionID, url)
		}
		return registrations[extensionID]?.context?.hasAccess(to: url) ?? false
	}

	func dataStore(for extensionID: UUID) -> WKWebsiteDataStore? {
		if let provider = dataStoreProvider {
			return provider(extensionID)
		}
		let ctx = registrations[extensionID]?.context
		return ctx?.webViewConfiguration?.websiteDataStore ?? ctx?.webExtensionController?.configuration.defaultWebsiteDataStore
	}

	private func handleNotificationAction(event: String, args: [Any], extensionID: UUID) {
		if !(portsByExtension[extensionID]?.isEmpty ?? true) {
			sendEvent(event, args: args, to: extensionID)
		} else if registrations[extensionID]?.context != nil {
			Task { @MainActor [weak self] in
				guard let self else { return }
				await ensurePort(for: extensionID, timeoutMs: 500)
				sendEvent(event, args: args, to: extensionID)
			}
		}
	}

	private func ensurePort(for extensionID: UUID, timeoutMs: Int) async {
		guard portsByExtension[extensionID]?.isEmpty ?? true else { return }
		try? await registrations[extensionID]?.context?.loadBackgroundContent()
		guard portsByExtension[extensionID]?.isEmpty ?? true else { return }
		await awaitWithTimeout(.milliseconds(timeoutMs), defaultValue: (), register: { id, finish in
			portWaiters[extensionID, default: [:]][id] = { finish(()) }
		}, cleanup: { [weak self] id in
			self?.portWaiters[extensionID]?.removeValue(forKey: id)
			if self?.portWaiters[extensionID]?.isEmpty == true {
				self?.portWaiters.removeValue(forKey: extensionID)
			}
		})
	}

	private func waitForAuthListener(for extensionID: UUID, timeoutMs: Int) async {
		guard activeAuthPort(for: extensionID) == nil else { return }
		await awaitWithTimeout(.milliseconds(timeoutMs), defaultValue: (), register: { id, finish in
			authReadyWaiters[extensionID, default: [:]][id] = { finish(()) }
		}, cleanup: { [weak self] id in
			self?.authReadyWaiters[extensionID]?.removeValue(forKey: id)
			if self?.authReadyWaiters[extensionID]?.isEmpty == true {
				self?.authReadyWaiters.removeValue(forKey: extensionID)
			}
		})
	}

	private func resolveBundleResource(_ raw: String, for extensionID: UUID) -> String? {
		guard let reg = registrations[extensionID], !raw.isEmpty,
		      let resolved = URL(string: raw, relativeTo: reg.baseURL)?.absoluteURL,
		      resolved.isSameWebExtensionOrigin(as: reg.baseURL) else { return nil }
		let relative = String(resolved.path(percentEncoded: false).drop(while: { $0 == "/" }))
		guard !relative.isEmpty else { return nil }
		let candidate = reg.bundleDirectory.appending(path: relative).resolvingSymlinksInPath().standardizedFileURL
		let path = candidate.path(percentEncoded: false)
		return candidate.isContained(in: reg.bundleDirectory) && candidate != reg.bundleDirectory && FileManager.default.fileExists(atPath: path) ? path : nil
	}

	private func hasPermission(_ permission: String, for extensionID: UUID) -> Bool {
		registrations[extensionID]?.permissions.contains(permission) == true
	}

	private func activeAuthPort(for extensionID: UUID) -> (ObjectIdentifier, WKWebExtension.MessagePort)? {
		portsByExtension[extensionID]?.first { !$0.value.isDisconnected && authListeningPorts.contains($0.key) }
	}

	private static func parseAuthResponse(_ result: [String: Any]) -> WebAuthChallengeResponse {
		if result["cancel"] as? Bool == true {
			return .cancel
		}
		if let creds = result["authCredentials"] as? [String: Any], let u = creds["username"] as? String, let p = creds["password"] as? String {
			return .credential(username: u, password: p)
		}
		return .defaultHandling
	}

	private func awaitWithTimeout<T: Sendable>(
		_ timeout: Duration, defaultValue: T,
		register: (Int, @escaping @MainActor (T) -> Void) -> Void,
		cleanup: @escaping @MainActor (Int) -> Void
	) async -> T {
		let id = nextCallID; nextCallID += 1
		let finishBox = Mutex<(@MainActor (T) -> Void)?>(nil)
		return await withTaskCancellationHandler {
			await withCheckedContinuation { continuation in
				guard !Task.isCancelled else { continuation.resume(returning: defaultValue); return }
				var timeoutTask: Task<Void, Never>?
				let finish: @MainActor (T) -> Void = { value in
					guard finishBox.withLock({ let was = $0 != nil; $0 = nil; return was }) else { return }
					timeoutTask?.cancel(); cleanup(id); continuation.resume(returning: value)
				}
				finishBox.withLock { $0 = finish }
				register(id, finish)
				timeoutTask = Task { @MainActor in try? await Task.sleep(for: timeout); finish(defaultValue) }
			}
		} onCancel: {
			if let finish = finishBox.withLock({ $0 }) {
				Task { @MainActor in finish(defaultValue) }
			}
		}
	}

	func emit(_ event: String, args: [Any], to port: WKWebExtension.MessagePort?) {
		guard let port, !port.isDisconnected else { return }
		port.sendMessage(["event": event, "args": args], completionHandler: nil)
	}

	private func sendEvent(_ event: String, args: [Any], to extensionID: UUID) {
		for port in portsByExtension[extensionID]?.values ?? [:].values {
			emit(event, args: args, to: port)
		}
	}

	private func broadcastDownloadEvent(_ event: String, isPrivate: Bool, args: () -> [Any]?) {
		guard !isPrivate else { return }
		let recipients = registrations.compactMap { $0.value.permissions.contains("downloads") ? $0.key : nil }
		guard !recipients.isEmpty, let payload = args() else { return }
		for extID in recipients {
			sendEvent(event, args: payload, to: extID)
		}
	}

	static func systemNotificationID(_ extensionID: UUID, _ notificationID: String) -> String {
		"\(notificationPrefix)\(extensionID.uuidString).\(notificationID)"
	}

	private static func parseSystemNotificationID(_ identifier: String) -> (UUID, String)? {
		guard identifier.hasPrefix(notificationPrefix) else { return nil }
		let rest = identifier.dropFirst(notificationPrefix.count)
		guard let dot = rest.firstIndex(of: "."), let extID = UUID(uuidString: String(rest[..<dot])) else { return nil }
		return (extID, String(rest[rest.index(after: dot)...]))
	}

	nonisolated static func intValue(_ raw: Any?) -> Int? {
		(raw as? Int) ?? (raw as? NSNumber)?.intValue
	}

	// MARK: - Chrome Downloads Encoding

	private static func matchesDownload(_ item: DownloadItem, params: [String: Any]) -> Bool {
		if let id = intValue(params["id"]), item.id != id {
			return false
		}
		if let url = params["url"] as? String, item.sourceURL.absoluteString != url {
			return false
		}
		if let filename = params["filename"] as? String, (item.destinationURL?.path ?? item.filename) != filename && item.filename != filename {
			return false
		}
		if let state = params["state"] as? String, item.status.chromeState != state {
			return false
		}
		if let exists = params["exists"] as? Bool, (item.destinationURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false) != exists {
			return false
		}
		return true
	}

	private static func downloadDelta(from prev: DownloadItem, to curr: DownloadItem) -> [String: Any] {
		var delta: [String: Any] = [:]
		func diff<T: Equatable>(_ key: String, _ old: T, _ new: T) {
			if old != new {
				delta[key] = ["previous": old, "current": new]
			}
		}
		if let path = curr.destinationURL?.path, !path.isEmpty {
			diff("filename", prev.destinationURL?.path ?? "", path)
		}
		diff("state", prev.status.chromeState, curr.status.chromeState)
		if let err = curr.status.chromeError, prev.status.chromeError != err {
			delta["error"] = ["current": err]
		}
		if prev.totalBytes != curr.totalBytes, curr.totalBytes >= 0 {
			let change = ["previous": prev.totalBytes, "current": curr.totalBytes]
			delta["totalBytes"] = change; delta["fileSize"] = change
		}
		if let mime = curr.mimeType {
			diff("mime", prev.mimeType ?? "", mime)
		}
		if prev.endedAt == nil, let ended = curr.endedAt {
			delta["endTime"] = ["current": ended.formatted(.iso8601)]
		}
		return delta
	}

	private static func encodeDownloadItem(_ item: DownloadItem) -> [String: Any] {
		let path = item.destinationURL?.path ?? ""
		var dict: [String: Any] = [
			"id": item.id, "url": item.sourceURL.absoluteString, "finalUrl": item.sourceURL.absoluteString,
			"filename": path.isEmpty ? item.filename : path, "mime": item.mimeType ?? "application/octet-stream",
			"startTime": item.startedAt.formatted(.iso8601), "state": item.status.chromeState,
			"bytesReceived": item.bytesWritten, "totalBytes": item.totalBytes, "fileSize": item.totalBytes,
			"exists": !path.isEmpty && FileManager.default.fileExists(atPath: path),
			"paused": false, "canResume": false, "incognito": item.isPrivate, "danger": "safe",
		]
		if let endedAt = item.endedAt {
			dict["endTime"] = endedAt.formatted(.iso8601)
		}
		if let error = item.status.chromeError {
			dict["error"] = error
		}
		return dict
	}
}

private extension DownloadStatus {
	var chromeState: String {
		switch self { case .inProgress: "in_progress"; case .completed: "complete"; case .failed, .cancelled: "interrupted" }
	}

	var chromeError: String? {
		switch self { case .cancelled: "USER_CANCELED"; case .failed: "NETWORK_FAILED"; case .inProgress, .completed: nil }
	}
}
