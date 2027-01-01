import WebKit
import Foundation
import Synchronization

@MainActor
final class BrowserFetchSession {
	enum Limit: Sendable {
		case complete(Int)
		case prefix(Int)

		var bytes: Int {
			switch self {
				case let .complete(bytes), let .prefix(bytes): bytes
			}
		}
	}

	typealias RedirectHandler = @MainActor (HTTPURLResponse, URLRequest) async throws -> Bool

	struct ResponseTooLargeError: Error, LocalizedError, Equatable, Sendable {
		var errorDescription: String? {
			"Response exceeded maximum size."
		}
	}

	struct Response: Sendable {
		let http: HTTPURLResponse
		let data: Data
		let redirected: Bool
		let truncated: Bool
	}

	private static let defaultUserAgent =
		"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) \(MosaicEngineRuntime.safariUserAgentToken)"

	private let limit: Limit
	private var session: URLSession?

	init(limit: Limit) {
		self.limit = limit
	}

	isolated deinit {
		session?.invalidateAndCancel()
	}

	func cancelAll() {
		session?.invalidateAndCancel()
		session = nil
	}

	func fetch(
		_ request: URLRequest,
		cookies: WKHTTPCookieStore,
		shouldFollowRedirect: @escaping RedirectHandler = { _, _ in true }
	) async throws -> Response {
		var request = request
		if request.value(forHTTPHeaderField: "User-Agent") == nil {
			request.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
		}
		await Self.applyCookies(from: cookies, to: &request)
		try Task.checkCancellation()
		let transfer = Transfer(limit: limit, cookies: cookies, shouldFollowRedirect: shouldFollowRedirect)
		return try await transfer.fetch(request, in: activeSession())
	}

	private func activeSession() -> URLSession {
		if let session { return session }
		let cfg = URLSessionConfiguration.ephemeral
		cfg.httpShouldSetCookies = false
		cfg.httpCookieAcceptPolicy = .never
		cfg.httpCookieStorage = nil
		cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
		cfg.urlCache = nil
		cfg.timeoutIntervalForRequest = 30
		cfg.timeoutIntervalForResource = 60
		let session = URLSession(configuration: cfg)
		self.session = session
		return session
	}

	private static func applyCookies(from store: WKHTTPCookieStore, to request: inout URLRequest) async {
		guard let url = request.url else { return }
		let matched = cookiesMatching(url, from: await store.allCookies())
		if !matched.isEmpty, let header = HTTPCookie.requestHeaderFields(with: matched)["Cookie"], !header.isEmpty {
			request.setValue(header, forHTTPHeaderField: "Cookie")
		}
	}

	nonisolated static func cookiesMatching(_ url: URL, from all: [HTTPCookie], now: Date = Date()) -> [HTTPCookie] {
		guard let host = url.normalizedHost else { return [] }
		let (isHTTPS, path) = (url.isHTTPS, url.path.isEmpty ? "/" : url.path)
		return all.filter { cookie in
			if let expires = cookie.expiresDate, expires <= now {
				return false
			}
			if cookie.isSecure, !isHTTPS {
				return false
			}
			let domain = cookie.domain.lowercased()
			if domain.hasPrefix(".") {
				let bare = String(domain.dropFirst())
				guard host == bare || host.hasSuffix("." + bare) else { return false }
			} else if host != domain {
				return false
			}
			let cp = cookie.path.isEmpty ? "/" : cookie.path
			return path == cp || (cp.hasSuffix("/") ? path.hasPrefix(cp) : path.hasPrefix(cp + "/"))
		}.sorted { $0.path.count > $1.path.count }
	}

	private final class Transfer: NSObject, URLSessionDataDelegate, Sendable {
		private typealias Outcome = Result<Response, any Error>

		private struct State: Sendable {
			var data = Data()
			var redirected = false
			var truncated = false
			var abortError: (any Error)?
			var continuation: CheckedContinuation<Outcome, Never>?
			var result: Outcome?
		}

		private let limit: Limit
		private let cookies: WKHTTPCookieStore
		private let shouldFollowRedirect: RedirectHandler
		private let state = Mutex(State())

		init(limit: Limit, cookies: WKHTTPCookieStore, shouldFollowRedirect: @escaping RedirectHandler) {
			self.limit = limit
			self.cookies = cookies
			self.shouldFollowRedirect = shouldFollowRedirect
		}

		@MainActor
		func fetch(_ request: URLRequest, in session: URLSession) async throws -> Response {
			let task = session.dataTask(with: request)
			task.delegate = self
			let result = await withTaskCancellationHandler {
				await withCheckedContinuation { continuation in
					let finished = state.withLock { s -> Outcome? in
						if let result = s.result { return result }
						s.continuation = continuation
						return nil
					}
					if let finished {
						continuation.resume(returning: finished)
					} else {
						task.resume()
					}
				}
			} onCancel: {
				task.cancel()
			}
			try Task.checkCancellation()
			return try result.get()
		}

		@MainActor
		func urlSession(_: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
			do {
				guard try await shouldFollowRedirect(response, request) else { return nil }
			} catch {
				state.withLock { $0.abortError = error }
				task.cancel()
				return nil
			}
			guard let url = request.url, url.isHTTPOrHTTPS else { return nil }
			var updated = request
			updated.setValue(nil, forHTTPHeaderField: "Cookie")
			if response.url?.originKey != url.originKey {
				updated.setValue(nil, forHTTPHeaderField: "Authorization")
			}
			await BrowserFetchSession.applyCookies(from: cookies, to: &updated)
			state.withLock { $0.redirected = true }
			return updated
		}

		func urlSession(
			_: URLSession,
			dataTask _: URLSessionDataTask,
			didReceive response: URLResponse,
			completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
		) {
			let disposition: URLSession.ResponseDisposition = state.withLock {
				guard $0.abortError == nil, !$0.truncated else { return .cancel }
				guard response is HTTPURLResponse else {
					$0.abortError = URLError(.badServerResponse)
					return .cancel
				}
				if case let .complete(maxBytes) = limit, response.expectedContentLength > maxBytes {
					$0.abortError = ResponseTooLargeError()
					return .cancel
				}
				return .allow
			}
			completionHandler(disposition)
		}

		func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
			let shouldCancel = state.withLock {
				guard $0.abortError == nil, !$0.truncated else { return false }
				let remaining = limit.bytes - $0.data.count
				guard chunk.count > remaining else {
					$0.data.append(chunk)
					return false
				}
				if case .complete = limit {
					$0.data.removeAll(keepingCapacity: false)
					$0.abortError = ResponseTooLargeError()
				} else {
					$0.data.append(chunk.prefix(remaining))
					$0.truncated = true
				}
				return true
			}
			if shouldCancel { dataTask.cancel() }
		}

		func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
			let (continuation, result) = state.withLock { s -> (CheckedContinuation<Outcome, Never>?, Outcome) in
				let res: Outcome = if let abort = s.abortError {
					.failure(abort)
				} else if let error, !(s.truncated && (error as? URLError)?.code == .cancelled) {
					.failure(error)
				} else if let http = task.response as? HTTPURLResponse {
					.success(Response(http: http, data: s.data, redirected: s.redirected, truncated: s.truncated))
				} else {
					.failure(URLError(.badServerResponse))
				}
				s.data = Data()
				s.result = res
				let continuation = s.continuation
				s.continuation = nil
				return (continuation, res)
			}
			continuation?.resume(returning: result)
		}
	}
}
