import WebKit
import Foundation

extension ExtensionCompatBridge {
	private static let strippedRequestHeaders: Set<String> = ["host", "content-length", "connection", "cookie", "accept-encoding"]
	private static let strippedResponseHeaders: Set<String> = ["set-cookie", "set-cookie2", "content-encoding", "content-length", "transfer-encoding"]

	func cleanupWebSockets(for portKey: ObjectIdentifier) {
		for key in webSockets.keys where key.portKey == portKey {
			_ = removeWebSocket(for: key, cancel: true)
		}
	}

	func stopNetwork() {
		for key in Array(webSockets.keys) {
			_ = removeWebSocket(for: key, cancel: true)
		}
		webSocketSession?.invalidateAndCancel(); webSocketSession = nil
		fetchSession.cancelAll()
	}

	// MARK: - Service Worker WebSocket Proxy

	func handleWebSocketEvent(_ op: String, args: [Any], from port: WKWebExtension.MessagePort, portKey: ObjectIdentifier, baseURL: URL?) {
		guard let id = Self.intValue(args.first) else { return }
		let key = SocketKey(portKey: portKey, id: id)
		switch op {
			case "open":
				guard args.count >= 2, let raw = args[1] as? String, let url = URL(string: raw),
				      let scheme = url.scheme?.lowercased(), scheme == "ws" || scheme == "wss" else
				{
					emit("ws.error", args: [id], to: port); emit("ws.close", args: [id, 1006, "", false], to: port)
					return
				}
				_ = removeWebSocket(for: key, cancel: true)
				var request = URLRequest(url: url)
				if let baseURL {
					request.setValue(baseURL.originKey, forHTTPHeaderField: "Origin")
				}
				if args.count >= 3, let protos = args[2] as? [String], !protos.isEmpty {
					request.setValue(protos.joined(separator: ", "), forHTTPHeaderField: "Sec-WebSocket-Protocol")
				}
				let session = webSocketSession ?? {
					let s = URLSession(configuration: .ephemeral, delegate: WebSocketSessionDelegate(bridge: self), delegateQueue: nil)
					webSocketSession = s
					return s
				}()
				let task = session.webSocketTask(with: request)
				let receiveTask = Task { @MainActor [weak self] in
					while !Task.isCancelled, let message = try? await task.receive() {
						guard let self, let entry = webSockets[key], entry.task === task else { break }
						switch message {
							case let .string(text): emit("ws.message", args: [key.id, text, false], to: entry.port)
							case let .data(data): emit("ws.message", args: [key.id, data.base64EncodedString(), true], to: entry.port)
							@unknown default: break
						}
					}
				}
				webSockets[key] = ActiveWebSocket(port: port, task: task, receiveTask: receiveTask)
				task.resume()

			case "send":
				guard let entry = webSockets[key], args.count >= 3, let payload = args[1] as? String else { return }
				if (args[2] as? Bool) == true {
					if let data = Data(base64Encoded: payload) {
						entry.task.send(.data(data)) { _ in }
					}
				} else {
					entry.task.send(.string(payload)) { _ in }
				}

			case "close":
				guard let entry = webSockets[key] else { return }
				let code = args.count >= 2 ? (Self.intValue(args[1]) ?? 1000) : 1000
				let reason = args.count >= 3 ? ((args[2] as? String) ?? "") : ""
				entry.task.cancel(with: URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure, reason: Data(reason.utf8))
				finishWebSocket(key, hadError: false, code: code, reason: reason, wasClean: true)

			default: break
		}
	}

	fileprivate func handleWebSocketDelegateEvent(taskID: Int, openProto: String? = nil, close: (hadError: Bool, code: Int, reason: String, wasClean: Bool)? = nil) {
		guard let key = webSockets.first(where: { $0.value.task.taskIdentifier == taskID })?.key else { return }
		if let close {
			finishWebSocket(key, hadError: close.hadError, code: close.code, reason: close.reason, wasClean: close.wasClean)
		} else {
			emit("ws.open", args: [key.id, openProto ?? ""], to: webSockets[key]?.port)
		}
	}

	private func removeWebSocket(for key: SocketKey, cancel: Bool) -> ActiveWebSocket? {
		guard let entry = webSockets.removeValue(forKey: key) else { return nil }
		entry.receiveTask?.cancel()
		if cancel {
			entry.task.cancel(with: .goingAway, reason: nil)
		}
		return entry
	}

	private func finishWebSocket(_ key: SocketKey, hadError: Bool, code: Int, reason: String, wasClean: Bool) {
		guard let entry = removeWebSocket(for: key, cancel: false) else { return }
		if hadError {
			emit("ws.error", args: [key.id], to: entry.port)
		}
		emit("ws.close", args: [key.id, code, reason, wasClean], to: entry.port)
	}

