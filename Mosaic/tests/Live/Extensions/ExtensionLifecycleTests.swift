import AppKit
import WebKit
import Testing
import Foundation
@testable import Mosaic
import Dependencies

extension LiveSuite {
	@Suite("Extensions: Lifecycle, Isolation & Site Access")
	@MainActor
	struct ExtensionLifecycleTests {
		@Test func `ExtensionManager installs signed CRX3, toggles enabled state, uninstalls cleanly, and rejects symlinks`() async throws {
			try await withTempDirectory("mosaic-ext-live") { tempRoot in
				let (crxData, chromeID) = try CRX3Fixture.buildSigned(files: [
					"manifest.json": """
					{
					  "manifest_version": 3, "name": "Mosaic Live Test", "version": "1.0.0",
					  "description": "Minimal MV3 extension", "permissions": ["storage", "activeTab"],
					  "action": { "default_title": "Mosaic Test Action", "default_popup": "popup.html" }
					}
					""",
					"popup.html": "<!doctype html><html><body>Hello Extension</body></html>",
				])

				let profileID = try await ExtensionHarness.seededProfileID()
				let manager = ExtensionManager(storageRoot: tempRoot, notifications: TestNotificationClient(), downloader: { _ in crxData })
				manager.dataStoreProvider = { _ in .nonPersistent() }

				let record = try await manager.installFromChromeWebStore(chromeID, profileID: profileID)
				#expect(record.name == "Mosaic Live Test" && record.version == "1.0.0" && record.chromeID == chromeID && record.isEnabled)
				#expect(manager.toolbarItems(for: profileID, activeTabID: nil).first?.label == "Mosaic Test Action")

				await manager.setEnabled(record.id, isEnabled: false)
				#expect(manager.toolbarItems(for: profileID, activeTabID: nil).isEmpty)
				await manager.setEnabled(record.id, isEnabled: true)
				#expect(manager.toolbarItems(for: profileID, activeTabID: nil).count == 1)

				let extDir = tempRoot.appending(path: record.folderName)
				#expect(FileManager.default.fileExists(atPath: extDir.path))
				await manager.uninstall(record.id)
				#expect(manager.installed.isEmpty && !FileManager.default.fileExists(atPath: extDir.path))

				let symlinkSource = tempRoot.appending(path: "bad_unpacked", directoryHint: .isDirectory)
				try FileManager.default.createDirectory(at: symlinkSource, withIntermediateDirectories: true)
				try FileManager.default.createSymbolicLink(at: symlinkSource.appending(path: "leak"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
				await #expect(throws: ExtensionInstallError.self) {
					_ = try await manager.installUnpacked(from: symlinkSource, profileID: profileID)
				}
			}
		}

		@Test func `Loaded extensions use a stable per-install baseURL, profile data store, and controller-matched tab adapters`() async throws {
			let profileStore = WKWebsiteDataStore.nonPersistent()
			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"Stable Origin Ext","version":"1.0.0","description":"test"}"#,
			], dataStore: profileStore) { ext in
				let ctx = try #require(ext.wkContext)
				#expect(ctx.baseURL == URL(string: "chrome-extension://\(ext.record.id.uuidString.lowercased())/")!)
				#expect(ext.controller.configuration.webViewConfiguration.websiteDataStore === profileStore)
				#expect(ctx.webViewConfiguration?.websiteDataStore === profileStore)
				#expect(ctx.webViewConfiguration?.websiteDataStore !== WKWebsiteDataStore.default())

				let extWin = MosaicExtensionWindowAdapter(profileID: ext.profileID, tabLookup: { _ in nil })
				let extPageWV = try WKWebView(frame: .zero, configuration: #require(ctx.webViewConfiguration))
				#expect(MosaicExtensionTabAdapter(tabID: UUID(), profileID: ext.profileID, windowAdapter: extWin, popupWebView: extPageWV).webView(for: ctx) === extPageWV)

				let unconfigured = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
				#expect(MosaicExtensionTabAdapter(tabID: UUID(), profileID: ext.profileID, windowAdapter: extWin, popupWebView: unconfigured).webView(for: ctx) == nil)

				let mismatchedCfg = WKWebViewConfiguration()
				mismatchedCfg.webExtensionController = WKWebExtensionController(configuration: .nonPersistent())
				let mismatched = WKWebView(frame: .zero, configuration: mismatchedCfg)
				#expect(MosaicExtensionTabAdapter(tabID: UUID(), profileID: ext.profileID, windowAdapter: extWin, popupWebView: mismatched).webView(for: ctx) == nil)
			}
		}

