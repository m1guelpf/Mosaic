import os
import WebKit
import Network
import Testing
import Foundation
@testable import Mosaic

extension LiveSuite {
	@Suite("Browser fetch sessions", .timeLimit(.minutes(1)))
	@MainActor
	struct BrowserFetchSessionTests {
		private struct StoppedRedirect: Error {}
		private let store = WKWebsiteDataStore.nonPersistent()

		@Test(arguments: [true, false])
		func byteLimits(declaredLength: Bool) async throws {
			let server = try await LoopbackHTTPServer.start { request in
				let body = request.path == "/exact" ? "abcd" : "abcde"
				if declaredLength { return LoopbackHTTPServer.response(body: body) }
				return Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n\(body)".utf8)
			}
			defer { server.stop() }

			for limit in [BrowserFetchSession.Limit.complete(4), .prefix(4)] {
				let session = BrowserFetchSession(limit: limit)
				defer { session.cancelAll() }
				let exact = try await session.fetch(URLRequest(url: server.url("/exact")), cookies: store.httpCookieStore)
				#expect(!exact.truncated)
				#expect(exact.data == Data("abcd".utf8))

				if case .complete = limit {
					await #expect(throws: BrowserFetchSession.ResponseTooLargeError.self) {
						_ = try await session.fetch(URLRequest(url: server.url("/large")), cookies: store.httpCookieStore)
					}
				} else {
					let large = try await session.fetch(URLRequest(url: server.url("/large")), cookies: store.httpCookieStore)
					#expect(large.truncated)
					#expect(large.data == Data("abcd".utf8))
				}
			}
		}

		@Test func redirectDecisionsAndCrossOriginAuthStripping() async throws {
			let receivedAuth = OSAllocatedUnfairLock<String?>(initialState: nil)
			let targetServer = try await LoopbackHTTPServer.start { request in
				receivedAuth.withLock { $0 = request.headers["authorization"] }
				return LoopbackHTTPServer.response(body: "other-origin")
			}
			defer { targetServer.stop() }

			let server = try await LoopbackHTTPServer.start { request in
				if request.path == "/final" { return LoopbackHTTPServer.response(body: "final") }
				if request.path == "/cross-port" {
					return LoopbackHTTPServer.response(status: "302 Found", extraHeaders: ["Location: \(targetServer.url("/").absoluteString)"])
				}
				return LoopbackHTTPServer.response(status: "302 Found", extraHeaders: ["Location: /final"], body: "original")
			}
			defer { server.stop() }
			let session = BrowserFetchSession(limit: .complete(32))
			defer { session.cancelAll() }
			let request = URLRequest(url: server.url())
			let followed = try await session.fetch(request, cookies: store.httpCookieStore)
			#expect(followed.redirected)
			#expect(!followed.truncated)
			#expect(followed.data == Data("final".utf8))

			let original = try await session.fetch(request, cookies: store.httpCookieStore) { _, _ in false }
			#expect(!original.redirected)
			#expect(original.http.statusCode == 302)
			#expect(!original.truncated)
			#expect(original.data == Data("original".utf8))

			await #expect(throws: StoppedRedirect.self) {
				_ = try await session.fetch(request, cookies: store.httpCookieStore) { _, _ in throw StoppedRedirect() }
			}

			var authRequest = URLRequest(url: server.url("/cross-port"))
			authRequest.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
			let crossPort = try await session.fetch(authRequest, cookies: store.httpCookieStore)
			#expect(crossPort.redirected && crossPort.data == Data("other-origin".utf8))
			#expect(receivedAuth.withLock { $0 } == nil)
		}

		@Test func cancelAndReuse() async throws {
			let (connections, pending) = AsyncStream<NWConnection>.makeStream()
			let server = try await LoopbackHTTPServer.startStreaming { request, connection in
				if request.path == "/wait" {
					pending.yield(connection)
				} else {
					connection.send(content: LoopbackHTTPServer.response(), completion: .contentProcessed { _ in connection.cancel() })
				}
			}
			defer { server.stop() }
			let session = BrowserFetchSession(limit: .prefix(4))
			defer { session.cancelAll() }
			let task = Task { try await session.fetch(URLRequest(url: server.url("/wait")), cookies: store.httpCookieStore) }
			var iterator = connections.makeAsyncIterator()
			let connection = try #require(await iterator.next())
			defer { connection.cancel() }
			session.cancelAll()
			let error = await #expect(throws: URLError.self) { try await task.value }
			#expect(error?.code == .cancelled)

			let precancelled = Task {
				withUnsafeCurrentTask { $0?.cancel() }
				return try await session.fetch(URLRequest(url: server.url()), cookies: store.httpCookieStore)
			}
			await #expect(throws: CancellationError.self) { try await precancelled.value }

			let response = try await session.fetch(URLRequest(url: server.url()), cookies: store.httpCookieStore)
			#expect(!response.truncated)
		}
	}
}