	// MARK: - Service Worker Credentialed Fetch Proxy

	func performCredentialedFetch(params: [String: Any], extensionID: UUID) async throws -> [String: Any] {
		guard let rawURL = params["url"] as? String, let url = URL(string: rawURL), url.isHTTPOrHTTPS,
		      hasHostAccess(for: extensionID, url: url), let dataStore = dataStore(for: extensionID) else { return ["fallback": true] }
		let method = ((params["method"] as? String) ?? "GET").uppercased()
		let redirectMode = (params["redirect"] as? String) ?? "follow"
		var request = URLRequest(url: url)
		request.httpMethod = method
		for pair in (params["headers"] as? [[Any]] ?? []) where pair.count == 2 {
			if let name = pair[0] as? String, let value = pair[1] as? String, !Self.strippedRequestHeaders.contains(name.lowercased()) {
				request.setValue(value, forHTTPHeaderField: name)
			}
		}
		if request.value(forHTTPHeaderField: "Origin") == nil, method != "GET", method != "HEAD", let baseURL = registrations[extensionID]?.baseURL {
			request.setValue(baseURL.originKey, forHTTPHeaderField: "Origin")
		}
		if let bodyB64 = params["bodyBase64"] as? String, !bodyB64.isEmpty, let bodyData = Data(base64Encoded: bodyB64) {
			request.httpBody = bodyData
		}

		let cookieStore = dataStore.httpCookieStore
		struct OpaqueRedirect: Error {}
		let response: BrowserFetchSession.Response
		do {
			response = try await fetchSession.fetch(request, cookies: cookieStore) { [weak self] response, nextRequest in
				if let url = response.url {
					await Self.persistResponseCookies(from: response, for: url, into: cookieStore)
				}
				switch redirectMode {
					case "error": throw CompatBridgeError("Redirect blocked by fetch redirect='error'.")
					case "manual": throw OpaqueRedirect()
					default:
						guard let target = nextRequest.url, target.isHTTPOrHTTPS else { return false }
						return self?.hasHostAccess(for: extensionID, url: target) == true
				}
			}
		} catch is OpaqueRedirect {
			return ["opaqueRedirect": true, "url": url.absoluteString]
		}
		let http = response.http
		let data = response.data
		let finalURL = http.url ?? url
		await Self.persistResponseCookies(from: http, for: finalURL, into: cookieStore)
		let headers = Self.stringHeaderPairs(from: http).filter { !Self.strippedResponseHeaders.contains($0.0.lowercased()) }.map { [$0.0, $0.1] }
		return [
			"status": http.statusCode, "statusText": HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
			"url": finalURL.absoluteString, "redirected": response.redirected,
			"headers": headers, "bodyBase64": data.isEmpty ? "" : data.base64EncodedString(),
		]
	}

	private nonisolated static func stringHeaderPairs(from response: HTTPURLResponse) -> [(String, String)] {
		response.allHeaderFields.compactMap { k, v in (k as? String).map { ($0, String(describing: v)) } }
	}

	private static func persistResponseCookies(from response: HTTPURLResponse, for url: URL, into store: WKHTTPCookieStore) async {
		let pairs = stringHeaderPairs(from: response)
		guard pairs.contains(where: { let k = $0.0.lowercased(); return k == "set-cookie" || k == "set-cookie2" }) else { return }
		let headers = Dictionary(pairs, uniquingKeysWith: { _, new in new })
		await store.setCookies(HTTPCookie.cookies(withResponseHeaderFields: headers, for: url))
	}
}

private final class WebSocketSessionDelegate: NSObject, URLSessionWebSocketDelegate, Sendable {
	private nonisolated(unsafe) weak var bridge: ExtensionCompatBridge?
	init(bridge: ExtensionCompatBridge) {
		self.bridge = bridge
	}

	func urlSession(_: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol proto: String?) {
		let id = webSocketTask.taskIdentifier
		Task { @MainActor [weak bridge] in bridge?.handleWebSocketDelegateEvent(taskID: id, openProto: proto) }
	}

	func urlSession(_: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
		let (id, code, text) = (webSocketTask.taskIdentifier, closeCode.rawValue, reason.flatMap { String(data: $0, encoding: .utf8) } ?? "")
		Task { @MainActor [weak bridge] in bridge?.handleWebSocketDelegateEvent(taskID: id, close: (false, code, text, true)) }
	}

	func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
		let (id, err) = (task.taskIdentifier, error != nil)
		Task { @MainActor [weak bridge] in bridge?.handleWebSocketDelegateEvent(taskID: id, close: (err, err ? 1006 : 1000, "", !err)) }
	}
}