		@Test func `Content script runtime.sendMessage resolves sender.tab across Cmd+T, cold-wake, swapped, and auxiliary tabs`() async throws {
			let server = try await LoopbackHTTPServer.start { _ in LoopbackHTTPServer.response(body: "<html><body>ok</body></html>") }
			defer { server.stop() }

			let profileID = try await ExtensionHarness.seededProfileID()
			let (coldID, cmdTID, auxID) = (UUID(), UUID(), UUID())
			let host = TestExtensionTabHost(profileID: profileID, tabID: coldID)
			let dataStore = WKWebsiteDataStore.nonPersistent()

			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"TabMsg","version":"1","description":"test","background":{"service_worker":"bg.js"},"content_scripts":[{"matches":["http://127.0.0.1/*"],"js":["c.js"],"run_at":"document_idle"}],"host_permissions":["http://127.0.0.1/*"]}"#,
				"bg.js": "chrome.runtime.onMessage.addListener((m,s,r)=>r({p:m.p,ok:s.tab?.id>=0}));",
				"c.js": "chrome.runtime.sendMessage({p:location.pathname},r=>{const e=chrome.runtime.lastError?.message;document.title=e?'ERR:'+e:'OK:'+r.p+':'+r.ok;});",
			], dataStore: dataStore, browserHost: host) { ext in
				let ctx = try #require(ext.wkContext)
				try await ctx.loadBackgroundContent()

				@MainActor func check(_ path: String, attach: (WKWebView) -> Void) async {
					let cfg = WKWebViewConfiguration()
					cfg.websiteDataStore = dataStore
					cfg.webExtensionController = ext.controller
					let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100), configuration: cfg)
					attach(wv)
					wv.load(URLRequest(url: server.url(path)))
					#expect(await eventually(timeout: .seconds(15)) { (wv.title ?? "").hasPrefix("OK:") || (wv.title ?? "").hasPrefix("ERR:") })
					#expect(wv.title == "OK:\(path):true")
				}

				await check("/cold") { host.webViews[coldID] = $0 }
				await check("/swapped") { host.webViews[coldID] = $0 }
				await check("/cmdt") {
					host.tabIDs.append(cmdTID); host.activeTabID = cmdTID; host.webViews[cmdTID] = $0
					ext.manager.notifyTabActivated(cmdTID, previousTabID: coldID, profileID: ext.profileID)
				}
				let auxWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
				auxWin.isReleasedWhenClosed = false
				await check("/aux") {
					ext.manager.registerPopupWindow(tabID: auxID, profileID: ext.profileID, window: auxWin, webView: $0, url: server.url("/aux"))
				}
				auxWin.close()
				#expect(ext.manager.webExtensionController(ext.controller, openWindowsFor: ctx).count == 1)
			}
		}

		@Test func `Overlapping content_scripts patterns collapse to minimal grants and inject once`() async throws {
			let pathEntries = (0..<12).map { idx in
				#"{ "matches": ["*://inject.example.com/p\#(idx)", "*://inject.example.com/p\#(idx)/*"], "js": ["noop.js"] }"#
			}.joined(separator: ",\n")

			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": """
				{
				  "manifest_version": 3, "name": "Single Inject Ext", "version": "1.0.0", "description": "test",
				  "host_permissions": ["*://*.example.com/*"],
				  "content_scripts": [
				    { "matches": ["*://inject.example.com/*"], "js": ["count.js"], "run_at": "document_start", "world": "MAIN" },
				    \(pathEntries)
				  ]
				}
				""",
				"count.js": "window.__mosaicInjectCount = (window.__mosaicInjectCount || 0) + 1;",
				"noop.js": "// noop\n",
			]) { ext in
				let ctx = try #require(ext.wkContext)
				#expect(ctx.grantedPermissionMatchPatterns.count == 1)

				let cfg = WKWebViewConfiguration()
				cfg.websiteDataStore = ext.dataStore
				cfg.webExtensionController = ext.controller
				let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 150), configuration: cfg)
				try await wv.loadHTMLAndWait("<!doctype html><html><head><title>Injected</title></head><body>ok</body></html>", baseURL: URL(string: "https://inject.example.com/")!)
				#expect(try await wv.js("window.__mosaicInjectCount || 0") as Int? == 1)
			}
		}

		@Test func `allowInPrivate gates hasAccessToPrivateData, private toolbar items, windows, and injection`() async throws {
			let (privateProfileID, privateTabID) = (UUID(), UUID())
			let privateStore = WKWebsiteDataStore.nonPersistent()

			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": """
				{
				  "manifest_version": 3, "name": "Private Toggle Ext", "version": "1.0.0", "description": "test",
				  "action": { "default_title": "Private Toggle" },
				  "content_scripts": [{ "matches": ["https://priv.example.com/*"], "js": ["content.js"], "run_at": "document_start" }]
				}
				""",
				"content.js": "document.documentElement.dataset.mosaicPriv = '1';",
			]) { ext in
				let privateHost = TestExtensionTabHost(profileID: privateProfileID, tabID: privateTabID)
				ext.manager.registerPrivateWindow(host: privateHost, sourceProfileID: ext.profileID, privateProfileID: privateProfileID)
				defer { ext.manager.unregisterPrivateWindow(privateProfileID: privateProfileID) }
				let ctx = try #require(ext.wkContext)

				@MainActor func loadPrivatePageInjected() async throws -> Bool {
					let cfg = WKWebViewConfiguration()
					cfg.websiteDataStore = privateStore
					cfg.userContentController = WKUserContentController()
					cfg.webExtensionController = ext.controller
					let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 150), configuration: cfg)
					try await wv.loadHTMLAndWait("<!doctype html><html><head><title>PrivLoaded</title></head><body>ok</body></html>", baseURL: URL(string: "https://priv.example.com/")!)
					return (try? await wv.js("document.documentElement.dataset.mosaicPriv === '1'")) as Bool? ?? false
				}

				#expect(!ext.record.allowInPrivate && !ctx.hasAccessToPrivateData)
				#expect(ext.manager.toolbarItems(for: privateProfileID, activeTabID: privateTabID).isEmpty)
				#expect(ext.manager.webExtensionController(ext.controller, openWindowsFor: ctx).allSatisfy { !$0.isPrivate!(for: ctx) })
				#expect(try await loadPrivatePageInjected() == false)

				ext.manager.setAllowInPrivate(ext.record.id, allow: true)
				#expect(ctx.hasAccessToPrivateData && ext.manager.toolbarItems(for: privateProfileID, activeTabID: privateTabID).map(\.id) == [ext.record.id])
				#expect(ext.manager.webExtensionController(ext.controller, openWindowsFor: ctx).contains { $0.isPrivate!(for: ctx) })
				#expect(try await loadPrivatePageInjected() == true)

				ext.manager.setAllowInPrivate(ext.record.id, allow: false)
				#expect(!ctx.hasAccessToPrivateData && ext.manager.toolbarItems(for: privateProfileID, activeTabID: privateTabID).isEmpty)
				#expect(try await loadPrivatePageInjected() == false)
			}
		}

		@Test func `Customizable site access policy restricts specific-site and all-sites extensions in WebKit`() async throws {
			try await withTempDirectory("mosaic-site-access") { tempRoot in
				let specificDir = tempRoot.appending(path: "Specific", directoryHint: .isDirectory)
				let allSitesDir = tempRoot.appending(path: "AllSites", directoryHint: .isDirectory)
				try ExtensionHarness.writeFiles([
					"manifest.json": #"{"manifest_version":3,"name":"Specific Site Ext","version":"1.0","description":"test","host_permissions":["https://alpha.example/*","https://beta.example/*"]}"#,
				], to: specificDir)
				try ExtensionHarness.writeFiles([
					"manifest.json": #"{"manifest_version":3,"name":"All Sites Ext","version":"1.0","description":"test","host_permissions":["<all_urls>"]}"#,
				], to: allSitesDir)

				let profileID = try await ExtensionHarness.seededProfileID()
				let manager = ExtensionManager(storageRoot: tempRoot.appending(path: "store"), notifications: TestNotificationClient())
				manager.dataStoreProvider = { _ in .nonPersistent() }
				let alphaURL = URL(string: "https://alpha.example/page")!
				let betaURL = URL(string: "https://beta.example/page")!

				let specific = try await manager.installUnpacked(from: specificDir, profileID: profileID)
				let controller = manager.controller(for: profileID)
				let specificCtx = try #require(controller.extensionContexts.first { $0.uniqueIdentifier == specific.id.uuidString })
				let details = manager.details(for: specific.id, iconSize: CGSize(width: 32, height: 32))
				#expect(!details.accessesAllSites && details.requestedPatterns == ["https://alpha.example/*", "https://beta.example/*"])
				#expect(specificCtx.hasAccess(to: alphaURL) && specificCtx.hasAccess(to: betaURL))

				manager.updateSiteAccess(for: specific.id) { $0.setPattern("https://alpha.example/*", allowed: false, among: details.requestedPatterns) }
				#expect(manager.siteAccessPolicy(for: specific.id).mode == .specificSites && !specificCtx.hasAccess(to: alphaURL) && specificCtx.hasAccess(to: betaURL))

				manager.updateSiteAccess(for: specific.id) { $0.setPattern("https://alpha.example/*", allowed: true, among: details.requestedPatterns) }
				#expect(manager.siteAccessPolicy(for: specific.id).mode == .allAllowed && specificCtx.hasAccess(to: alphaURL))

				let allExt = try await manager.installUnpacked(from: allSitesDir, profileID: profileID)
				let allCtx = try #require(controller.extensionContexts.first { $0.uniqueIdentifier == allExt.id.uuidString })
				#expect(allCtx.hasAccess(to: alphaURL) && allCtx.hasAccess(to: betaURL))

				manager.updateSiteAccess(for: allExt.id) { $0 = ExtensionSiteAccessPolicy(mode: .onClick) }
				#expect(!allCtx.hasAccess(to: alphaURL) && !allCtx.hasAccess(to: betaURL))

				#expect(manager.updateSiteAccess(for: allExt.id) { $0.addAllowedSite("alpha.example") })
				#expect(manager.siteAccessPolicy(for: allExt.id).mode == .specificSites && allCtx.hasAccess(to: alphaURL) && !allCtx.hasAccess(to: betaURL))

				manager.updateSiteAccess(for: allExt.id) { $0.removeAllowedSite("*://alpha.example/*") }
				#expect(!allCtx.hasAccess(to: alphaURL))

				await manager.uninstall(specific.id)
				await manager.uninstall(allExt.id)
			}
		}

		@Test func `AppSession wires extension controller and matching data store before initial tab creation`() throws {
			let suiteName = "MosaicAppSessionExt-\(UUID().uuidString)"
			let defaults = try #require(UserDefaults(suiteName: suiteName))
			defer { defaults.removePersistentDomain(forName: suiteName) }

			try withTempDirectory("mosaic-appsession-ext") { tempRoot in
				try withDependencies {
					$0.defaultAppStorage = defaults
					$0.mosaicStorageRoot = tempRoot
				} operation: {
					defaults.set(false, forKey: "adblockBlockAds")
					defaults.set(false, forKey: "adblockBlockTrackers")
					defaults.set(false, forKey: "adblockBlockCookieBanners")

					let session = AppSession()
					let profileID = try #require(session.store.activeProfile?.id)
					let initialTabID = try #require(session.store.openTab(url: URL(string: "https://example.com")!)).id
					defer {
						session.stop()
						for live in session.pool.liveSessions {
							session.pool.closeTab(live.tabID)
						}
						session.mainWindowController.window?.close()
						session.runtime.releasePersistentDataStore(for: profileID)
					}

					#expect(session.pool.liveTabCount == 0 && session.mainWindowController.extensionManager === session.extensionManager)
					session.start()

					let initialWebView = try #require(session.pool.webView(for: initialTabID))
					let controller = session.extensionManager.controller(for: profileID)
					#expect(initialWebView.configuration.webExtensionController === controller)
					#expect(initialWebView.configuration.websiteDataStore === controller.configuration.defaultWebsiteDataStore)
				}
			}
		}

		@Test func `Startup processes pending main queue work between extension loads`() async throws {
			try await withTempDirectory("mosaic-ext-start") { root in
				let profileID = try await ExtensionHarness.seededProfileID()
				let storage = root.appending(path: "storage")
				let source = root.appending(path: "source")
				try ExtensionHarness.writeFiles([
					"manifest.json": #"{"manifest_version":3,"name":"Fixture","version":"1.0","description":"Test"}"#,
				], to: source)
				let seeder = ExtensionManager(storageRoot: storage, dataStoreProvider: { _ in .nonPersistent() })
				for _ in 0..<2 {
					_ = try await seeder.installUnpacked(from: source, profileID: profileID)
				}
				seeder.stop()

				let manager = ExtensionManager(storageRoot: storage)
				defer { manager.stop() }
				var loadedCount: Int?
				manager.dataStoreProvider = { [weak manager] _ in
					DispatchQueue.main.async {
						loadedCount = manager?.controller(for: profileID).extensionContexts.count
					}
					return .nonPersistent()
				}

				await manager.ensureStarted(profileID: profileID)
				#expect(loadedCount == 1)
				#expect(manager.controller(for: profileID).extensionContexts.count == 2)
			}
		}

		@Test func `ExtensionManager starts profile controllers lazily and counts injected content_scripts weight`() async throws {
			#expect(ExtensionManager.injectedContentCount(in: [:]) == 0)
			#expect(ExtensionManager.injectedContentCount(in: [
				"content_scripts": [
					["matches": ["https://a.example/*"], "css": ["a.css", "b.css"], "js": ["a.js"]],
					["matches": ["https://b.example/*"], "js": ["b.js", "c.js"]],
				],
			]) == 5)

			try await withTempDirectory("mosaic-ext-lazy-profile") { tempRoot in
				let store = BrowserStore()
				let profileA = try #require(store.activeProfile?.id)
				let profileB = store.createProfile(name: "Work").id

				let extADir = tempRoot.appending(path: "srcA", directoryHint: .isDirectory)
				let extBDir = tempRoot.appending(path: "srcB", directoryHint: .isDirectory)
				try ExtensionHarness.writeFiles([
					"manifest.json": #"{"manifest_version":3,"name":"Ext A","version":"1.0","description":"test"}"#,
				], to: extADir)
				try ExtensionHarness.writeFiles([
					"manifest.json": #"{"manifest_version":3,"name":"Ext B","version":"1.0","description":"test","options_ui":{"page":"options.html"}}"#,
					"options.html": "<!doctype html><html><body>Options</body></html>",
				], to: extBDir)

				let storage = tempRoot.appending(path: "storage", directoryHint: .isDirectory)
				let seeder = ExtensionManager(storageRoot: storage, notifications: TestNotificationClient())
				seeder.dataStoreProvider = { _ in .nonPersistent() }
				_ = try await seeder.installUnpacked(from: extADir, profileID: profileA)
				let recordB = try await seeder.installUnpacked(from: extBDir, profileID: profileB)
				seeder.stop()

				let manager = ExtensionManager(storageRoot: storage, notifications: TestNotificationClient())
				manager.dataStoreProvider = { _ in .nonPersistent() }
				defer { manager.stop() }

				#expect(!manager.hasLoadedController(for: profileA) && !manager.hasLoadedController(for: profileB))

				manager.start(profileID: profileA)
				#expect(await eventually { manager.hasLoadedController(for: profileA) && manager.controller(for: profileA).extensionContexts.count == 1 })
				#expect(!manager.hasLoadedController(for: profileB))

				// Toggling an extension in an unstarted profile persists without spinning up its controller.
				await manager.setEnabled(recordB.id, isEnabled: false)
				await manager.setEnabled(recordB.id, isEnabled: true)
				#expect(!manager.hasLoadedController(for: profileB))

				// Opening options on an unstarted profile starts its controller on demand.
				let host = TestExtensionTabHost(profileID: profileB, tabID: UUID())
				var openedOptionsURL: URL?
				host.onOpenTab = { url, pid in guard pid == profileB else { return nil }; openedOptionsURL = url; return UUID() }
				manager.browserHost = host
				#expect(await manager.openOptionsPage(for: recordB.id))
				#expect(openedOptionsURL?.lastPathComponent == "options.html")
				#expect(manager.hasLoadedController(for: profileB) && manager.controller(for: profileB).extensionContexts.count == 1)

				manager.stop()
				#expect(!manager.hasLoadedController(for: profileA) && !manager.hasLoadedController(for: profileB))
			}
		}

		@Test func `ExtensionBrowserHost exposes only live WebTabPool sessions and removes hibernated tabs`() async throws {
			let store = BrowserStore()
			let profileID = try #require(store.activeProfile?.id)
			let coldTab = try #require(store.openTab(url: URL(string: "https://cold.example.com")!, kind: .today, select: false))
			let liveTab = try #require(store.openTab(url: URL(string: "https://live.example.com")!, kind: .today, select: true))

			try await withMainWindow(store: store) { controller, pool, _ in
				_ = controller.ensureTabSession(for: liveTab, restoreFromDisk: false)
				#expect(controller.extensionTabIDs(for: profileID) == [liveTab.id])
				#expect(controller.extensionTabIndex(of: liveTab.id, for: profileID) == 0)
				#expect(controller.extensionTabIndex(of: coldTab.id, for: profileID) == nil)
				#expect(controller.extensionActiveTabID(for: profileID) == liveTab.id)

				_ = controller.ensureTabSession(for: coldTab, restoreFromDisk: false)
				#expect(controller.extensionTabIDs(for: profileID) == [liveTab.id, coldTab.id])
				#expect(controller.extensionTabIndex(of: liveTab.id, for: profileID) == 0)
				#expect(controller.extensionTabIndex(of: coldTab.id, for: profileID) == 1)

				#expect(await pool.hibernateTab(coldTab.id, captureSnapshot: false))
				#expect(controller.extensionTabIDs(for: profileID) == [liveTab.id])
				#expect(controller.extensionTabIndex(of: liveTab.id, for: profileID) == 0)
			}
		}

		@Test func `Site-specific extensions defer on startup, load on matching navigation with document_start injection, and idle-unload cleanly`() async throws {
			let server = try await LoopbackHTTPServer.start { req in
				LoopbackHTTPServer.response(body: "<!doctype html><html><head><title>Lazy \(req.path)</title></head><body>ok</body></html>")
			}
			defer { server.stop() }

			try await withTempDirectory("mosaic-ext-lazy-site") { tempRoot in
				let profileID = try await ExtensionHarness.seededProfileID()
				let globalDir = tempRoot.appending(path: "srcGlobal", directoryHint: .isDirectory)
				let loopbackDir = tempRoot.appending(path: "srcLoopback", directoryHint: .isDirectory)
				let otherSiteDir = tempRoot.appending(path: "srcOtherSite", directoryHint: .isDirectory)
				let menuSiteDir = tempRoot.appending(path: "srcMenusSite", directoryHint: .isDirectory)

				try ExtensionHarness.writeFiles([
					"manifest.json": """
					{
					  "manifest_version": 3, "name": "Global Ext", "version": "1.0", "description": "global",
					  "content_scripts": [{ "matches": ["<all_urls>"], "js": ["g.js"], "run_at": "document_start" }]
					}
					""",
					"g.js": "document.documentElement.dataset.globalLoaded = '1';",
				], to: globalDir)

				// Mirrors vidIQ-style extension: broad host_permissions but strictly site-specific content_scripts and no global hooks.
				try ExtensionHarness.writeFiles([
					"manifest.json": """
					{
					  "manifest_version": 3, "name": "Loopback Site Ext", "version": "1.0", "description": "site-specific",
					  "host_permissions": ["<all_urls>"],
					  "action": { "default_title": "Loopback Action", "default_popup": "popup.html" },
					  "content_scripts": [{ "matches": ["http://127.0.0.1/*"], "js": ["c.js"], "run_at": "document_start" }]
					}
					""",
					"c.js": "document.documentElement.dataset.lazyStart = document.readyState;",
					"popup.html": "<!doctype html><html><body>Popup</body></html>",
				], to: loopbackDir)

				try ExtensionHarness.writeFiles([
					"manifest.json": """
					{
					  "manifest_version": 3, "name": "Other Site Ext", "version": "1.0", "description": "other-site",
					  "action": { "default_title": "Other Action" },
					  "content_scripts": [{ "matches": ["https://other.example/*"], "js": ["o.js"], "run_at": "document_idle" }]
					}
					""",
					"o.js": "document.documentElement.dataset.otherLoaded = '1';",
				], to: otherSiteDir)

				try ExtensionHarness.writeFiles([
					"manifest.json": """
					{
					  "manifest_version": 3, "name": "Menu Site Ext", "version": "1.0", "description": "uses contextMenus",
					  "permissions": ["contextMenus"],
					  "content_scripts": [{ "matches": ["https://menus.example/*"], "js": ["m.js"] }]
					}
					""",
					"m.js": "document.documentElement.dataset.menuLoaded = '1';",
				], to: menuSiteDir)

				let storage = tempRoot.appending(path: "storage", directoryHint: .isDirectory)
				let seeder = ExtensionManager(storageRoot: storage, notifications: TestNotificationClient())
				seeder.dataStoreProvider = { _ in .nonPersistent() }
				let globalRec = try await seeder.installUnpacked(from: globalDir, profileID: profileID)
				let loopbackRec = try await seeder.installUnpacked(from: loopbackDir, profileID: profileID)
				let otherRec = try await seeder.installUnpacked(from: otherSiteDir, profileID: profileID)
				let menuRec = try await seeder.installUnpacked(from: menuSiteDir, profileID: profileID)
				seeder.stop()

				let dataStore = WKWebsiteDataStore.nonPersistent()
				let tabID = UUID()
				let host = TestExtensionTabHost(profileID: profileID, tabID: tabID)
				let manager = ExtensionManager(storageRoot: storage, notifications: TestNotificationClient())
				manager.dataStoreProvider = { _ in dataStore }
				manager.browserHost = host
				defer { manager.stop() }

				let runtime = MosaicEngineRuntime()
				runtime.extensionManager = manager

				let isLoaded: (UUID) -> Bool = { id in
					manager.controller(for: profileID).extensionContexts.contains { $0.uniqueIdentifier == id.uuidString }
				}

				// Cold startup: global and contextMenus extensions load eagerly; pure site-specific extensions stay unloaded yet visible in toolbar.
				await manager.ensureStarted(profileID: profileID)
				#expect(isLoaded(globalRec.id) && isLoaded(menuRec.id))
				#expect(!isLoaded(loopbackRec.id) && !isLoaded(otherRec.id))

				let toolbarBefore = manager.toolbarItems(for: profileID, activeTabID: nil)
				let loopbackItem = try #require(toolbarBefore.first { $0.id == loopbackRec.id })
				#expect(loopbackItem.label == "Loopback Action")

				// Navigating to 127.0.0.1 triggers lazy loading inside decidePolicyForNavigationAction and injects document_start on the very first load.
				let cfg = WKWebViewConfiguration()
				cfg.websiteDataStore = dataStore
				manager.attach(to: cfg, profileID: profileID, isPrivate: false)
				let webView = MosaicWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 240), configuration: cfg)
				host.webViews[tabID] = webView
				let delegate = MosaicWebViewDelegate(webView: webView, profileID: profileID, isPrivate: false, runtime: runtime)
				defer { delegate.detach(closing: true) }

				let matchURL = server.url("/first")
				webView.loadNavigableURL(matchURL)
				await webView.waitUntilLoaded(timeout: .seconds(5))

				#expect(isLoaded(loopbackRec.id))
				#expect(!isLoaded(otherRec.id))
				#expect(try await webView.js("document.documentElement.dataset.globalLoaded") as String? == "1")
				#expect(try await webView.js("document.documentElement.dataset.lazyStart") as String? == "loading")

				// While the matching tab is live, idle sweep keeps the extension loaded.
				#expect(manager.unloadIdleLazyExtensions(idleTimeoutOverride: 0) == 0)
				#expect(isLoaded(loopbackRec.id))

				// Once no matching tab remains, idle sweep unloads the site-specific extension while keeping global loaded and toolbar intact.
				host.tabIDs = []
				#expect(manager.unloadIdleLazyExtensions(idleTimeoutOverride: 0) == 1)
				#expect(!isLoaded(loopbackRec.id))
				#expect(isLoaded(globalRec.id))
				#expect(manager.toolbarItems(for: profileID, activeTabID: nil).contains { $0.id == loopbackRec.id })

				// Re-enabling a lazy extension with no matching tab keeps it deferred.
				await manager.setEnabled(otherRec.id, isEnabled: false)
				await manager.setEnabled(otherRec.id, isEnabled: true)
				#expect(!isLoaded(otherRec.id))

				// Revisiting a matching URL reloads and injects cleanly again.
				host.tabIDs = [tabID]
				webView.loadNavigableURL(server.url("/second"))
				await webView.waitUntilLoaded(timeout: .seconds(5))
				#expect(isLoaded(loopbackRec.id))
				#expect(try await webView.js("document.documentElement.dataset.lazyStart") as String? == "loading")
			}
		}

		@Test func `Lazy wake-ups and reloads suppress spurious onInstalled(install) while genuine fresh installs still fire once`() async throws {
			try await withTempDirectory("mosaic-ext-oninstalled") { tempRoot in
				func writeFixture(_ name: String, tag: String, domain: String, backgroundJSON: String, extra: [String: String] = [:]) throws -> URL {
					let dir = tempRoot.appending(path: name, directoryHint: .isDirectory)
					var files: [String: String] = [
						"manifest.json": """
						{
						  "manifest_version": 3, "name": "\(name)", "version": "1.0.0", "description": "test",
						  "permissions": ["tabs"],
						  "background": \(backgroundJSON),
						  "content_scripts": [{ "matches": ["https://\(domain)/*"], "js": ["c.js"] }]
						}
						""",
						"c.js": "// content\n",
						"bg.js": """
						chrome.runtime.onInstalled.addListener((d) => {
						  chrome.tabs.create({ url: 'https://events.example/\(tag)-installed-' + d.reason });
						});
						chrome.tabs.create({ url: 'https://events.example/\(tag)-boot' });
						""",
					]
					files.merge(extra) { _, new in new }
					try ExtensionHarness.writeFiles(files, to: dir)
					return dir
				}

				let profileID = try await ExtensionHarness.seededProfileID()
				let swDir = try writeFixture("LazySW", tag: "sw", domain: "sw.example", backgroundJSON: #"{"service_worker":"bg.js"}"#)
				let pageDir = try writeFixture(
					"LazyPage", tag: "page", domain: "page.example",
					backgroundJSON: #"{"page":"bg.html","persistent":false}"#,
					extra: ["bg.html": "<!doctype html><script src='bg.js'></script>"]
				)
				let freshDir = try writeFixture("FreshSW", tag: "fresh", domain: "fresh.example", backgroundJSON: #"{"service_worker":"bg.js"}"#)

				let storage = tempRoot.appending(path: "storage", directoryHint: .isDirectory)
				let seeder = ExtensionManager(storageRoot: storage, notifications: TestNotificationClient())
				seeder.dataStoreProvider = { _ in .nonPersistent() }
				_ = try await seeder.installUnpacked(from: swDir, profileID: profileID)
				_ = try await seeder.installUnpacked(from: pageDir, profileID: profileID)
				seeder.stop()

				let tabID = UUID()
				let host = TestExtensionTabHost(profileID: profileID, tabID: tabID)
				host.tabIDs = []
				var openedURLs: [String] = []
				host.onOpenTab = { url, _ in
					if let url { openedURLs.append(url.absoluteString) }
					return UUID()
				}

				let manager = ExtensionManager(storageRoot: storage, notifications: TestNotificationClient())
				manager.dataStoreProvider = { _ in .nonPersistent() }
				manager.browserHost = host
				defer { manager.stop() }

				// Create controller and let it age past WebKit's 5-second startup window so load() triggers onInstalled(install).
				_ = manager.controller(for: profileID)
				await manager.ensureStarted(profileID: profileID)
				#expect(manager.controller(for: profileID).extensionContexts.isEmpty)
				try await Task.sleep(for: .milliseconds(5300))

				// 1. Waking an already-installed lazy MV3 service worker must NOT fire onInstalled(install).
				let swURL = URL(string: "https://sw.example/watch")!
				await manager.ensureExtensionsLoaded(for: swURL, profileID: profileID, isPrivate: false)
				#expect(await eventually(timeout: .seconds(10)) { openedURLs.contains("https://events.example/sw-boot") })
				try await Task.sleep(for: .milliseconds(300))
				#expect(!openedURLs.contains("https://events.example/sw-installed-install"))

				// 2. Idle-unloading and waking it again must still NOT fire onInstalled(install).
				#expect(manager.unloadIdleLazyExtensions(idleTimeoutOverride: 0) == 1)
				await manager.ensureExtensionsLoaded(for: swURL, profileID: profileID, isPrivate: false)
				#expect(await eventually(timeout: .seconds(10)) { openedURLs.filter { $0 == "https://events.example/sw-boot" }.count == 2 })
				try await Task.sleep(for: .milliseconds(300))
				#expect(!openedURLs.contains("https://events.example/sw-installed-install"))

				// 3. Waking an already-installed lazy background.page extension (without compat perms) must NOT fire onInstalled(install).
				await manager.ensureExtensionsLoaded(for: URL(string: "https://page.example/home")!, profileID: profileID, isPrivate: false)
				#expect(await eventually(timeout: .seconds(10)) { openedURLs.contains("https://events.example/page-boot") })
				try await Task.sleep(for: .milliseconds(300))
				#expect(!openedURLs.contains("https://events.example/page-installed-install"))
				#expect(manager.unloadIdleLazyExtensions(idleTimeoutOverride: 0) == 2)

				// 4. Genuine fresh install on the exact same aged controller MUST fire onInstalled(install) once,
				// stay exempt from idle-unload during its install session, and not re-fire after disable/re-enable.
				let freshRec = try await manager.installUnpacked(from: freshDir, profileID: profileID)
				#expect(await eventually(timeout: .seconds(10)) { openedURLs.contains("https://events.example/fresh-installed-install") })
				#expect(manager.unloadIdleLazyExtensions(idleTimeoutOverride: 0) == 0)

				host.tabIDs = [tabID]
				host.urls[tabID] = URL(string: "https://fresh.example/app")!
				await manager.setEnabled(freshRec.id, isEnabled: false)
				await manager.setEnabled(freshRec.id, isEnabled: true)
				#expect(await eventually(timeout: .seconds(10)) { openedURLs.filter { $0 == "https://events.example/fresh-boot" }.count == 2 })
				try await Task.sleep(for: .milliseconds(300))
				#expect(openedURLs.filter { $0 == "https://events.example/fresh-installed-install" }.count == 1)
			}
		}

		@Test func `Content-script cleanup shim preserves live messaging, honors bfcache, migrates existing bundles, and releases discarded-frame listeners`() async throws {
			let parentHTML = """
			<!doctype html><html><head><title>Waiting</title></head><body>
			<iframe id="f"></iframe>
			<script>
			const f = document.getElementById('f');
			let count = 0;
			let total = 0;
			window.__startFrames = (n) => {
			  total = n;
			  count = 0;
			  document.title = 'Running';
			  f.onload = () => {
			    if (f.contentDocument.documentElement.dataset.csReady !== '1') {
			      document.title = 'Missing';
			      return;
			    }
			    if (++count >= total) {
			      f.remove();
			      document.title = 'FramesDone';
			    } else {
			      f.src = '/child?n=' + count;
			    }
			  };
			  f.src = '/child?n=0';
			};
			</script></body></html>
			"""
			let childHTML = "<!doctype html><html><body>Child frame</body></html>"
			let server = try await LoopbackHTTPServer.start { req in
				let body = req.path.hasPrefix("/child") ? childHTML : parentHTML
				return LoopbackHTTPServer.response(extraHeaders: ["Cache-Control: no-store"], body: body)
			}
			defer { server.stop() }

			let profileID = try await ExtensionHarness.seededProfileID()
			let tabID = UUID()
			let host = TestExtensionTabHost(profileID: profileID, tabID: tabID)
			let dataStore = WKWebsiteDataStore.nonPersistent()

			// 1. Verify live messaging (top + iframe), manual removal, bfcache preservation, and non-persisted pagehide cleanup.
			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": """
				{
				  "manifest_version": 3, "name": "CS Cleanup Live", "version": "1.0.0", "description": "test",
				  "background": { "service_worker": "bg.js" },
				  "content_scripts": [{ "matches": ["http://127.0.0.1/*"], "all_frames": true, "run_at": "document_end", "js": ["cs.js"] }],
				  "host_permissions": ["http://127.0.0.1/*"]
				}
				""",
				"bg.js": """
				chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
				  if (msg.ping) {
				    chrome.tabs.sendMessage(sender.tab.id, { echo: msg.ping }, { frameId: sender.frameId }, (reply) => {
				      sendResponse({ echoed: reply?.echoed ?? null, err: chrome.runtime.lastError?.message ?? null });
				    });
				    return true;
				  }
				});
				""",
				"cs.js": """
				(() => {
				  const isTop = window === window.top;
				  const buf = new Uint8Array(2 * 1024 * 1024).fill(7);
				  const onMsg = (msg, _sender, sendResponse) => {
				    if (msg.echo) sendResponse({ echoed: msg.echo + ':' + buf[0] });
				  };
				  chrome.runtime.onMessage.addListener(onMsg);

				  if (isTop) {
				    const manualFn = () => {};
				    chrome.runtime.onMessage.addListener(manualFn);
				    const hadBefore = chrome.runtime.onMessage.hasListener(manualFn);
				    browser.runtime.onMessage.removeListener(manualFn);
				    const hadAfter = chrome.runtime.onMessage.hasListener(manualFn);

				    // Persisted pagehide (bfcache) must keep active listeners intact.
				    window.dispatchEvent(new PageTransitionEvent('pagehide', { persisted: true }));
				    const keptOnBfcache = chrome.runtime.onMessage.hasListener(onMsg);

				    chrome.runtime.sendMessage({ ping: 'top' }, (res) => {
				      document.documentElement.dataset.topCheck = JSON.stringify({
				        hadBefore, hadAfter, keptOnBfcache, echoed: res?.echoed, err: res?.err
				      });
				    });
				  } else {
				    // Child frame: record whether non-persisted pagehide removed onMsg.
				    window.addEventListener('pagehide', (ev) => {
				      if (!ev.persisted) {
				        try { window.top.document.documentElement.dataset.childHasAfterHide = String(chrome.runtime.onMessage.hasListener(onMsg)); } catch {}
				      }
				    });
				    chrome.runtime.sendMessage({ ping: 'child' }, (res) => {
				      if (res?.echoed === 'child:7') {
				        try { window.top.document.documentElement.dataset.childEchoed = res.echoed; } catch {}
				      }
				    });
				    document.documentElement.dataset.csReady = '1';
				  }
				})();
				""",
			], dataStore: dataStore, browserHost: host) { ext in
				let ctx = try #require(ext.wkContext)
				try await ctx.loadBackgroundContent()

				let cfg = WKWebViewConfiguration()
				cfg.websiteDataStore = dataStore
				cfg.webExtensionController = ext.controller
				let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: cfg)
				let win = KeyTestWindow(contentRect: wv.frame, styleMask: [.titled], backing: .buffered, defer: false)
				win.isReleasedWhenClosed = false
				win.contentView = wv
				win.orderFront(nil)
				defer { win.close() }
				host.webViews[tabID] = wv

				wv.load(URLRequest(url: server.url("/")))
				#expect(await eventually(timeout: .seconds(15)) {
					let raw = (try? await wv.js("document.documentElement.dataset.topCheck")) as String?
					return raw != nil
				})
				let topJSON = try #require((try await wv.js("document.documentElement.dataset.topCheck")) as String?)
				let topDict = try #require(try JSONSerialization.jsonObject(with: Data(topJSON.utf8)) as? [String: Any])
				#expect(topDict["hadBefore"] as? Bool == true)
				#expect(topDict["hadAfter"] as? Bool == false)
				#expect(topDict["keptOnBfcache"] as? Bool == true)
				#expect(topDict["echoed"] as? String == "top:7")

				// Run 80 successive child iframes (160 MiB of 2 MiB buffers if retained) and remove the iframe.
				_ = try await wv.js("window.__startFrames(80); true;") as Bool?
				#expect(await eventually(timeout: .seconds(45)) { wv.title == "FramesDone" || wv.title == "Missing" })
				#expect(wv.title == "FramesDone")
				#expect((try await wv.js("document.documentElement.dataset.childEchoed")) as String? == "child:7")
				#expect((try await wv.js("document.documentElement.dataset.childHasAfterHide")) as String? == "false")

				// Verify WebContent physical footprint stays low instead of retaining ~160+ MiB of discarded iframe buffers.
				try await Task.sleep(for: .seconds(2))
				let pid = wv.webProcessPID
				#expect(pid > 0)
				let footprintBytes = TabLifecycleManager.physicalFootprintBytes(for: pid)
				#expect(footprintBytes > 0)
				let footprintMiB = Double(footprintBytes) / 1_048_576.0
				#expect(footprintMiB < 120.0, "Expected cleaned WebContent footprint < 120 MiB, got \(footprintMiB) MiB")
			}

			// 2. Verify pre-existing already-installed bundle without shim gets migrated on ExtensionManager startup.
			try await withTempDirectory("mosaic-legacy-cs-live") { tempRoot in
				let storage = tempRoot.appending(path: "storage", directoryHint: .isDirectory)
				let legacyProfileID = try await ExtensionHarness.seededProfileID()
				let sourceDir = tempRoot.appending(path: "src", directoryHint: .isDirectory)
				try ExtensionHarness.writeFiles([
					"manifest.json": #"{"manifest_version":3,"name":"Legacy Migrate","version":"1.0","content_scripts":[{"matches":["http://127.0.0.1/*"],"all_frames":true,"js":["c.js"]}]}"#,
					"c.js": "document.documentElement.dataset.cleaned = String(Boolean(globalThis.__mosaicContentCleanupInstalled));",
				], to: sourceDir)

				let seeder = ExtensionManager(storageRoot: storage, notifications: TestNotificationClient())
				seeder.dataStoreProvider = { _ in .nonPersistent() }
				let record = try await seeder.installUnpacked(from: sourceDir, profileID: legacyProfileID)
				seeder.stop()

				// Strip the shim from disk to simulate an extension installed before this fix shipped.
				let installedDir = storage.appending(path: record.folderName, directoryHint: .isDirectory)
				try? FileManager.default.removeItem(at: installedDir.appending(path: ExtensionCompatScript.contentCleanupFilename))
				try Data(#"{"manifest_version":3,"name":"Legacy Migrate","version":"1.0","content_scripts":[{"matches":["http://127.0.0.1/*"],"all_frames":true,"js":["c.js"]}]}"#.utf8)
					.write(to: installedDir.appending(path: "manifest.json"))

				let freshStore = WKWebsiteDataStore.nonPersistent()
				let mgr = ExtensionManager(storageRoot: storage, notifications: TestNotificationClient())
				mgr.dataStoreProvider = { _ in freshStore }
				defer { mgr.stop() }
				let ctrl = mgr.controller(for: legacyProfileID)
				await mgr.ensureStarted(profileID: legacyProfileID)
				await mgr.ensureExtensionsLoaded(for: server.url("/child"), profileID: legacyProfileID, isPrivate: false)

				let cfg = WKWebViewConfiguration()
				cfg.websiteDataStore = freshStore
				cfg.webExtensionController = ctrl
				let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 150), configuration: cfg)
				wv.load(URLRequest(url: server.url("/child")))
				#expect(await eventually(timeout: .seconds(15)) {
					((try? await wv.js("document.documentElement.dataset.cleaned")) as String?) == "true"
				})
			}
		}
	}
}
