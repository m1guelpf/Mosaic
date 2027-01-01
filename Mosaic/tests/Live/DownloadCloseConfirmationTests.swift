import os
import AppKit
import WebKit
import Network
import Testing
import Foundation
@testable import Mosaic

extension LiveSuite {
	@Suite("Download Close Confirmation")
	@MainActor
	struct DownloadCloseConfirmationTests {
		@MainActor
		private final class ClosePromptProbe {
			var alerts: [NSAlert] = []
			var allowClose = false
		}

		private func startHeldDownloadServer() async throws -> (server: LoopbackHTTPServer, release: @Sendable () -> Void) {
			let heldConnections = OSAllocatedUnfairLock(initialState: [NWConnection]())
			let firstChunk = Data(repeating: 0x41, count: 16 * 1024)
			let totalSize = firstChunk.count * 4
			let server = try await LoopbackHTTPServer.startStreaming { req, conn in
				if req.path == "/slow.bin" {
					let header = Data(
						"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"archive.bin\"\r\nContent-Length: \(totalSize)\r\nConnection: close\r\n\r\n".utf8
					)
					conn.send(content: header + firstChunk, completion: .contentProcessed { _ in
						heldConnections.withLock { $0.append(conn) }
					})
				} else {
					let html = "<!doctype html><html><body><a id=\"dl\" href=\"/slow.bin\">Download</a></body></html>"
					let reply = LoopbackHTTPServer.response(body: html)
					conn.send(content: reply, completion: .contentProcessed { _ in conn.cancel() })
				}
			}
			let release: @Sendable () -> Void = {
				let conns = heldConnections.withLock { let all = $0; $0.removeAll(); return all }
				conns.forEach { $0.cancel() }
			}
			return (server, release)
		}

