import AppKit
import WebKit
import Network
import Testing
import Foundation
@testable import Mosaic
import UserNotifications

extension LiveSuite {
	@Suite("Extensions: Compat Bridge & Shims")
	@MainActor
	struct ExtensionCompatTests {
		@Test func `Detached getURL loads a resource in the service worker and the content script`() async throws {
			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": """
				{
				  "manifest_version": 3, "name": "Resource test", "version": "1", "description": "test",
				  "background": { "service_worker": "probe.js" },
				  "permissions": ["notifications"],
				  "content_scripts": [{ "matches": ["https://probe.invalid/*"], "js": ["probe.js"] }],
				  "web_accessible_resources": [{ "matches": ["https://probe.invalid/*"], "resources": ["strings.json"] }]
				}
				""",
				"strings.json": #"{"message":"ready"}"#,
				"probe.js": """
				async function loadMessage() {
				  const { getURL } = chrome.runtime;
				  const url = getURL('strings.json');
				  if (!url) return 'unresolved';
				  const response = await fetch(url);
				  return (await response.json()).message;
				}
				loadMessage().then(message => {
				  if (typeof document === 'undefined') {
				    chrome.notifications.create('worker', { type: 'basic', title: 'Result', message });
				  } else {
				    document.body.textContent = message;
				  }
				});
				""",
			]) { ext in
				let worker = try await ext.waitForNotification("worker")
				#expect(worker.body == "ready")

				let config = WKWebViewConfiguration()
				config.websiteDataStore = ext.dataStore
				config.webExtensionController = ext.controller
				let webView = WKWebView(frame: .zero, configuration: config)
				try await webView.loadHTMLAndWait("<body></body>", baseURL: URL(string: "https://probe.invalid/")!)
				var result: String?
				_ = await eventually {
					result = try? await webView.js("document.body.textContent")
					return result?.isEmpty == false
				}
				#expect(result == "ready")
			}
		}

		@Test func `Service worker notifications create, update, getAll, and round-trip button and click events`() async throws {
			var capturedNotifications: TestNotificationClient?
			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"Notif Ext","version":"1.0","description":"test","background":{"service_worker":"worker.js","type":"module"},"permissions":["notifications"]}"#,
				"worker.js": """
				const events = [];
				chrome.notifications.onClicked.addListener(id => {
				  events.push('clicked:' + id);
				  chrome.notifications.create('ack-' + id, { type: 'basic', title: 'Ack', message: events.join(',') });
				});
				chrome.notifications.onButtonClicked.addListener((id, idx) => events.push('btn:' + id + ':' + idx));
				(async () => {
				  const perm = await browser.notifications.getPermissionLevel();
				  if (perm !== 'granted') throw new Error('perm:' + perm);
				  const nid = await browser.notifications.create('n1', { type: 'basic', title: 'Hello', message: 'World', buttons: [{ title: 'Open' }] });
				  const updated = await chrome.notifications.update('n1', { message: 'Updated' });
				  const missing = await chrome.notifications.update('nope', { message: 'X' });
				  const all = await browser.notifications.getAll();
				  if (nid !== 'n1' || !updated || missing || !all.n1) throw new Error('bad state');
				  await browser.notifications.create('ready', { type: 'basic', title: 'OK', message: 'ok' });
				})().catch(e => browser.notifications.create('err', { type: 'basic', title: 'ERR', message: String(e) }));
				""",
			]) { ext in
				capturedNotifications = ext.notifications
				_ = try await ext.waitForNotification("ready")
				let n1Key = ext.notificationKey("n1")
				#expect(ext.notifications.delivered[n1Key]?.body == "Updated" && ext.notifications.delivered[n1Key]?.buttonTitles == ["Open"])

				ext.notifications.simulateAction("btn-0", identifier: n1Key)
				ext.notifications.simulateAction(UNNotificationDefaultActionIdentifier, identifier: n1Key)
				let ack = try await ext.waitForNotification("ack-n1", errorID: nil)
				#expect(ack.body == "btn:n1:0,clicked:n1")
			}
			#expect(capturedNotifications?.delivered.isEmpty == true)
		}

		@Test func `Service worker webRequest.onAuthRequired returns credentials, cancels, and skips non-matching URLs`() async throws {
			let profileID = try await ExtensionHarness.seededProfileID()
			let tabID = UUID()
			let browserHost = TestExtensionTabHost(profileID: profileID, tabID: tabID)

			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"Auth Ext","version":"1.0","description":"test","background":{"service_worker":"worker.js","type":"module"},"host_permissions":["<all_urls>"],"permissions":["webRequest","webRequestAuthProvider","notifications"]}"#,
				"worker.js": """
				browser.webRequest.onAuthRequired.addListener(
				  (details, callback) => {
				    const run = async () => {
				      if (details.url.includes('cancel.example')) return { cancel: true };
				      if (details.url.includes('auth.example') && details.realm === 'Vault' && details.scheme === 'basic') {
				        return { authCredentials: { username: 'alice', password: 'secret-' + details.tabId } };
				      }
				      return {};
				    };
				    run().then(callback);
				  },
				  { urls: ['https://*.example/*'] },
				  ['asyncBlocking']
				);
				browser.notifications.create('ready', { type: 'basic', title: 'OK', message: 'ready' });
				""",
			], browserHost: browserHost) { ext in
				ext.manager.notifyTabOpened(tabID, profileID: ext.profileID)
				_ = try await ext.waitForNotification("ready", errorID: nil)

				let authInfo = WebAuthChallengeInfo(requestID: "1", url: URL(string: "https://auth.example/private")!, scheme: "basic", realm: "Vault", host: "auth.example", port: 443, isProxy: false, isMainFrame: true)
				if case let .credential(user, pass) = await ext.manager.handleAuthChallenge(authInfo, tabID: tabID, profileID: ext.profileID) {
					#expect(user == "alice" && pass.hasPrefix("secret-") && pass != "secret--1")
				} else {
					Issue.record("Expected credential response")
				}

				let cancelInfo = WebAuthChallengeInfo(requestID: "2", url: URL(string: "https://cancel.example/secret")!, scheme: "basic", realm: "", host: "cancel.example", port: 443, isProxy: false, isMainFrame: true)
				#expect(await ext.manager.handleAuthChallenge(cancelInfo, tabID: tabID, profileID: ext.profileID) == .cancel)

				let skipInfo = WebAuthChallengeInfo(requestID: "3", url: URL(string: "https://other.org/path")!, scheme: "basic", realm: "", host: "other.org", port: 443, isProxy: false, isMainFrame: true)
				#expect(await ext.manager.handleAuthChallenge(skipInfo, tabID: tabID, profileID: ext.profileID) == .defaultHandling)
			}
		}

		@Test func `Service worker privacy.services and storage.managed support get, set, clear, and defaults`() async throws {
			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"Privacy Ext","version":"1.0","description":"test","background":{"service_worker":"worker.js","type":"module"},"storage":{"managed_schema":"schema.json"},"permissions":["storage","privacy","notifications"]}"#,
				"schema.json": #"{"type":"object"}"#,
				"worker.js": """
				(async () => {
				  const initial = await new Promise(r => chrome.privacy.services.passwordSavingEnabled.get({}, r));
				  if (initial.value !== false || initial.levelOfControl !== 'controllable_by_this_extension') throw new Error('initial');
				  await chrome.privacy.services.passwordSavingEnabled.set({ value: true });
				  const afterSet = await chrome.privacy.services.passwordSavingEnabled.get({});
				  if (afterSet.value !== true || afterSet.levelOfControl !== 'controlled_by_this_extension') throw new Error('set');
				  await chrome.privacy.services.passwordSavingEnabled.clear({});
				  const afterClear = await chrome.privacy.services.passwordSavingEnabled.get({});
				  if (afterClear.value !== false || afterClear.levelOfControl !== 'controllable_by_this_extension') throw new Error('clear');

				  const managedEmpty = await browser.storage.managed.get('policyKey');
				  const managedDefaults = await browser.storage.managed.get({ fallback: 42 });
				  const managedKeys = await browser.storage.managed.getKeys();
				  const managedBytes = await new Promise(r => chrome.storage.managed.getBytesInUse(r));
				  const fn = () => {};
				  browser.storage.managed.onChanged.addListener(fn);
				  const has = browser.storage.managed.onChanged.hasListener(fn);
				  browser.storage.managed.onChanged.removeListener(fn);
				  if (Object.keys(managedEmpty).length !== 0 || managedDefaults.fallback !== 42 || managedKeys.length !== 0 || managedBytes !== 0 || !has) throw new Error('managed');
				  await browser.notifications.create('ok', { type: 'basic', title: 'OK', message: 'ok' });
				})().catch(e => browser.notifications.create('err', { type: 'basic', title: 'ERR', message: String(e) }));
				""",
			]) { ext in
				_ = try await ext.waitForNotification("ok")
				#expect(ext.manager.runtimeErrors[ext.record.id] == nil)
			}
		}

		@Test func `Service worker downloads complete with filename delta and reject path traversal`() async throws {
			try await withTempDirectory("mosaic-compat-dl") { dlDir in
				let dlManager = DownloadManager(destinationDirectory: dlDir)
				try await ExtensionHarness.withUnpacked(files: [
					"manifest.json": #"{"manifest_version":3,"name":"DL Ext","version":"1.0","description":"test","background":{"service_worker":"worker.js","type":"module"},"permissions":["downloads","notifications"]}"#,
					"worker.js": """
					(async () => {
					  const payload = 'data:attachment/file;base64,' + btoa('hello 1p export');
					  let gotFilename = '';
					  const dlId = await browser.downloads.download({ url: payload, filename: 'sub/export.txt' });
					  await new Promise((resolve, reject) => {
					    const t = setTimeout(() => reject(new Error('timeout')), 10000);
					    const onChanged = delta => {
					      if (delta.id === dlId && delta.filename?.current) gotFilename = delta.filename.current;
					      if (delta.id === dlId && delta.state?.current === 'complete') {
					        clearTimeout(t); browser.downloads.onChanged.removeListener(onChanged); resolve();
					      }
					    };
					    browser.downloads.onChanged.addListener(onChanged);
					  });
					  if (!gotFilename.endsWith('/sub/export.txt')) throw new Error('filename:' + gotFilename);
					  const found = await browser.downloads.search({ id: dlId });
					  if (found.length !== 1 || found[0].state !== 'complete' || !found[0].exists) throw new Error('search');
					  let rejected = false;
					  try { await browser.downloads.download({ url: payload, filename: '../escape.txt' }); } catch { rejected = true; }
					  if (!rejected) throw new Error('traversal not rejected');
					  await browser.notifications.create('ok', { type: 'basic', title: 'OK', message: String(dlId) });
					})().catch(e => browser.notifications.create('err', { type: 'basic', title: 'ERR', message: String(e) }));
					""",
				], downloadManager: dlManager) { ext in
					let ok = try await ext.waitForNotification("ok")
					#expect(Int(ok.body) == 1)
					#expect(try String(contentsOf: dlDir.appending(path: "sub/export.txt"), encoding: .utf8) == "hello 1p export")
				}
			}
		}

		@Test func `Service worker webNavigation.onCreatedNavigationTarget fires for matching popup URLs`() async throws {
			let profileID = try await ExtensionHarness.seededProfileID()
			let tabID = UUID()
			let browserHost = TestExtensionTabHost(profileID: profileID, tabID: tabID)

			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"Nav Ext","version":"1.0","description":"test","background":{"service_worker":"worker.js","type":"module"},"permissions":["tabs","webNavigation","notifications"]}"#,
				"worker.js": """
				chrome.webNavigation.onCreatedNavigationTarget.addListener(async details => {
				  const tab = await browser.tabs.get(details.tabId);
				  const win = await browser.windows.get(tab.windowId);
				  const msg = `${win.type}:${details.sourceTabId >= 0}:${details.tabId !== details.sourceTabId}:${details.sourceFrameId}:${details.url}`;
				  chrome.notifications.create('nav-target', { type: 'basic', title: 'Nav', message: msg });
				}, { url: [{ hostSuffix: 'oauth.example' }] });
				browser.notifications.create('ready', { type: 'basic', title: 'OK', message: 'ready' });
				""",
			], browserHost: browserHost) { ext in
				ext.manager.notifyTabOpened(tabID, profileID: ext.profileID)
				_ = try await ext.waitForNotification("ready", errorID: nil)

				ext.manager.notifyCreatedNavigationTarget(
					sourceTabID: tabID, sourceFrameID: 0, targetTabID: UUID(),
					url: URL(string: "https://ignored.invalid/page")!, profileID: ext.profileID
				)
				let popupTabID = UUID()
				let popupWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 600), styleMask: [.titled, .closable], backing: .buffered, defer: false)
				ext.manager.registerPopupWindow(
					tabID: popupTabID, profileID: ext.profileID, window: popupWin, webView: WKWebView(frame: .zero),
					sourceTabID: tabID, sourceFrameID: 0, url: URL(string: "https://accounts.oauth.example/authorize")!
				)
				let nav = try await ext.waitForNotification("nav-target", errorID: nil)
				#expect(nav.body == "popup:true:true:0:https://accounts.oauth.example/authorize")
				ext.manager.unregisterPopupWindow(tabID: popupTabID, profileID: ext.profileID)
			}
		}

		@Test func `Optional webNavigation stays undefined when not granted`() async throws {
			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"Optional Nav Ext","version":"1.0.0","description":"test","background":{"service_worker":"worker.js","type":"module"},"permissions":["storage","notifications"],"optional_permissions":["webNavigation"]}"#,
				"worker.js": """
				if (browser.webNavigation) { browser.webNavigation.onCompleted.addListener(() => {}); }
				browser.notifications.create('opt-ok', { type: 'basic', title: 'OK', message: String(typeof browser.webNavigation) });
				""",
			]) { ext in
				let ok = try await ext.waitForNotification("opt-ok", errorID: nil)
				#expect(ok.body == "undefined" && ext.manager.runtimeErrors[ext.record.id] == nil)
			}
		}

		@Test func `Service worker WebSocket bridge connects, echoes text, and closes without deadlocking`() async throws {
			let params = NWParameters.tcp
			params.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
			params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
			let listener = try NWListener(using: params)
			let queue = DispatchQueue(label: "mosaic.test.ws")
			let port: UInt16 = try await withCheckedThrowingContinuation { cont in
				listener.stateUpdateHandler = { state in
					switch state {
						case .ready:
							listener.stateUpdateHandler = nil
							if let p = listener.port?.rawValue {
								cont.resume(returning: p)
							} else {
								cont.resume(throwing: CancellationError())
							}
						case let .failed(err):
							listener.stateUpdateHandler = nil; cont.resume(throwing: err)
						default: break
					}
				}
				listener.newConnectionHandler = { conn in
					conn.start(queue: queue)
					conn.receiveMessage { data, _, _, _ in
						guard let data, let text = String(data: data, encoding: .utf8) else { return }
						let ctx = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
						conn.send(content: Data("echo:\(text)".utf8), contentContext: ctx, isComplete: true, completion: .idempotent)
					}
				}
				listener.start(queue: queue)
			}
			defer { listener.cancel() }

			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"WS Ext","version":"1.0.0","description":"test","background":{"service_worker":"worker.js","type":"module"},"permissions":["notifications"]}"#,
				"worker.js": """
				const ws = new WebSocket("ws://127.0.0.1:\(port)/");
				const steps = ["ctor:" + ws.readyState];
				ws.addEventListener("open", () => { steps.push("open:" + ws.readyState); ws.send("ping"); });
				ws.addEventListener("message", ev => { steps.push("msg:" + ev.data); ws.close(1000, "done"); });
				ws.addEventListener("close", ev => {
				  steps.push("close:" + ev.code + ":" + ev.reason + ":" + ws.readyState);
				  browser.notifications.create("ws-ok", { type: "basic", title: "WS", message: steps.join("|") });
				});
				""",
			]) { ext in
				let ok = try await ext.waitForNotification("ws-ok", errorID: nil)
				#expect(ok.body == "ctor:0|open:1|msg:echo:ping|close:1000:done:3" && ext.manager.runtimeErrors[ext.record.id] == nil)
			}
		}

		@Test func `Service worker credentialed fetch sends profile cookies, persists Set-Cookie, and falls back for unauthorized hosts`() async throws {
			let server = try await LoopbackHTTPServer.start { req in
				LoopbackHTTPServer.response(
					contentType: "text/plain",
					extraHeaders: ["Set-Cookie: sw_saved=from_server; Path=/; SameSite=Lax"],
					body: req.headers["cookie"] ?? ""
				)
			}
			defer { server.stop() }

			let dataStore = WKWebsiteDataStore.nonPersistent()
			try await dataStore.httpCookieStore.setCookie(#require(HTTPCookie(properties: [.name: "sessionid", .value: "abc123", .domain: "127.0.0.1", .path: "/"])))
			try await dataStore.httpCookieStore.setCookie(#require(HTTPCookie(properties: [.name: "steamLogin", .value: "lax999", .domain: "127.0.0.1", .path: "/", .sameSitePolicy: HTTPCookieStringPolicy.sameSiteLax])))

			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"SW Fetch Ext","version":"1.0.0","description":"test","background":{"service_worker":"worker.js","type":"module"},"permissions":["notifications"],"host_permissions":["http://127.0.0.1/*"]}"#,
				"worker.js": """
				(async () => {
				  const res = await fetch("\(server.url("/userdata").absoluteString)", { credentials: "include" });
				  browser.notifications.create("fetch-ok", { type: "basic", title: "Fetch", message: res.status + "|" + (await res.text()) });
				})().catch(err => browser.notifications.create("fetch-err", { type: "basic", title: "Err", message: String(err) }));
				""",
			], dataStore: dataStore) { ext in
				let ok = try await ext.waitForNotification("fetch-ok", errorID: "fetch-err")
				#expect(ok.body.hasPrefix("200|") && ok.body.contains("sessionid=abc123") && ok.body.contains("steamLogin=lax999"))
				#expect((await dataStore.httpCookieStore.allCookies()).contains { $0.name == "sw_saved" && $0.value == "from_server" })

				let bridge = ExtensionCompatBridge(downloadManager: nil, notifications: ext.notifications)
				bridge.hostAccessChecker = { _, url in url.host == "127.0.0.1" }
				bridge.dataStoreProvider = { _ in dataStore }
				let reply = try await bridge.performCredentialedFetch(params: ["url": "https://unauthorized.example.com/secret", "method": "GET"], extensionID: ext.record.id)
				#expect(reply["fallback"] as? Bool == true)
				bridge.stop()
			}
		}

		@Test func `storage.remove([]) suppresses bogus onChanged events in workers and extension pages`() async throws {
			let (page, sw) = try await ExtensionHarness.evalInPageAndWorker(
				manifest: #"{"manifest_version":3,"name":"Storage Empty Remove","version":"1.0","description":"test","permissions":["storage"],"background":{"service_worker":"bg.js","type":"module"},"options_ui":{"page":"options.html","open_in_tab":true}}"#,
				probeSnippet: """
				async function runChecks(isSW) {
				  const prefix = isSW ? 'sw_' : 'pg_';
				  const out = {};
				  for (const areaName of ['local', 'sync', 'session']) {
				    const area = chrome.storage[areaName];
				    if (!area) continue;
				    const [kKeep, kOne, kTwo] = [prefix+'keep', prefix+'one', prefix+'two'];
				    let resolveSet, resolveReal, tracking = false;
				    const sawSet = new Promise(r => { resolveSet = r; setTimeout(r, 500); });
				    const sawReal = new Promise(r => { resolveReal = r; setTimeout(r, 500); });
				    const events = [];
				    const onChanged = changes => {
				      if (!tracking) { if (kKeep in changes) resolveSet(); return; }
				      events.push(Object.keys(changes).sort());
				      if (events.flat().includes(kOne) && events.flat().includes(kTwo)) resolveReal();
				    };
				    area.onChanged.addListener(onChanged);
				    await area.set({ [kKeep]: 42, [kOne]: 1, [kTwo]: 2 });
				    await sawSet;
				    tracking = true;
				    await area.remove([]);
				    await new Promise(resolve => area.remove([], resolve));
				    if (globalThis.browser?.storage?.[areaName]) await browser.storage[areaName].remove([]);
				    await new Promise(r => setTimeout(r, 40));
				    const emptyEvents = events.length;
				    const afterEmpty = await area.get([kKeep, kOne, kTwo]);
				    await area.remove(kOne); await area.remove([kTwo]);
				    await sawReal;
				    const afterReal = await area.get([kKeep, kOne, kTwo]);
				    area.onChanged.removeListener(onChanged);
				    out[areaName] = {
				      emptyEvents,
				      keptAfterEmpty: afterEmpty[kKeep] === 42 && afterEmpty[kOne] === 1 && afterEmpty[kTwo] === 2,
				      realEvents: events.flat().sort(),
				      keptAfterReal: afterReal[kKeep] === 42 && !(kOne in afterReal) && !(kTwo in afterReal),
				    };
				  }
				  return out;
				}
				""",
				beforeRun: { ext, _ in
					#expect(ext.record.manifestMeta.compatPermissions.isEmpty && ext.record.manifestMeta.needsCompatBridge)
				}
			)

			for (prefix, dict) in [("pg_", page), ("sw_", sw)] {
				for areaName in ["local", "sync", "session"] {
					let entry = try #require(dict[areaName] as? [String: Any])
					#expect(entry["emptyEvents"] as? Int == 0 && entry["keptAfterEmpty"] as? Bool == true)
					#expect(entry["realEvents"] as? [String] == ["\(prefix)one", "\(prefix)two"] && entry["keptAfterReal"] as? Bool == true)
				}
			}
		}

		@Test func `cookies.onChanged filters undefined events and supports hasListener and removeListener`() async throws {
			let dataStore = WKWebsiteDataStore.nonPersistent()
			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"Cookies Guard","version":"1.0","description":"test","permissions":["cookies"],"host_permissions":["<all_urls>"],"background":{"service_worker":"bg.js"},"options_ui":{"page":"options.html","open_in_tab":true}}"#,
				"bg.js": """
				const swState = { seen: 0, threw: 0, hasBefore: false, hasAfter: true };
				const swListener = info => { try { void info.cookie.name; swState.seen += 1; } catch { swState.threw += 1; } };
				chrome.cookies.onChanged.addListener(swListener);
				swState.hasBefore = chrome.cookies.onChanged.hasListener(swListener);
				chrome.runtime.onMessage.addListener((m,_s,r)=>{ if(m==='check'){ chrome.cookies.onChanged.removeListener(swListener); swState.hasAfter = chrome.cookies.onChanged.hasListener(swListener); r(swState); } });
				""",
				"options.html": #"<!doctype html><html><body><script src="options.js"></script></body></html>"#,
				"options.js": """
				const pgState = { seen: 0, threw: 0 };
				const pgListener = info => { try { void info.cookie.name; pgState.seen += 1; } catch { pgState.threw += 1; } };
				chrome.cookies.onChanged.addListener(pgListener);
				globalThis.pgHasBefore = chrome.cookies.onChanged.hasListener(pgListener);
				globalThis.finish = async () => {
				  chrome.cookies.onChanged.removeListener(pgListener);
				  return { page: { ...pgState, hasBefore: globalThis.pgHasBefore, hasAfter: chrome.cookies.onChanged.hasListener(pgListener) }, sw: await chrome.runtime.sendMessage('check') };
				};
				""",
			], dataStore: dataStore) { ext in
				let ctx = try #require(ext.wkContext)
				try await ctx.loadBackgroundContent()
				let webView = try WKWebView(frame: .zero, configuration: #require(ctx.webViewConfiguration))
				webView.load(URLRequest(url: ctx.baseURL.appending(path: "options.html")))
				#expect(await eventually { (try? await webView.asyncJS("return typeof globalThis.finish === 'function';")) as Bool? == true })

				try await dataStore.httpCookieStore.setCookie(#require(HTTPCookie(properties: [.domain: "example.com", .path: "/", .name: "session", .value: "abc"])))
				try await Task.sleep(for: .milliseconds(150))

				let raw: String = try #require(try await webView.asyncJS("return JSON.stringify(await globalThis.finish());"))
				let decoded = try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: [String: Any]])
				for key in ["page", "sw"] {
					let entry = try #require(decoded[key])
					#expect(entry["threw"] as? Int == 0 && entry["hasBefore"] as? Bool == true && entry["hasAfter"] as? Bool == false)
				}
				#expect(ctx.errors.isEmpty && ext.manager.runtimeErrors[ext.record.id] == nil)
			}
		}

		@Test func `Embedded chrome-extension iframe relays declarativeNetRequest and cookies to SW without crashing`() async throws {
			let dataStore = WKWebsiteDataStore.nonPersistent()
			try await dataStore.httpCookieStore.setCookie(#require(HTTPCookie(properties: [.domain: "www.youtube.com", .path: "/", .name: "mosaic_probe", .value: "ok", .secure: true])))

			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"Embedded Relay","version":"1.0","description":"test","permissions":["declarativeNetRequestWithHostAccess","cookies"],"host_permissions":["<all_urls>"],"background":{"service_worker":"bg.js"},"web_accessible_resources":[{"resources":["bridge.html","bridge.js"],"matches":["<all_urls>"]}]}"#,
				"bg.js": """
				let leakedRelayCount = 0;
				chrome.runtime.onMessage.addListener((msg, _s, sendResponse) => {
				  if (msg && typeof msg === 'object' && msg.__mosaicExtRelay) leakedRelayCount += 1;
				  if (msg === 'hello') sendResponse({ reply: 'world', leakedRelayCount });
				});
				""",
				"bridge.html": #"<!doctype html><html><body><script src="bridge.js"></script></body></html>"#,
				"bridge.js": """
				(async () => {
				  try {
				    await chrome.declarativeNetRequest.updateSessionRules({
				      removeRuleIds: [9801],
				      addRules: [{ id: 9801, priority: 1, action: { type: 'modifyHeaders', requestHeaders: [{ header: 'referer', operation: 'set', value: 'https://www.vidiq.com/' }] }, condition: { resourceTypes: ['sub_frame'], initiatorDomains: [new URL(chrome.runtime.getURL('/')).hostname], urlFilter: '|https://www.youtube.com/embed/' } }],
				    });
				    const rules = await chrome.declarativeNetRequest.getSessionRules();
				    const cookiePromise = await chrome.cookies.get({ url: 'https://www.youtube.com/', name: 'mosaic_probe' });
				    const cookieCallback = await new Promise(r => chrome.cookies.get({ url: 'https://www.youtube.com/', name: 'mosaic_probe' }, r));
				    chrome.cookies.onChanged.addListener(() => {});
				    const ping = await chrome.runtime.sendMessage('hello');
				    parent.postMessage(JSON.stringify({ ok: true, ruleIDs: rules.map(r => r.id), cookiePromise: cookiePromise?.value ?? null, cookieCallback: cookieCallback?.value ?? null, ping }), '*');
				  } catch (err) {
				    parent.postMessage(JSON.stringify({ ok: false, error: String(err) }), '*');
				  }
				})();
				""",
			], dataStore: dataStore) { ext in
				let ctx = try #require(ext.wkContext)
				try await ctx.loadBackgroundContent()

				let regConfig = WKWebViewConfiguration()
				regConfig.websiteDataStore = dataStore
				ext.manager.attach(to: regConfig, profileID: ext.profileID, isPrivate: true)
				let webView = WKWebView(frame: .zero, configuration: regConfig)
				var terminated = false
				final class TerminationSpy: NSObject, WKNavigationDelegate {
					let onTerminate: @MainActor () -> Void
					init(onTerminate: @escaping @MainActor () -> Void) {
						self.onTerminate = onTerminate
					}

					func webViewWebContentProcessDidTerminate(_: WKWebView) {
						MainActor.assumeIsolated { onTerminate() }
					}
				}
				let spy = TerminationSpy { terminated = true }
				webView.navigationDelegate = spy
				let bridgeURL = ctx.baseURL.appending(path: "bridge.html").absoluteString
				webView.loadHTMLString("""
				<!doctype html><html><body>
				<script>globalThis.relayResult = null; window.addEventListener('message', e => { globalThis.relayResult = e.data; });</script>
				<iframe src="\(bridgeURL)"></iframe></body></html>
				""", baseURL: URL(string: "https://www.youtube.com/watch?v=1")!)

				var rawResult: String?
				_ = await eventually(timeout: .seconds(15)) {
					if terminated {
						return true
					}
					if let r: String = try? await webView.asyncJS("return globalThis.relayResult;") {
						rawResult = r; return true
					}
					return false
				}

				#expect(!terminated)
				let raw = try #require(rawResult)
				let payload = try #require(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
				#expect(payload["ok"] as? Bool == true && payload["ruleIDs"] as? [Int] == [9801])
				#expect(payload["cookiePromise"] as? String == "ok" && payload["cookieCallback"] as? String == "ok")
				let ping = try #require(payload["ping"] as? [String: Any])
				#expect(ping["reply"] as? String == "world" && ping["leakedRelayCount"] as? Int == 0)
			}
		}

		@Test func `permissions.contains and remove strip ports from origins in workers and extension pages`() async throws {
			let (page, sw) = try await ExtensionHarness.evalInPageAndWorker(
				manifest: #"{"manifest_version":3,"name":"Port Perms","version":"1.0","description":"test","host_permissions":["http://127.0.0.1:6274/*"],"optional_host_permissions":["http://localhost:8080/*","http://127.0.0.2:9090/*"],"background":{"service_worker":"bg.js","type":"module"},"options_ui":{"page":"options.html","open_in_tab":true}}"#,
				probeSnippet: """
				async function runChecks(isSW) {
				  const removableOrigin = isSW ? 'http://127.0.0.2:9090/*' : 'http://localhost:8080/*';
				  const granted = await browser.permissions.contains({ origins: ['http://127.0.0.1:6274/*'] });
				  const dedupCallback = await new Promise(r => chrome.permissions.contains({ origins: ['http://127.0.0.1:6274/*', 'http://127.0.0.1:9999/*'] }, r));
				  const ungranted = await browser.permissions.contains({ origins: ['http://example.invalid:3000/*'] });
				  const hadOptional = await browser.permissions.contains({ origins: [removableOrigin] });
				  const removed = await browser.permissions.remove({ origins: [removableOrigin] });
				  const afterRemove = await browser.permissions.contains({ origins: [removableOrigin] });
				  return { granted, dedupCallback, ungranted, hadOptional, removed, afterRemove };
				}
				""",
				beforeRun: { _, ctx in
					try ctx.setPermissionStatus(.grantedExplicitly, for: WKWebExtension.MatchPattern(string: "http://localhost/*"))
					try ctx.setPermissionStatus(.grantedExplicitly, for: WKWebExtension.MatchPattern(string: "http://127.0.0.2/*"))
				}
			)

			for dict in [page, sw] {
				#expect(dict["granted"] as? Bool == true && dict["dedupCallback"] as? Bool == true && dict["ungranted"] as? Bool == false)
				#expect(dict["hadOptional"] as? Bool == true && dict["removed"] as? Bool == true && dict["afterRemove"] as? Bool == false)
			}
		}
	}
}
