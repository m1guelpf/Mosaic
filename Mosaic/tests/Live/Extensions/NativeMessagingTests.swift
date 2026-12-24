import Darwin
import WebKit
import Testing
import Foundation
@testable import Mosaic

extension LiveSuite {
	@Suite("Extensions: Native Messaging")
	@MainActor
	struct NativeMessagingTests {
		private nonisolated static func writeExecutable(_ content: String, to url: URL) throws {
			try Data(content.utf8).write(to: url)
			try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
		}

		private nonisolated static func isAlive(_ pid: pid_t) -> Bool {
			Darwin.kill(pid, 0) == 0 || errno == EPERM
		}

		@Test func `NativeMessagingBridge resolves manifests, enforces origins, and round-trips stdio`() async throws {
			try await withTempDirectory("mosaic-native-msg") { tempDir in
				let scriptURL = tempDir.appending(path: "echo_host.py")
				try Self.writeExecutable("""
				#!/usr/bin/python3
				import json, struct, sys
				raw_len = sys.stdin.buffer.read(4)
				if len(raw_len) == 4:
				    n = struct.unpack("@I", raw_len)[0]
				    msg = json.loads(sys.stdin.buffer.read(n).decode("utf-8"))
				    reply = json.dumps({"echo": msg, "origin": sys.argv[1] if len(sys.argv) > 1 else ""}).encode("utf-8")
				    sys.stdout.buffer.write(struct.pack("@I", len(reply)) + reply)
				    sys.stdout.buffer.flush()
				""", to: scriptURL)

				let allowedID = "abcdefghijklmnopponmlkjihgfedcba"
				let otherID = "ponmlkjihgfedcbaabcdefghijklmnop"
				let manifest = NativeMessagingHostManifest(
					name: "com.mosaic.echo", description: "Test echo host", path: scriptURL.path,
					type: "stdio", allowedOrigins: ["chrome-extension://\(allowedID)/"]
				)
				try JSONEncoder().encode(manifest).write(to: tempDir.appending(path: "com.mosaic.echo.json"))

				let bridge = NativeMessagingBridge(searchDirectories: [tempDir])
				#expect(throws: NativeMessagingError.invalidHostName("../bad")) { _ = try bridge.resolveHost(named: "../bad", chromeID: allowedID) }
				#expect(throws: NativeMessagingError.missingExtensionID) { _ = try bridge.resolveHost(named: "com.mosaic.echo", chromeID: nil) }
				#expect(throws: NativeMessagingError.originNotAllowed(otherID)) { _ = try bridge.resolveHost(named: "com.mosaic.echo", chromeID: otherID) }
				#expect(throws: NativeMessagingError.hostNotFound("com.mosaic.missing")) { _ = try bridge.resolveHost(named: "com.mosaic.missing", chromeID: allowedID) }

				let result = try await bridge.sendOneShot(jsonObject: ["ping": 42], extensionID: UUID(), hostName: manifest.name, chromeID: allowedID)
				let reply = try #require(result as? [String: Any])
				#expect((reply["origin"] as? String) == "chrome-extension://\(allowedID)/")
				#expect(((reply["echo"] as? [String: Int])?["ping"]) == 42)
				await bridge.shutdownAndWait(timeout: .milliseconds(300))
				#expect(!bridge.hasPendingProcesses)
			}
		}

