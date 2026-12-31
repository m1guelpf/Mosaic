import os
import WebKit
import Testing
import CryptoKit
import Foundation
@testable import Mosaic
import Dependencies

extension LiveSuite {
	@Suite("Extensions: Chrome Web Store, Redirects & Permission Prompts")
	@MainActor
	struct ChromeWebStoreTests {
		@Test func `ChromeWebStoreBridge gates origin, runs install/cancel/error/duplicate/uninstall lifecycle, and isolates profiles`() async throws {
			let (crxData, chromeID) = try CRX3Fixture.buildSigned(files: [
				"manifest.json": #"{"manifest_version":3,"name":"Store Ext","version":"1.0","description":"test","permissions":["tabs","notifications"],"host_permissions":["https://github.com/*"]}"#,
			])

			try await withTempDirectory("mosaic-cws") { storeRoot in
				let profileID = try await ExtensionHarness.seededProfileID()
				let failDownload = LockIsolated(false)
				let manager = ExtensionManager(storageRoot: storeRoot, notifications: TestNotificationClient()) { _ in
					if failDownload.value {
						throw ExtensionInstallError.storageUnavailable
					}
					return crxData
				}
				manager.dataStoreProvider = { _ in .nonPersistent() }

				let allowConfirm = LockIsolated(false)
				var lastInstallPrompt: ExtensionInstallPrompt?
				var uninstalledNames: [String] = []
				let bridge = ChromeWebStoreBridge(manager: manager, profileID: profileID) { request, _ in
					switch request {
						case let .install(prompt): lastInstallPrompt = prompt
						case let .uninstall(name): uninstalledNames.append(name)
					}
					return allowConfirm.value
				}

				let cfg = WKWebViewConfiguration()
				cfg.websiteDataStore = .nonPersistent()
				bridge.attach(to: cfg.userContentController)
				let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: cfg)

				try await wv.loadHTMLAndWait("<html><body>hi</body></html>", baseURL: URL(string: "https://example.com/")!)
				let untrusted: [String: Any]? = try await wv.asyncJS(
					"return { hasChrome: Boolean(window.chrome), reply: await webkit.messageHandlers.mosaicWebStore.postMessage({ op: 'list' }) };"
				)
				#expect(untrusted?["hasChrome"] as? Bool == false && (untrusted?["reply"] == nil || untrusted?["reply"] is NSNull))

				try await wv.loadHTMLAndWait("<html><body>store</body></html>", baseURL: URL(string: "https://chromewebstore.google.com/detail/store-ext/\(chromeID)")!)
				let status: [String: Any]? = try await wv.asyncJS("""
				return {
				  theme: await new Promise(r => chrome.webstorePrivate.getExtensionStatus(id, '{"theme":{}}', r)),
				  ext: await new Promise(r => chrome.webstorePrivate.getExtensionStatus(id, '{}', r)),
				};
				""", arguments: ["id": chromeID])
				#expect(status?["theme"] as? String == "blocklisted" && status?["ext"] as? String == "installable")

				let cancelRes: String? = try await wv.asyncJS(
					"return await new Promise(r => chrome.webstorePrivate.beginInstallWithManifest3({ id, localizedName: 'Store Ext' }, r));",
					arguments: ["id": chromeID]
				)
				#expect(cancelRes == "user_cancelled" && manager.installed.isEmpty)
				#expect(lastInstallPrompt?.name == "Store Ext" && lastInstallPrompt?.permissions.count == 2)
				#expect(lastInstallPrompt?.hostAccessSummary?.contains("github.com") == true)

				allowConfirm.setValue(true)
				failDownload.setValue(true)
				let failRes: [String: Any]? = try await wv.asyncJS(
					"return await new Promise(r => chrome.webstorePrivate.beginInstallWithManifest3({ id, localizedName: 'Store Ext' }, code => r({ code, err: chrome.runtime.lastError?.message ?? null })));",
					arguments: ["id": chromeID]
				)
				#expect(failRes?["code"] as? String == "install_error" && (failRes?["err"] as? String)?.isEmpty == false)

				failDownload.setValue(false)
				let installRes: [String: Any]? = try await wv.asyncJS("""
				let installedEvent = null;
				chrome.management.onInstalled.addListener(info => { installedEvent = info.id; });
				const code = await new Promise(r => chrome.webstorePrivate.beginInstallWithManifest3({ id, localizedName: 'Store Ext' }, r));
				await new Promise(r => chrome.webstorePrivate.completeInstall(id, r));
				const status = await new Promise(r => chrome.webstorePrivate.getExtensionStatus(id, '{}', r));
				const dup = await new Promise(r => chrome.webstorePrivate.beginInstallWithManifest3({ id, localizedName: 'Store Ext' }, r));
				return { code, installedEvent, status, dup };
				""", arguments: ["id": chromeID])
				#expect(installRes?["code"] as? String == "" && installRes?["installedEvent"] as? String == chromeID)
				#expect(installRes?["status"] as? String == "enabled" && installRes?["dup"] as? String == "already_installed")
				#expect(manager.installed.count == 1)

				let otherBridge = ChromeWebStoreBridge(manager: manager, profileID: UUID()) { _, _ in false }
				#expect((await otherBridge.handle(body: ["op": "list"]) as? [[String: Any]])?.isEmpty == true)

				allowConfirm.setValue(false)
				let cancelUninstall: String? = try await wv.asyncJS(
					"return await new Promise(r => chrome.management.uninstall(id, { showConfirmDialog: true }, () => r(chrome.runtime.lastError?.message ?? null)));",
					arguments: ["id": chromeID]
				)
				#expect(cancelUninstall == "User cancelled" && manager.installed.count == 1)

				allowConfirm.setValue(true)
				let uninstallRes: [String: Any]? = try await wv.asyncJS("""
				let removedID = null;
				chrome.management.onUninstalled.addListener(x => { removedID = x; });
				const err = await new Promise(r => chrome.management.uninstall(id, { showConfirmDialog: true }, () => r(chrome.runtime.lastError?.message ?? null)));
				return { err, removedID };
				""", arguments: ["id": chromeID])
				#expect((uninstallRes?["err"] == nil || uninstallRes?["err"] is NSNull) && uninstallRes?["removedID"] as? String == chromeID)
				#expect(manager.installed.isEmpty && uninstalledNames.contains("Store Ext"))
			}
		}

