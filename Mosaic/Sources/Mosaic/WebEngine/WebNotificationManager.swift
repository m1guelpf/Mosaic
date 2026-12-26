import AppKit
import WebKit
import Foundation
import UserNotifications

struct MosaicNotificationRequest: Equatable, Sendable {
	let identifier: String
	let title: String
	var subtitle: String = ""
	var body: String = ""
	var silent: Bool = false
	var buttonTitles: [String] = []
	var attachmentPath: String?
}

@MainActor
protocol NotificationCenterClient: AnyObject {
	func registerHandler(prefix: String, handler: @escaping @MainActor (_ identifier: String, _ actionID: String) -> Void)
	func requestAuthorizationIfNeeded() async
	func isAuthorized() async -> Bool
	func deliver(_ request: MosaicNotificationRequest) async throws
	func remove(identifiers: [String])
}

/// Single `UNUserNotificationCenterDelegate` owner routing extension (`mosaic.ext.`) and web (`mosaic.web.`) notifications
/// without overwriting each other's delegate or registered categories.
@MainActor
final class UserNotificationRouter: NSObject, UNUserNotificationCenterDelegate, NotificationCenterClient {
	static let shared = UserNotificationRouter()
	private static let defaultCategoryID = "mosaic.notification.default"
	private static let maxCustomCategories = 32

	private let center = UNUserNotificationCenter.current()
	private let defaultCategory = UNNotificationCategory(identifier: defaultCategoryID, actions: [], intentIdentifiers: [], options: [.customDismissAction])
	private var didRequestAuth = false
	private var didRegisterCategories = false
	private var handlersByPrefix: [String: @MainActor (String, String) -> Void] = [:]
	private var customCategories: [(id: String, category: UNNotificationCategory)] = []

	override private init() {
		super.init()
		center.delegate = self
	}

	func registerHandler(prefix: String, handler: @escaping @MainActor (String, String) -> Void) {
		handlersByPrefix[prefix] = handler
		if !didRegisterCategories {
			didRegisterCategories = true
			syncCategories()
		}
	}

	func requestAuthorizationIfNeeded() async {
		guard !didRequestAuth else { return }
		didRequestAuth = true
		_ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
	}

	func isAuthorized() async -> Bool {
		switch await center.notificationSettings().authorizationStatus {
			case .authorized, .provisional, .ephemeral: true
			default: false
		}
	}

	func deliver(_ request: MosaicNotificationRequest) async throws {
		await requestAuthorizationIfNeeded()
		let content = UNMutableNotificationContent()
		content.title = request.title
		content.subtitle = request.subtitle
		content.body = request.body
		content.categoryIdentifier = categoryIdentifier(for: request.buttonTitles)
		if !request.silent {
			content.sound = .default
		}
		if let path = request.attachmentPath,
		   let stagedURL = await Task.detached(priority: .utility, operation: { Self.stageAttachmentCopy(fromPath: path) }).value
		{
			if let attachment = try? UNNotificationAttachment(identifier: UUID().uuidString, url: stagedURL) {
				content.attachments = [attachment]
			} else {
				try? FileManager.default.removeItem(at: stagedURL)
			}
		}
		try await center.add(UNNotificationRequest(identifier: request.identifier, content: content, trigger: nil))
	}

	func remove(identifiers: [String]) {
		guard !identifiers.isEmpty else { return }
		center.removePendingNotificationRequests(withIdentifiers: identifiers)
		center.removeDeliveredNotifications(withIdentifiers: identifiers)
	}

	private func categoryIdentifier(for buttonTitles: [String]) -> String {
		let titles = Array(buttonTitles.prefix(2))
		guard !titles.isEmpty else { return Self.defaultCategoryID }
		let id = "mosaic.notification.cat." + titles.joined(separator: "|")
		if !customCategories.contains(where: { $0.id == id }) {
			let actions = titles.enumerated().map { UNNotificationAction(identifier: "btn-\($0)", title: $1, options: [.foreground]) }
			customCategories.append((id, UNNotificationCategory(identifier: id, actions: actions, intentIdentifiers: [], options: [.customDismissAction])))
			if customCategories.count > Self.maxCustomCategories {
				customCategories.removeFirst(customCategories.count - Self.maxCustomCategories)
			}
			syncCategories()
		}
		return id
	}