		@Test func `NativeMessagingBridge escalates stubborn hosts to SIGKILL, kills wrapper grandchildren, handles leaked FDs, and caps sessions`() async throws {
			try await withTempDirectory("mosaic-native-lifecycle") { tempDir in
				let allowedID = "abcdefghijklmnopponmlkjihgfedcba"
				let extID = UUID()

				func makeHost(_ name: String, ext: String = "py", body: String) throws -> NativeMessagingHostManifest {
					let scriptURL = tempDir.appending(path: "\(name).\(ext)")
					try Self.writeExecutable(body, to: scriptURL)
					let manifest = NativeMessagingHostManifest(name: name, path: scriptURL.path, allowedOrigins: ["chrome-extension://\(allowedID)/"])
					try JSONEncoder().encode(manifest).write(to: tempDir.appending(path: "\(name).json"))
					return manifest
				}

				let multiHost = try makeHost("com.mosaic.multi", body: """
				#!/usr/bin/python3
				import json, os, signal, struct, sys, time
				def read_msg():
				    h = sys.stdin.buffer.read(4)
				    return json.loads(sys.stdin.buffer.read(struct.unpack("@I", h)[0])) if len(h) == 4 else None
				def write_msg(obj):
				    raw = json.dumps(obj).encode("utf-8")
				    sys.stdout.buffer.write(struct.pack("@I", len(raw)) + raw)
				    sys.stdout.buffer.flush()
				msg = read_msg() or {}
				mode = msg.get("mode", "echo")
				if mode == "echo": write_msg(msg)
				elif mode == "stubborn":
				    signal.signal(signal.SIGTERM, signal.SIG_IGN)
				    write_msg({"pid": os.getpid()})
				    while True: time.sleep(10)
				elif mode == "sleep":
				    signal.signal(signal.SIGTERM, signal.SIG_IGN)
				    while True: time.sleep(10)
				elif mode in ("fork_reply", "fork_silent"):
				    pid = os.fork()
				    if pid == 0:
				        signal.signal(signal.SIGTERM, signal.SIG_IGN)
				        while True: time.sleep(10)
				    if mode == "fork_reply": write_msg({"child_pid": pid})
				    os._exit(0)
				""")
				let wrapperHost = try makeHost("com.mosaic.wrapper", ext: "sh", body: "#!/bin/sh\n\"\(multiHost.path)\" \"$@\"\n")

				@MainActor func roundTrip(_ bridge: NativeMessagingBridge, _ manifest: NativeMessagingHostManifest, _ payload: [String: Any]) async throws -> [String: Any] {
					let reply = try await bridge.sendOneShot(jsonObject: payload, extensionID: extID, hostName: manifest.name, chromeID: allowedID)
					return try #require(reply as? [String: Any])
				}

				let fastBridge = NativeMessagingBridge(searchDirectories: [tempDir], eofGrace: .milliseconds(40), sigtermGrace: .milliseconds(80))

				let stubbornPID = try pid_t(#require(try (await roundTrip(fastBridge, multiHost, ["mode": "stubborn"]))["pid"] as? Int))
				#expect(await eventually(timeout: .seconds(2)) { !Self.isAlive(stubbornPID) && !fastBridge.hasPendingProcesses })

				let grandchildPID = try pid_t(#require(try (await roundTrip(fastBridge, wrapperHost, ["mode": "stubborn"]))["pid"] as? Int))
				#expect(await eventually(timeout: .seconds(2)) { !Self.isAlive(grandchildPID) })

				let leakedPID = try pid_t(#require(try (await roundTrip(fastBridge, multiHost, ["mode": "fork_reply"]))["child_pid"] as? Int))
				#expect(await eventually(timeout: .seconds(2)) { !Self.isAlive(leakedPID) })
				await #expect(throws: NativeMessagingError.hostExitedWithoutReply) {
					_ = try await roundTrip(fastBridge, multiHost, ["mode": "fork_silent"])
				}
				await fastBridge.shutdownAndWait(timeout: .milliseconds(300))

				let bigString = String(repeating: "A", count: 300_000)
				#expect(try ((await roundTrip(fastBridge, multiHost, ["mode": "echo", "blob": bigString]))["blob"] as? String) == bigString)
				await fastBridge.shutdownAndWait(timeout: .milliseconds(300))
				let fdBaseline = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
				for i in 0..<8 {
					#expect(try ((await roundTrip(fastBridge, multiHost, ["mode": "echo", "n": i]))["n"] as? Int) == i)
				}
				await fastBridge.shutdownAndWait(timeout: .milliseconds(300))
				let fdAfter = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
				#expect(fdAfter <= fdBaseline + 4)

				let cappedBridge = NativeMessagingBridge(
					searchDirectories: [tempDir], maxSessionsPerExtension: 2, maxTotalSessions: 2,
					eofGrace: .seconds(10), sigtermGrace: .seconds(30)
				)
				let tasks = (0..<2).map { _ in
					Task { @MainActor in
						_ = try await roundTrip(cappedBridge, multiHost, ["mode": "sleep"])
					}
				}
				#expect(await eventually(timeout: .seconds(2)) { cappedBridge.activeProcessIDs.count == 2 })
				#expect(!cappedBridge.hasOpenPort(for: extID))
				let spawnedPIDs = cappedBridge.activeProcessIDs
				await #expect(throws: NativeMessagingError.tooManySessions) {
					_ = try await roundTrip(cappedBridge, multiHost, ["op": "ping"])
				}

				tasks[0].cancel()
				await #expect(throws: CancellationError.self) { _ = try await tasks[0].value }
				#expect(cappedBridge.activeProcessIDs.count == 1)

				let start = ContinuousClock.now
				await cappedBridge.shutdownAndWait(timeout: .milliseconds(120))
				#expect(ContinuousClock.now - start < .seconds(2) && !cappedBridge.hasPendingProcesses)
				for pid in spawnedPIDs {
					#expect(await eventually(timeout: .seconds(1)) { !Self.isAlive(pid) })
				}
				await #expect(throws: NativeMessagingError.hostExitedWithoutReply) { _ = try await tasks[1].value }
			}
		}

		@Test func `Native messages round-trip, bad JSON disconnects, and reload and unload release old hosts`() async throws {
			try await withTempDirectory("mosaic-live-native") { tempRoot in
				let storeRoot = tempRoot.appending(path: "store", directoryHint: .isDirectory)
				let hostsDir = tempRoot.appending(path: "hosts", directoryHint: .isDirectory)
				try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
				try FileManager.default.createDirectory(at: hostsDir, withIntermediateDirectories: true)

				let (crxData, chromeID) = try CRX3Fixture.buildSigned(files: [
					"manifest.json": #"{"manifest_version":3,"name":"Native Live","version":"1.0.0","description":"test","background":{"service_worker":"bg.js","type":"module"},"permissions":["nativeMessaging"]}"#,
					"reload.html": "<!doctype html><meta charset=utf-8>",
					"bg.js": """
					browser.runtime.onMessage.addListener(async () => {
					  const oneShot = await browser.runtime.sendNativeMessage("com.mosaic.liveport", { seq: 1 });
					  if (oneShot?.pong !== 1) throw new Error("Bad oneShot");
					  const port = browser.runtime.connectNative("com.mosaic.liveport");
					  const portPid = await new Promise((resolve, reject) => {
					    const t = setTimeout(() => reject(new Error("Port timeout")), 4000);
					    let count = 0;
					    port.onMessage.addListener(msg => {
					      if (++count === 1) {
					        if (msg.pong !== 10) { clearTimeout(t); reject(new Error("Bad msg 1")); return; }
					        port.postMessage({ seq: 20 });
					      } else {
					        clearTimeout(t);
					        msg.pong === 20 ? resolve(msg.pid) : reject(new Error("Bad msg 2"));
					      }
					    });
					    port.onDisconnect.addListener(() => { clearTimeout(t); reject(new Error("Unexpected disconnect")); });
					    port.postMessage({ seq: 10 });
					  });
					  const badPort = browser.runtime.connectNative("com.mosaic.liveport");
					  await new Promise((resolve, reject) => {
					    const t = setTimeout(() => reject(new Error("Bad JSON did not disconnect")), 4000);
					    badPort.onDisconnect.addListener(() => { clearTimeout(t); resolve(); });
					    badPort.postMessage({ mode: "bad_json" });
					  });
					  return portPid;
					});
					""",
				])

				let hostURL = hostsDir.appending(path: "port_host.py")
				try Self.writeExecutable("""
				#!/usr/bin/python3
				import json, os, signal, struct, sys
				signal.signal(signal.SIGTERM, signal.SIG_IGN)
				while True:
				    h = sys.stdin.buffer.read(4)
				    if len(h) < 4: break
				    msg = json.loads(sys.stdin.buffer.read(struct.unpack("@I", h)[0]))
				    raw = b"{not valid json" if msg.get("mode") == "bad_json" else json.dumps({"pong": msg.get("seq"), "pid": os.getpid()}).encode("utf-8")
				    sys.stdout.buffer.write(struct.pack("@I", len(raw)) + raw)
				    sys.stdout.buffer.flush()
				""", to: hostURL)
				let hostManifest = NativeMessagingHostManifest(name: "com.mosaic.liveport", path: hostURL.path, allowedOrigins: ["chrome-extension://\(chromeID)/"])
				try JSONEncoder().encode(hostManifest).write(to: hostsDir.appending(path: "com.mosaic.liveport.json"))

				let profileID = try await ExtensionHarness.seededProfileID()
				let nativeBridge = NativeMessagingBridge(searchDirectories: [hostsDir], maxSessionsPerExtension: 2, eofGrace: .milliseconds(40), sigtermGrace: .milliseconds(80))
				let manager = ExtensionManager(storageRoot: storeRoot, nativeMessaging: nativeBridge, notifications: TestNotificationClient(), downloader: { _ in crxData })
				manager.dataStoreProvider = { _ in .nonPersistent() }

				let record = try await manager.installFromChromeWebStore(chromeID, profileID: profileID)
				let context = try #require(manager.controller(for: profileID).extensionContexts.first)
				let page = WKWebView(frame: .zero, configuration: try #require(context.webViewConfiguration))
				page.load(URLRequest(url: context.baseURL.appending(path: "reload.html")))
				try #require(await eventually { !page.isLoading && page.url != nil })

				@MainActor func connect() async throws -> pid_t {
					try await context.loadBackgroundContent()
					let pid: Int? = try await page.asyncJS("return await browser.runtime.sendMessage('connect')")
					let host = try pid_t(#require(pid))
					#expect(nativeBridge.activeProcessIDs == [host] && nativeBridge.hasOpenPort(for: record.id))
					return host
				}

				let livePortPID = try await connect()
				// Check cleanup before a new request can start another host.
				_ = try await page.evaluateJavaScript("browser.runtime.reload()")
				try #require(await eventually { !Self.isAlive(livePortPID) && !nativeBridge.hasPendingProcesses })

				let newPortPID = try await connect()
				#expect(newPortPID != livePortPID)
				await manager.uninstall(record.id)
				#expect(!nativeBridge.hasOpenPort(for: record.id))
				#expect(await eventually(timeout: .seconds(2)) { !Self.isAlive(newPortPID) && !nativeBridge.hasPendingProcesses })
			}
		}
	}
}