		@Test func `CRX extensions use chromeID baseURL, send matching Origin, serve web_accessible_resources, and resolve redirect URLs`() async throws {
			let capturedOrigin = OSAllocatedUnfairLock<String?>(initialState: nil)
			let server = try await LoopbackHTTPServer.start { req in
				if let origin = req.headers["origin"] {
					capturedOrigin.withLock { $0 = origin }
				}
				return LoopbackHTTPServer.response(body: "<html><body>page</body></html>")
			}
			defer { server.stop() }

			let (crxData, chromeID) = try CRX3Fixture.buildSigned(files: [
				"manifest.json": """
				{
				  "manifest_version": 3, "name": "Compat & Redirect Ext", "version": "1.0",
				  "description": "Compat regression fixture",
				  "permissions": ["webNavigation", "notifications"],
				  "host_permissions": ["http://127.0.0.1/*"],
				  "background": { "service_worker": "bg.js", "type": "module" },
				  "options_ui": { "page": "options.html", "open_in_tab": true },
				  "content_scripts": [{ "matches": ["https://x.com/*"], "js": ["cs.js"] }],
				  "web_accessible_resources": [{ "resources": ["auth/*.html", "war.txt"], "matches": ["<all_urls>"] }]
				}
				""",
				"bg.js": """
				chrome.webNavigation.onHistoryStateUpdated.addListener(() => {}, { url: [{ hostSuffix: "x.com" }] });
				chrome.runtime.onUpdateAvailable.addListener(() => {});
				fetch("\(server.url("/origin-check").absoluteString)", { method: "POST", body: "hi" }).catch(() => {});
				chrome.notifications.create("shim-ok", {
				  type: "basic", title: "OK",
				  message: [typeof chrome.webNavigation.onHistoryStateUpdated.addListener, typeof chrome.webNavigation.onCommitted.addListener, typeof chrome.webNavigation.getFrame, typeof chrome.runtime.onUpdateAvailable.addListener].join(",")
				});
				""",
				"cs.js": "void 0;",
				"options.html": "<html><body>opts</body></html>",
				"auth/callback.html": "<html><body>cb</body></html>",
				"war.txt": "war-ok",
			])

			try await withTempDirectory("mosaic-compat-redirect") { storeRoot in
				let profileID = try await ExtensionHarness.seededProfileID()
				let notifBackend = TestNotificationClient()
				let manager = ExtensionManager(storageRoot: storeRoot, notifications: notifBackend, downloader: { _ in crxData })
				manager.dataStoreProvider = { _ in .nonPersistent() }
				let record = try await manager.installFromChromeWebStore(chromeID, profileID: profileID)

				let ctx = try #require(manager.controller(for: profileID).extensionContexts.first)
				#expect(ctx.baseURL.absoluteString == "chrome-extension://\(chromeID)/")
				#expect(ctx.hasAccess(to: URL(string: "https://x.com/home")!))

				let okKey = ExtensionCompatBridge.systemNotificationID(record.id, "shim-ok")
				#expect(await eventually(timeout: .seconds(15)) { notifBackend.delivered[okKey] != nil && capturedOrigin.withLock { $0 } != nil })
				#expect(notifBackend.delivered[okKey]?.body == "function,function,function,function")
				#expect(capturedOrigin.withLock { $0 } == "chrome-extension://\(chromeID)")
				#expect(manager.runtimeErrors[record.id] == nil)

				let pageConfig = WKWebViewConfiguration()
				pageConfig.websiteDataStore = .nonPersistent()
				pageConfig.webExtensionController = manager.controller(for: profileID)
				let pageView = WKWebView(frame: .zero, configuration: pageConfig)
				pageView.load(URLRequest(url: server.url("/")))
				#expect(await eventually { (try? await pageView.asyncJS("return document.body?.innerText === 'page';")) as Bool? == true })
				let warText: String? = try await pageView.asyncJS("return await (await fetch('chrome-extension://\(chromeID)/war.txt')).text();")
				#expect(warText == "war-ok")

				let oauthURL = URL(string: "chrome-extension://\(chromeID)/options.html?code=123#access_token=a%2Bb&refresh_token=r")!
				#expect(manager.resolveExtensionNavigationURL(oauthURL, profileID: profileID) == oauthURL)
				let byUUID = URL(string: "chrome-extension://\(record.id.uuidString.lowercased())/auth/callback.html#ok")!
				#expect(manager.resolveExtensionNavigationURL(byUUID, profileID: profileID)?.absoluteString == "chrome-extension://\(chromeID)/auth/callback.html#ok")
				for blocked in ["bg.js", "_mosaic_compat.js", "auth/../bg.js"] {
					#expect(manager.resolveExtensionNavigationURL(URL(string: "chrome-extension://\(chromeID)/\(blocked)")!, profileID: profileID) == nil)
				}
				#expect(manager.resolveExtensionNavigationURL(oauthURL, profileID: UUID()) == nil)

				let dup = try await manager.installFromChromeWebStore(chromeID, profileID: profileID)
				let dupCtx = try #require(manager.controller(for: profileID).extensionContexts.first { $0.uniqueIdentifier == dup.id.uuidString })
				#expect(dupCtx.baseURL.absoluteString == "chrome-extension://\(dup.id.uuidString.lowercased())/")
				await manager.uninstall(dup.id)

				await manager.setEnabled(record.id, isEnabled: false)
				#expect(manager.resolveExtensionNavigationURL(oauthURL, profileID: profileID) == nil)
				await manager.uninstall(record.id)
			}
		}