		@Test func `Incognito window confirms before closing during active download and cancels transfer on confirm`() async throws {
			let (server, releaseConnections) = try await startHeldDownloadServer()
			defer {
				releaseConnections()
				server.stop()
			}

			try await withTempDirectory("mosaic-dl-incognito") { dlDir in
				let downloads = DownloadManager(destinationDirectory: dlDir)
				let privateStore = BrowserStore.makePrivate()
				try await withMainWindow(store: privateStore, downloadManager: downloads) { controller, _, window in
					let tab = try #require(privateStore.openTab(url: server.url("/"), kind: .today, select: true))
					let session = controller.ensureTabSession(for: tab, restoreFromDisk: false)
					session.webView.load(URLRequest(url: server.url("/slow.bin")))

					let profileID = try #require(privateStore.activeProfile?.id)
					#expect(await eventually {
						downloads.activeDownloadCount() == 1 && downloads.activeDownloadCount(profileID: profileID) == 1
					})

					let probe = ClosePromptProbe()
					controller.confirmActiveDownloadsClose = { alert, _ in
						probe.alerts.append(alert)
						return probe.allowClose
					}

					// Canceling the sheet keeps the Incognito window open and download running.
					#expect(controller.windowShouldClose(window) == false)
					#expect(await eventually { probe.alerts.count == 1 && !controller.isConfirmingClose })
					#expect(probe.alerts.first?.messageText == "Are you sure you want to close this Incognito window?")
					#expect(window.isVisible)
					#expect(downloads.activeDownloadCount() == 1)

					// Confirming closes the Incognito window and cancels the private download.
					probe.allowClose = true
					#expect(controller.windowShouldClose(window) == false)
					#expect(await eventually { !window.isVisible })
					#expect(probe.alerts.count == 2)
					#expect(downloads.activeDownloadCount() == 0)
					#expect(downloads.items.first?.status == .cancelled)
				}
			}
		}

		@Test func `Re-entering windowShouldClose while confirming does not bypass an open confirmation sheet`() async throws {
			let (server, releaseConnections) = try await startHeldDownloadServer()
			defer {
				releaseConnections()
				server.stop()
			}

			try await withTempDirectory("mosaic-dl-reentry") { dlDir in
				let downloads = DownloadManager(destinationDirectory: dlDir)
				let privateStore = BrowserStore.makePrivate()
				try await withMainWindow(store: privateStore, downloadManager: downloads) { controller, _, window in
					let tab = try #require(privateStore.openTab(url: server.url("/"), kind: .today, select: true))
					let session = controller.ensureTabSession(for: tab, restoreFromDisk: false)
					session.webView.load(URLRequest(url: server.url("/slow.bin")))
					#expect(await eventually { downloads.activeDownloadCount() == 1 })

					var replyPrompt: CheckedContinuation<Bool, Never>?
					controller.confirmActiveDownloadsClose = { _, _ in
						await withCheckedContinuation { replyPrompt = $0 }
					}

					#expect(controller.windowShouldClose(window) == false)
					#expect(await eventually { controller.isConfirmingClose && replyPrompt != nil })

					// Even if the download ends while the confirmation sheet is open, another close attempt must not bypass it.
					await downloads.cancelAllActive(timeout: .seconds(2))
					#expect(downloads.activeDownloadCount() == 0)
					#expect(controller.windowShouldClose(window) == false)
					#expect(window.isVisible)

					replyPrompt?.resume(returning: false)
					#expect(await eventually { !controller.isConfirmingClose })
					#expect(window.isVisible)
					#expect(controller.windowShouldClose(window) == true)
				}
			}
		}

		@Test func `Regular window closes without prompting during active download and cancelAllActive cancels transfer`() async throws {
			let (server, releaseConnections) = try await startHeldDownloadServer()
			defer {
				releaseConnections()
				server.stop()
			}

			try await withTempDirectory("mosaic-dl-regular") { dlDir in
				let downloads = DownloadManager(destinationDirectory: dlDir)
				let store = BrowserStore()
				try await withMainWindow(store: store, downloadManager: downloads) { controller, _, window in
					let tab = try #require(store.openTab(url: server.url("/"), kind: .today, select: true))
					let session = controller.ensureTabSession(for: tab, restoreFromDisk: false)
					session.webView.load(URLRequest(url: server.url("/slow.bin")))

					#expect(await eventually { downloads.activeDownloadCount() == 1 })

					let probe = ClosePromptProbe()
					controller.confirmActiveDownloadsClose = { alert, _ in
						probe.alerts.append(alert)
						return false
					}

					// Closing the regular window leaves Mosaic running in the background, so no close prompt is shown.
					#expect(controller.windowShouldClose(window) == true)
					#expect(probe.alerts.isEmpty)
					#expect(downloads.activeDownloadCount() == 1)

					// Quitting Mosaic cancels active WebKit transfers cleanly.
					await downloads.cancelAllActive(timeout: .seconds(2))
					#expect(downloads.activeDownloadCount() == 0)
					#expect(downloads.items.first?.status == .cancelled)
				}
			}
		}

		@Test func `cancelAllActive cancels a pending Save As download while the save panel is open`() async throws {
			let (connections, pendingConnections) = AsyncStream<NWConnection>.makeStream()
			let server = try await LoopbackHTTPServer.startStreaming { _, conn in
				pendingConnections.yield(conn)
			}
			defer { server.stop() }

			try await withTempDirectory("mosaic-dl-saveas") { dlDir in
				let downloads = DownloadManager(destinationDirectory: dlDir)
				var releasePanel: CheckedContinuation<URL?, Never>?
				var panelOpened = false
				downloads.savePanelPresenter = { _, _, _ in
					panelOpened = true
					return await withCheckedContinuation { continuation in
						releasePanel = continuation
					}
				}

				try await withWebView(downloadManager: downloads) { webView, delegate, _ in
					let download = await webView.startDownload(using: URLRequest(url: server.url("/save-as.bin")))
					delegate.attachDownload(download, promptForDestination: true)

					var iterator = connections.makeAsyncIterator()
					let conn = try #require(await iterator.next())
					let reply = LoopbackHTTPServer.response(
						contentType: "application/octet-stream",
						extraHeaders: ["Content-Disposition: attachment; filename=\"save-as.bin\""],
						body: "payload"
					)
					conn.send(content: reply, completion: .contentProcessed { _ in conn.cancel() })

					#expect(await eventually { panelOpened && downloads.hasPendingTransfers })
					await downloads.cancelAllActive(timeout: .seconds(2))
					#expect(!downloads.hasPendingTransfers)

					let chosen = dlDir.appending(path: "save-as.bin")
					releasePanel?.resume(returning: chosen)
					try? await Task.sleep(for: .milliseconds(50))
					#expect(downloads.items.isEmpty)
					#expect(!FileManager.default.fileExists(atPath: chosen.path(percentEncoded: false)))
				}
			}
		}
	}
}