	private func syncCategories() {
		center.setNotificationCategories(Set([defaultCategory] + customCategories.map(\.category)))
	}

	/// UNNotificationAttachment moves the provided file, so always stage a temporary copy off-main.
	private nonisolated static func stageAttachmentCopy(fromPath path: String) -> URL? {
		let src = URL(fileURLWithPath: path)
		let ext = src.pathExtension.lowercased()
		guard ["png", "jpg", "jpeg", "gif", "webp", "tiff"].contains(ext) else { return nil }
		let temp = FileManager.default.temporaryDirectory.appending(path: "mosaic-notif-\(UUID().uuidString).\(ext)", directoryHint: .notDirectory)
		do {
			try FileManager.default.copyItem(at: src, to: temp)
			return temp
		} catch {
			try? FileManager.default.removeItem(at: temp)
			return nil
		}
	}

	nonisolated func userNotificationCenter(_: UNUserNotificationCenter, willPresent _: UNNotification) async -> UNNotificationPresentationOptions {
		[.banner, .sound, .list]
	}

	nonisolated func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
		let identifier = response.notification.request.identifier
		let actionIdentifier = response.actionIdentifier
		await MainActor.run {
			if actionIdentifier != UNNotificationDismissActionIdentifier {
				NSApp.activateSuppressingFullscreenRestore()
			}
			for (prefix, handler) in handlersByPrefix where identifier.hasPrefix(prefix) {
				handler(identifier, actionIdentifier)
				return
			}
		}
	}
}

@MainActor
private final class WeakNotificationMessageProxy: NSObject, WKScriptMessageHandlerWithReply {
	private weak var owner: WebNotificationManager?
	private let profileID: UUID

	init(owner: WebNotificationManager, profileID: UUID) {
		self.owner = owner
		self.profileID = profileID
	}

	func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
		guard let owner else { return (nil, nil) }
		return await owner.handleMessage(message, profileID: profileID)
	}
}

@MainActor
final class WebNotificationManager {
	static let messageHandlerName = "mosaicNotifications"
	static let identifierPrefix = "mosaic.web."
	private static let maxTrackedNotifications = 200
	private static let maxTitleLength = 200
	private static let maxBodyLength = 600

	private struct TrackedNotification {
		let systemID: String
		weak var webView: WKWebView?
		let clientID: String
		let tagKey: String?
	}

	private struct PromptKey: Hashable {
		let profileID: UUID
		let host: String
	}

	private let store: BrowserStore
	private var client: (any NotificationCenterClient)?
	private var proxiesByProfile: [UUID: WeakNotificationMessageProxy] = [:]
	private var tracked: [TrackedNotification] = []
	private var inFlightPrompts: [PromptKey: Task<SitePermissionState, Never>] = [:]

	var hostWindowProvider: () -> NSWindow? = { nil }
	var onFocusWebView: ((WKWebView) -> Void)?
	var onPermissionChanged: ((_ permission: SitePermissionState, _ host: String, _ profileID: UUID) -> Void)?
	var permissionPromptHandler: (@MainActor (String) async -> Bool)?

	init(store: BrowserStore, notifications: (any NotificationCenterClient)? = nil) {
		self.store = store
		if let notifications {
			bind(notifications)
		}
	}

	private func bind(_ instance: any NotificationCenterClient) {
		instance.registerHandler(prefix: Self.identifierPrefix) { [weak self] identifier, actionID in
			if actionID == UNNotificationDefaultActionIdentifier {
				self?.handleAction(identifier: identifier, clicked: true)
			} else if actionID == UNNotificationDismissActionIdentifier {
				self?.handleAction(identifier: identifier, clicked: false)
			}
		}
		client = instance
	}