		@Test func `Permission prompts ignore undeclared URLs and persist explicit denial across origins`() async throws {
			try await withTempDirectory("mosaic-perm-denial") { tempRoot in
				let scopedDir = tempRoot.appending(path: "Scoped", directoryHint: .isDirectory)
				let activeDir = tempRoot.appending(path: "ActiveTab", directoryHint: .isDirectory)
				try ExtensionHarness.writeFiles([
					"manifest.json": #"{"manifest_version":3,"name":"Scoped Ext","version":"1.0","description":"test","permissions":["tabs"],"host_permissions":["https://www.youtube.com/*"]}"#,
				], to: scopedDir)
				try ExtensionHarness.writeFiles([
					"manifest.json": #"{"manifest_version":3,"name":"ActiveTab Ext","version":"1.0","description":"test","permissions":["activeTab"],"optional_permissions":["cookies"],"optional_host_permissions":["https://example.com/*"]}"#,
				], to: activeDir)

				let profileID = try await ExtensionHarness.seededProfileID()
				let manager = ExtensionManager(storageRoot: tempRoot.appending(path: "store"), notifications: TestNotificationClient())
				manager.dataStoreProvider = { _ in .nonPersistent() }
				var promptCount = 0
				manager.permissionPromptHandler = { _, _ in promptCount += 1; return false }

				let scopedRecord = try await manager.installUnpacked(from: scopedDir, profileID: profileID)
				let activeRecord = try await manager.installUnpacked(from: activeDir, profileID: profileID)
				let controller = manager.controller(for: profileID)
				let scopedCtx = try #require(controller.extensionContexts.first { $0.uniqueIdentifier == scopedRecord.id.uuidString })
				let activeCtx = try #require(controller.extensionContexts.first { $0.uniqueIdentifier == activeRecord.id.uuidString })

				let xHome = URL(string: "https://x.com/home")!
				let xNotifs = URL(string: "https://x.com/notifications")!

				let scopedAllowed: Set<URL> = await withCheckedContinuation { cont in
					manager.webExtensionController(controller, promptForPermissionToAccess: [xHome], in: nil, for: scopedCtx) { allowed, _ in cont.resume(returning: allowed) }
				}
				#expect(scopedAllowed.isEmpty && promptCount == 0)

				for url in [xHome, xNotifs] {
					let allowed: Set<URL> = await withCheckedContinuation { cont in
						manager.webExtensionController(controller, promptForPermissionToAccess: [url], in: nil, for: activeCtx) { allowed, _ in cont.resume(returning: allowed) }
					}
					#expect(allowed.isEmpty)
				}
				#expect(promptCount == 1 && activeCtx.permissionStatus(for: xHome) == .deniedExplicitly && activeCtx.permissionStatus(for: xNotifs) == .deniedExplicitly)

				for _ in 0..<2 {
					let allowed: Set<WKWebExtension.Permission> = await withCheckedContinuation { cont in
						manager.webExtensionController(controller, promptForPermissions: [.cookies], in: nil, for: activeCtx) { allowed, _ in cont.resume(returning: allowed) }
					}
					#expect(allowed.isEmpty)
				}
				#expect(promptCount == 2 && activeCtx.permissionStatus(for: .cookies) == .deniedExplicitly)

				let pattern = try WKWebExtension.MatchPattern(string: "https://example.com/*")
				for _ in 0..<2 {
					let allowed: Set<WKWebExtension.MatchPattern> = await withCheckedContinuation { cont in
						manager.webExtensionController(controller, promptForPermissionMatchPatterns: [pattern], in: nil, for: activeCtx) { allowed, _ in cont.resume(returning: allowed) }
					}
					#expect(allowed.isEmpty)
				}
				#expect(promptCount == 3 && activeCtx.permissionStatus(for: pattern) == .deniedExplicitly)

				await manager.uninstall(scopedRecord.id)
				await manager.uninstall(activeRecord.id)
			}
		}

