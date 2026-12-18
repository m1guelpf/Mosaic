import WebKit
import Testing
import CustomDump
import Foundation
@testable import Mosaic
import UserNotifications

extension LiveSuite {
	@Suite("Web Notifications")
	@MainActor
	struct WebNotificationsTests {
		private static let originURL = URL(string: "https://notify.example.com/")!

		private func makeEnvironment(isPrivate: Bool = false, initialPermission: SitePermissionState? = nil) throws -> (
			store: BrowserStore,
			profileA: UUID,
			profileB: UUID,
			notifications: TestNotificationClient,
			manager: WebNotificationManager,
			webView: MosaicWebView
		) {
			let store = BrowserStore()
			let profileA = try #require(store.profiles.first?.id)
			let profileB = store.createProfile(name: "Work").id
			if let initialPermission {
				store.setSitePermission(.notifications, to: initialPermission, for: "notify.example.com", profileID: profileA)
			}
			let notifications = TestNotificationClient()
			let manager = WebNotificationManager(store: store, notifications: notifications)
			let runtime = MosaicEngineRuntime()
			runtime.notificationManager = manager
			let webView = runtime.makeWebView(profileID: profileA, isPrivate: isPrivate, url: Self.originURL)
			webView.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
			return (store, profileA, profileB, notifications, manager, webView)
		}

		@Test func `Notification permission coalesces concurrent requests and persists per profile`() async throws {
			let env = try makeEnvironment()
			defer {
				env.webView.closeImmediately()
				Task { try? await WKWebsiteDataStore.remove(forIdentifier: env.profileA) }
			}

			let gate = TestGate()
			var promptCount = 0
			var broadcastEvents: [(SitePermissionState, String, UUID)] = []
			env.manager.onPermissionChanged = { broadcastEvents.append(($0, $1, $2)) }
			env.manager.permissionPromptHandler = { _ in
				promptCount += 1
				await gate.waitAndPass()
				return true
			}

			try await env.webView.loadHTMLAndWait("<!doctype html><html><body>hi</body></html>", baseURL: Self.originURL)
			#expect(try await env.webView.js("Notification.permission") as String? == "default")
			// Calling new Notification() under 'default' fails locally without delivering.
			let defaultErrored: Bool? = try await env.webView.asyncJS("""
			return await new Promise(resolve => {
			  const n = new Notification('Blocked');
			  n.onerror = () => resolve(true);
			  n.onshow = () => resolve(false);
			});
			""")
			#expect(defaultErrored == true && env.notifications.deliveries.isEmpty)

			let resultTask = Task { @MainActor in
				try await env.webView.asyncJS("""
				const events = [];
				const status = await navigator.permissions.query({ name: 'notifications' });
				const initialState = status.state;
				status.onchange = () => events.push('perm:' + status.state);
				const [p1, p2] = await Promise.all([
				  Notification.requestPermission(),
				  Notification.requestPermission(),
				]);
				return JSON.stringify({ initialState, p1, p2, finalState: status.state, current: Notification.permission, events });
				""") as String?
			}

			await gate.waitUntilEntered()
			// Round-trip JS to ensure both Promise.all IPC requests have entered the UI process before releasing.
			_ = try? await env.webView.js("1") as Int?
			gate.release()

			let raw = try #require(try await resultTask.value)
			let result = try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
			#expect(result["initialState"] as? String == "prompt")
			#expect(result["p1"] as? String == "granted")
			#expect(result["p2"] as? String == "granted")
			#expect(result["finalState"] as? String == "granted")
			#expect(result["current"] as? String == "granted")
			expectNoDifference(result["events"] as? [String], ["perm:granted"])
			#expect(promptCount == 1 && env.notifications.authRequestCount == 1)
			#expect(broadcastEvents.count == 1 && broadcastEvents[0].0 == .granted && broadcastEvents[0].1 == "notify.example.com" && broadcastEvents[0].2 == env.profileA)
			#expect(env.store.sitePermission(.notifications, for: "notify.example.com", profileID: env.profileA) == .granted)
			#expect(env.store.sitePermission(.notifications, for: "notify.example.com", profileID: env.profileB) == .default)
		}

		@Test func `Live notifications support tag replacement, click focus, and programmatic close`() async throws {
			let env = try makeEnvironment(initialPermission: .granted)
			defer {
				env.webView.closeImmediately()
				Task { try? await WKWebsiteDataStore.remove(forIdentifier: env.profileA) }
			}

			var focusedWebView: WKWebView?
			env.manager.onFocusWebView = { focusedWebView = $0 }

			try await env.webView.loadHTMLAndWait("<!doctype html><html><body>hi</body></html>", baseURL: Self.originURL)
			#expect(try await env.webView.js("Notification.permission") as String? == "granted")

			let shownEvents: [String]? = try await env.webView.asyncJS("""
			window.__events = [];
			const show = (n, label) => new Promise((resolve, reject) => {
			  n.onshow = () => { window.__events.push(label); resolve(); };
			  n.onerror = () => reject(new Error(label + ' error'));
			  setTimeout(() => reject(new Error(label + ' timeout')), 3000);
			});
			window.__n1 = new Notification('First', { body: 'hello', tag: 'thread-1', silent: true });
			await show(window.__n1, 'show1');
			window.__n2 = new Notification('Second', { body: 'updated', tag: 'thread-1' });
			window.__n2.onclick = () => window.__events.push('click2');
			await show(window.__n2, 'show2');
			return window.__events.slice();
			""")

			expectNoDifference(shownEvents, ["show1", "show2"])
			#expect(env.notifications.deliveries.count == 2)
			#expect(env.notifications.deliveries[0].title == "First" && env.notifications.deliveries[0].silent)
			#expect(env.notifications.deliveries[1].title == "Second" && env.notifications.deliveries[1].body == "updated")
			#expect(env.notifications.deliveries[0].identifier == env.notifications.deliveries[1].identifier)

			env.notifications.simulateAction(UNNotificationDefaultActionIdentifier, identifier: env.notifications.deliveries[1].identifier)
			#expect(await eventually {
				let events: [String]? = try? await env.webView.js("window.__events.slice()")
				return focusedWebView === env.webView && events == ["show1", "show2", "click2"]
			})

			let _: Any? = try await env.webView.asyncJS("""
			const n3 = new Notification('Third', { body: 'bye' });
			await new Promise((resolve, reject) => {
			  n3.onshow = resolve;
			  setTimeout(() => reject(new Error('n3 timeout')), 3000);
			});
			n3.close();
			""")
			#expect(env.notifications.deliveries.count == 3)
			let thirdID = env.notifications.deliveries[2].identifier
			#expect(await eventually { env.notifications.removedIDs.contains(thirdID) })
		}

		@Test func `Private windows deny Notification API unconditionally`() async throws {
			let env = try makeEnvironment(isPrivate: true)
			defer { env.webView.closeImmediately() }

			try await env.webView.loadHTMLAndWait("<!doctype html><html><body>private</body></html>", baseURL: Self.originURL)

			let result: [String: Any]? = try await env.webView.asyncJS("""
			const perm = Notification.permission;
			const requested = await Notification.requestPermission();
			const errored = await new Promise(resolve => {
			  const n = new Notification('Secret');
			  n.onerror = () => resolve(true);
			  setTimeout(() => resolve(false), 1000);
			});
			return { perm, requested, errored };
			""")

			#expect(result?["perm"] as? String == "denied")
			#expect(result?["requested"] as? String == "denied")
			#expect(result?["errored"] as? Bool == true)
			#expect(env.notifications.deliveries.isEmpty)
		}
	}
}