	private func ensureClient() -> any NotificationCenterClient {
		if let client {
			return client
		}
		bind(UserNotificationRouter.shared)
		return UserNotificationRouter.shared
	}

	private static let sharedUserScript: WKUserScript? = {
		guard let url = Bundle.module.url(forResource: "web-notifications", withExtension: "js"),
		      let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
		return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
	}()

	private static let privateDeniedFlagScript = WKUserScript(
		source: "window.__mosaicNotificationsDenied = true;",
		injectionTime: .atDocumentStart,
		forMainFrameOnly: true
	)

	func attach(to controller: WKUserContentController, profileID: UUID) {
		let proxy = proxiesByProfile[profileID] ?? {
			let p = WeakNotificationMessageProxy(owner: self, profileID: profileID)
			proxiesByProfile[profileID] = p
			return p
		}()
		controller.addScriptMessageHandler(proxy, contentWorld: .page, name: Self.messageHandlerName)
		if let script = Self.sharedUserScript {
			controller.addUserScript(script)
		}
	}

	static func attachPrivateDeniedScript(to controller: WKUserContentController) {
		controller.addUserScript(privateDeniedFlagScript)
		if let script = sharedUserScript {
			controller.addUserScript(script)
		}
	}

	static func syncPermission(_ permission: SitePermissionState, for host: String, on webView: MosaicWebView, live: Bool = false) {
		let normalized = host.lowercased()
		if (webView.syncedNotificationPermissions[normalized] ?? .default) != permission {
			webView.syncedNotificationPermissions[normalized] = permission
			webView.configuration.userContentController.addUserScript(WKUserScript(
				source: "if (location.hostname.toLowerCase() === \(normalized.jsonEncoded)) window.__mosaicSetNotificationPermission?.(\(permission.rawValue.jsonEncoded));",
				injectionTime: .atDocumentStart,
				forMainFrameOnly: true
			))
		}
		if live, webView.isInteractivePage {
			webView.callAsyncJavaScript("window.__mosaicSetNotificationPermission?.(perm);", arguments: ["perm": permission.rawValue], in: nil, in: .page)
		}
	}

	func syncPermission(for host: String, profileID: UUID, on webView: MosaicWebView, live: Bool = false) {
		Self.syncPermission(store.sitePermission(.notifications, for: host, profileID: profileID), for: host, on: webView, live: live)
	}

	func removeNotifications(for webView: WKWebView) {
		tracked.removeAll { $0.webView == nil }
		let matchingIDs = tracked.compactMap { $0.webView === webView ? $0.systemID : nil }
		guard !matchingIDs.isEmpty else { return }
		tracked.removeAll { $0.webView === webView }
		client?.remove(identifiers: matchingIDs)
	}

	func handleMessage(_ message: WKScriptMessage, profileID: UUID) async -> (Any?, String?) {
		guard message.frameInfo.isMainFrame,
		      let host = Self.eligibleHost(for: message.frameInfo.securityOrigin),
		      let body = message.body as? [String: Any],
		      let type = body["type"] as? String else { return (nil, nil) }

		switch type {
			case "query":
				return (["permission": store.sitePermission(.notifications, for: host, profileID: profileID).rawValue], nil)

			case "requestPermission":
				let perm = await resolvePermissionRequest(for: host, profileID: profileID, window: message.webView?.window)
				if let webView = message.webView as? MosaicWebView {
					Self.syncPermission(perm, for: host, on: webView)
				}
				return (["permission": perm.rawValue], nil)

			case "show":
				guard store.sitePermission(.notifications, for: host, profileID: profileID) == .granted else {
					return (["ok": false, "reason": "denied"], nil)
				}
				guard let clientID = body["id"] as? String, !clientID.isEmpty else {
					return (["ok": false, "reason": "invalid"], nil)
				}
				let title = String(((body["title"] as? String)?.nonEmptyTrimmed ?? host).prefix(Self.maxTitleLength))
				let messageBody = String(((body["body"] as? String) ?? "").prefix(Self.maxBodyLength))
				let tagKey = (body["tag"] as? String)?.nonEmptyTrimmed.map { "\(profileID.uuidString)|\(host)|\(String($0.prefix(128)))" }
				let systemID = tagKey.flatMap { key in tracked.first(where: { $0.tagKey == key })?.systemID }
					?? "\(Self.identifierPrefix)\(UUID().uuidString)"
				let request = MosaicNotificationRequest(
					identifier: systemID, title: title, subtitle: host, body: messageBody,
					silent: (body["silent"] as? Bool) ?? false
				)
				do {
					try await ensureClient().deliver(request)
					tracked.removeAll { $0.webView == nil || $0.systemID == systemID || $0.clientID == clientID }
					tracked.append(TrackedNotification(systemID: systemID, webView: message.webView, clientID: clientID, tagKey: tagKey))
					if tracked.count > Self.maxTrackedNotifications {
						tracked.removeFirst(tracked.count - Self.maxTrackedNotifications)
					}
					return (["ok": true], nil)
				} catch {
					return (["ok": false, "reason": "delivery_failed"], nil)
				}

			case "close":
				guard let clientID = body["id"] as? String,
				      let idx = tracked.firstIndex(where: { $0.clientID == clientID && $0.webView === message.webView }) else { return (["ok": false], nil) }
				client?.remove(identifiers: [tracked.remove(at: idx).systemID])
				return (["ok": true], nil)

			default:
				return (nil, nil)
		}
	}