		@Test func `Unpacked install pins chromeID from manifest key while CRX signature keeps precedence`() async throws {
			let der = P256.Signing.PrivateKey().publicKey.derRepresentation
			let manifestKey = der.base64EncodedString()
			let keyID = CRX3Verifier.encodeExtensionID(from: CRX3Verifier.crxIDForPublicKey(der))
			let (crxData, crxID) = try CRX3Fixture.buildSigned(files: [
				"manifest.json": #"{"manifest_version":3,"name":"CRX Precedence","version":"1.0","key":"\#(manifestKey)"}"#,
			])
			#expect(crxID != keyID)

			try await withTempDirectory("mosaic-unpacked-key") { tempRoot in
				let sourceDir = tempRoot.appending(path: "src", directoryHint: .isDirectory)
				try ExtensionHarness.writeFiles([
					"manifest.json": """
					{
					  "manifest_version": 3, "name": "Pinned Unpacked", "version": "1.0",
					  "key": "\(manifestKey)",
					  "web_accessible_resources": [{ "resources": ["auth/callback.html"], "matches": ["<all_urls>"] }]
					}
					""",
					"auth/callback.html": "<html><body>cb</body></html>",
				], to: sourceDir)

				let profileID = try await ExtensionHarness.seededProfileID()
				let manager = ExtensionManager(storageRoot: tempRoot.appending(path: "store"), notifications: TestNotificationClient()) { _ in crxData }
				manager.dataStoreProvider = { _ in .nonPersistent() }
				defer { manager.stop() }

				let unpacked = try await manager.installUnpacked(from: sourceDir, profileID: profileID)
				let unpackedCtx = try #require(manager.controller(for: profileID).extensionContexts.first { $0.uniqueIdentifier == unpacked.id.uuidString })
				#expect(unpacked.chromeID == keyID)
				#expect(unpackedCtx.baseURL.absoluteString == "chrome-extension://\(keyID)/")
				let callback = URL(string: "chrome-extension://\(keyID)/auth/callback.html?code=1")!
				#expect(manager.resolveExtensionNavigationURL(callback, profileID: profileID) == callback)

				let crx = try await manager.installFromChromeWebStore(crxID, profileID: profileID)
				let crxCtx = try #require(manager.controller(for: profileID).extensionContexts.first { $0.uniqueIdentifier == crx.id.uuidString })
				#expect(crx.chromeID == crxID && crxCtx.baseURL.absoluteString == "chrome-extension://\(crxID)/")
			}
		}
	}
}