	private func resolvePermissionRequest(for host: String, profileID: UUID, window: NSWindow?) async -> SitePermissionState {
		let current = store.sitePermission(.notifications, for: host, profileID: profileID)
		guard current == .default else { return current }

		let key = PromptKey(profileID: profileID, host: host)
		if let existing = inFlightPrompts[key] {
			return await existing.value
		}
		let task = Task<SitePermissionState, Never> { @MainActor [weak self, weak window] in
			guard let self else { return .default }
			let allowed = await self.confirmPermission(for: host, window: window)
			let resolved: SitePermissionState = allowed ? .granted : .denied
			self.store.setSitePermission(.notifications, to: resolved, for: host, profileID: profileID)
			self.onPermissionChanged?(resolved, host, profileID)
			if allowed {
				await self.ensureClient().requestAuthorizationIfNeeded()
			}
			self.inFlightPrompts.removeValue(forKey: key)
			return resolved
		}
		inFlightPrompts[key] = task
		return await task.value
	}

	private func confirmPermission(for host: String, window: NSWindow?) async -> Bool {
		if let permissionPromptHandler {
			return await permissionPromptHandler(host)
		}
		return await NSAlert.confirm(
			title: "Allow \"\(host)\" to send notifications?",
			message: "Notifications from open tabs will appear in macOS Notification Center. You can change this anytime in site controls.",
			buttons: ["Allow", "Block"],
			in: window ?? hostWindowProvider()
		)
	}

	private func handleAction(identifier: String, clicked: Bool) {
		guard let idx = tracked.firstIndex(where: { $0.systemID == identifier }) else { return }
		let entry = tracked.remove(at: idx)
		guard let webView = entry.webView else { return }
		if clicked {
			onFocusWebView?(webView)
		}
		if webView.isInteractivePage {
			webView.callAsyncJavaScript(
				"window.__mosaicNotificationEvent?.(id, event);",
				arguments: ["id": entry.clientID, "event": clicked ? "click" : "close"],
				in: nil,
				in: .page
			)
		}
	}

	static func eligibleHost(for origin: WKSecurityOrigin) -> String? {
		isEligibleOrigin(scheme: origin.protocol.lowercased(), host: origin.host.lowercased())
	}

	static func eligibleHost(for url: URL) -> String? {
		guard let scheme = url.scheme?.lowercased(), let host = url.normalizedHost else { return nil }
		return isEligibleOrigin(scheme: scheme, host: host)
	}

	private static func isEligibleOrigin(scheme: String, host: String) -> String? {
		!host.isEmpty && (scheme == "https" || (scheme == "http" && host.isLoopbackHost)) ? host : nil
	}
}
