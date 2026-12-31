import AppKit
import WebKit
import Testing
import Foundation
@testable import Mosaic

extension LiveSuite {
	@Suite("Extensions: Site Access, Popups & Optional Hosts")
	@MainActor
	struct ExtensionAccessTests {
		@Test(arguments: [true, false])
		func popupClickGrantsOnlyTheClickedTab(requestsActiveTab: Bool) async throws {
			let profile = try await ExtensionHarness.seededProfileID()
			let host = TestExtensionTabHost(profileID: profile)
			let id = try #require(host.activeTabID)
			host.tabIDs.append(UUID())
			let url = URL(string: "https://first.invalid/")!
			for tab in host.tabIDs { host.urls[tab] = url }
			let permissions = requestsActiveTab ? #""permissions":["scripting","activeTab"]"# : #""permissions":["scripting"],"host_permissions":["<all_urls>"]"#
			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": """
				{"manifest_version":3,"name":"Popup","version":"1","description":"Test",
				 \(permissions),"action":{"default_popup":"popup.html"}}
				""",
				"popup.html": #"<body><script src="popup.js"></script></body>"#,
				"popup.js": """
				(async () => {
				    const tabs = await browser.tabs.query({});
				    const tab = tabs.find(t => t.active);
				    window.onlyActiveTabIsReadable = tabs.length === 2 && !!tab.url &&
				        tabs.every(t => t.active || (!t.url && !t.title));
				    await browser.scripting.executeScript({
				        target: {tabId:tab.id},
				        func: () => { document.body.dataset.clicked = 'yes'; }
				    });
				})();
				""",
			], browserHost: host) { ext in
				let context = try #require(ext.wkContext)
				if !requestsActiveTab { ext.manager.updateSiteAccess(for: ext.record.id) { $0.mode = .onClick } }
				let config = WKWebViewConfiguration()
				config.websiteDataStore = ext.dataStore
				config.webExtensionController = ext.controller
				for tab in host.tabIDs {
					let view = WKWebView(frame: .zero, configuration: config)
					host.webViews[tab] = view
					try await view.loadHTMLAndWait("<body>Test</body>", baseURL: url)
				}
				let tabs = context.openTabs.compactMap { $0 as? MosaicExtensionTabAdapter }
				let clicked = try #require(tabs.first { $0.tabID == id })
				let other = try #require(tabs.first { $0.tabID != id })
				let view = try #require(host.webViews[id])
				#expect(!context.hasAccess(to: url, in: clicked))

				let window = NSWindow(contentRect: NSRect(x: -8000, y: -8000, width: 100, height: 80), styleMask: .borderless, backing: .buffered, defer: false)
				let anchor = NSView(frame: NSRect(x: 10, y: 10, width: requestsActiveTab ? 26 : 70, height: 26))
				window.contentView?.addSubview(anchor)
				window.orderBack(nil)
				defer { context.action(for: clicked)?.closePopup(); window.orderOut(nil) }
				ext.manager.triggerAction(for: ext.record.id, profileID: profile, activeTabID: id, relativeTo: anchor)
				#expect(await eventually { (try? await view.js("document.body.dataset.clicked")) as String? == "yes" })
				let popover = try #require(context.action(for: clicked)?.popupPopover)
				#expect(await eventually { popover.isShown && popover.positioningRect == anchor.bounds })
				let popup = try #require(context.action(for: clicked)?.popupWebView)
				let isolated: Bool? = try await popup.js("window.onlyActiveTabIsReadable")
				#expect(isolated == true)
				#expect(context.hasAccess(to: url, in: clicked))
				#expect(!context.hasAccess(to: url, in: other))
				#expect(context.grantedPermissionMatchPatterns.isEmpty)

				ext.manager.updateSiteAccess(for: ext.record.id) { $0.mode = .specificSites }
				#expect(!context.hasAccess(to: url, in: clicked))
				context.userGesturePerformed(in: clicked)
				#expect(!context.hasAccess(to: url, in: clicked))
				let redacted: Bool? = try await popup.asyncJS("return (await browser.tabs.query({})).every(t => !t.url && !t.title)")
				#expect(redacted == true)
			}
		}

		@Test func onClickRespectsTheRequestedSchemeAndEndsOnReload() async throws {
			let profile = try await ExtensionHarness.seededProfileID()
			let host = TestExtensionTabHost(profileID: profile)
			let id = try #require(host.activeTabID)
			let url = URL(string: "https://first.invalid/")!
			let excluded = URL(string: "http://first.invalid/")!
			host.urls[id] = excluded
			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"Click","version":"1","description":"Test","host_permissions":["https://*/*"],"action":{}}"#,
			], browserHost: host) { ext in
				let context = try #require(ext.wkContext)
				let tab = try #require(context.openTabs.first as? MosaicExtensionTabAdapter)
				let anchor = NSView()
				ext.manager.updateSiteAccess(for: ext.record.id) { $0.mode = .onClick }
				ext.manager.triggerAction(for: ext.record.id, profileID: profile, activeTabID: id, relativeTo: anchor)
				#expect(!context.hasAccess(to: excluded, in: tab))

				host.urls[id] = url
				ext.manager.notifyTabChanged(id, profileID: profile, properties: .URL)
				ext.manager.triggerAction(for: ext.record.id, profileID: profile, activeTabID: id, relativeTo: anchor)
				#expect(context.hasAccess(to: url, in: tab))
				await ext.manager.setEnabled(ext.record.id, isEnabled: false)
				await ext.manager.setEnabled(ext.record.id, isEnabled: true)
				let reloaded = try #require(ext.wkContext)
				#expect(reloaded !== context && !reloaded.hasAccess(to: url, in: tab))
				ext.manager.updateSiteAccess(for: ext.record.id) { $0.addAllowedSite("first.invalid") }
				#expect(reloaded.hasAccess(to: url))
				#expect(!reloaded.hasAccess(to: excluded))
				#expect(!reloaded.hasPermission(.activeTab))
			}
		}

		@Test func optionalHostDecisionsSurviveSettingsAndRestartUntilRemoved() async throws {
			try await withTempDirectory { root in
				let source = root.appending(path: "source")
				try ExtensionHarness.writeFiles([
					"manifest.json": #"{"manifest_version":3,"name":"Optional","version":"1","description":"Test","host_permissions":["https://required.invalid/*"],"optional_host_permissions":["https://*.optional.invalid/*"]}"#,
					"request.html": "<body>Test</body>",
				], to: source)
				let profile = try await ExtensionHarness.seededProfileID()
				let approved = try WKWebExtension.MatchPattern(string: "https://first.optional.invalid/*")
				let denied = try WKWebExtension.MatchPattern(string: "https://second.optional.invalid/*")
				let required = try WKWebExtension.MatchPattern(string: "https://required.invalid/*")
				@MainActor func makeManager() -> ExtensionManager {
					ExtensionManager(storageRoot: root.appending(path: "store"), dataStoreProvider: { _ in .nonPersistent() }, downloadManager: nil, notifications: TestNotificationClient())
				}
				@MainActor func page(_ context: WKWebExtensionContext) async throws -> WKWebView {
					let view = try WKWebView(frame: .zero, configuration: #require(context.webViewConfiguration))
					view.load(URLRequest(url: context.baseURL.appending(path: "request.html")))
					try #require(await eventually { !view.isLoading && view.url != nil })
					return view
				}
				let manager = makeManager()
				let record = try await manager.installUnpacked(from: source, profileID: profile)
				let context = try #require(manager.controller(for: profile).extensionContexts.first)
				let view = try await page(context)
				var prompts = 0
				manager.permissionPromptHandler = { _, _ in
					prompts += 1
					return prompts == 1
				}
				let request = "return await browser.permissions.request({origins:[host]})"
				let grant: Bool? = try await view.asyncJS(request, arguments: ["host": approved.string])
				let deny: Bool? = try await view.asyncJS(request, arguments: ["host": denied.string])
				#expect(grant == true && deny == false && prompts == 2)
				#expect(manager.installed[id: record.id]?.siteAccessPolicy.optionalHosts.count == 2)

				manager.updateSiteAccess(for: record.id) { $0.setAllowAll(false) }
				#expect(context.grantedPermissionMatchPatterns.isEmpty)
				let blocked: Bool? = try await view.asyncJS(request, arguments: ["host": approved.string])
				#expect(blocked == false && prompts == 2)
				manager.stop()

				let next = makeManager()
				defer { next.stop() }
				await next.ensureStarted(profileID: profile)
				let restored = try #require(next.controller(for: profile).extensionContexts.first)
				#expect(restored.grantedPermissionMatchPatterns.isEmpty)
				next.updateSiteAccess(for: record.id) { $0.setPattern(required.string, allowed: true, among: [required.string]) }
				#expect(restored.permissionStatus(for: approved) == .grantedExplicitly)
				#expect(restored.permissionStatus(for: denied) == .deniedExplicitly)
				let newView = try await page(restored)
				let removed: Bool? = try await newView.asyncJS("return await browser.permissions.remove({origins:[host]})", arguments: ["host": approved.string])
				#expect(removed == true)
				#expect(await eventually { next.installed[id: record.id]?.siteAccessPolicy.optionalHosts[approved.string] == nil })
				await next.setEnabled(record.id, isEnabled: false)
				await next.setEnabled(record.id, isEnabled: true)
				let reloaded = try #require(next.controller(for: profile).extensionContexts.first)
				#expect(reloaded.grantedPermissionMatchPatterns.keys.map(\.string) == [required.string])
				#expect(reloaded.permissionStatus(for: denied) == .deniedExplicitly)
			}
		}

		@Test func restoreIgnoresUndeclaredHostsAndRespectsExplicitSiteOverrides() async throws {
			let optionalHosts: [String: Bool] = [
				"https://removed.invalid/*": true,
				"https://denied.invalid/*": false,
			]
			let profile = try await ExtensionHarness.seededProfileID()
			let host = TestExtensionTabHost(profileID: profile)
			let id = try #require(host.activeTabID)
			let deniedURL = URL(string: "https://denied.invalid/")!
			host.urls[id] = deniedURL
			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"Overrides","version":"1","description":"Test","host_permissions":["<all_urls>"],"optional_permissions":["activeTab"],"optional_host_permissions":["https://denied.invalid/*"],"action":{}}"#,
			], browserHost: host) { ext in
				let context = try #require(ext.wkContext)
				let tab = try #require(context.openTabs.first as? MosaicExtensionTabAdapter)
				ext.manager.updateSiteAccess(for: ext.record.id) { $0.optionalHosts = optionalHosts }
				#expect(context.permissionStatus(for: deniedURL) == .deniedExplicitly)
				#expect(!context.grantedPermissionMatchPatterns.keys.map(\.string).contains("https://removed.invalid/*"))

				ext.manager.updateSiteAccess(for: ext.record.id) { $0.addAllowedSite("denied.invalid") }
				#expect(context.hasAccess(to: deniedURL))

				ext.manager.updateSiteAccess(for: ext.record.id) { $0.mode = .allAllowed }
				#expect(context.permissionStatus(for: deniedURL) == .deniedExplicitly)
				ext.manager.updateSiteAccess(for: ext.record.id) { $0.mode = .onClick }
				ext.manager.triggerAction(for: ext.record.id, profileID: profile, activeTabID: id, relativeTo: NSView())
				#expect(context.hasAccess(to: deniedURL, in: tab))

				ext.manager.updateSiteAccess(for: ext.record.id) { $0.mode = .allAllowed }
				#expect(!context.hasPermission(.activeTab))
			}
		}

		@Test func actionPopoverStaysOpenAcrossPermissionPromptSheetAndOverlappingPrompts() async throws {
			let profile = try await ExtensionHarness.seededProfileID()
			let window = KeyTestWindow(contentRect: NSRect(x: -8000, y: -8000, width: 320, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
			window.isReleasedWhenClosed = false
			let anchor = NSView(frame: NSRect(x: 20, y: 20, width: 26, height: 26))
			window.contentView?.addSubview(anchor)
			hideTestWindow(window)
			defer { window.orderOut(nil) }

			let host = TestExtensionTabHost(profileID: profile)
			host.hostWindow = window
			let tabID = try #require(host.activeTabID)

			try await ExtensionHarness.withUnpacked(files: [
				"manifest.json": #"{"manifest_version":3,"name":"Popup Perm","version":"1","optional_permissions":["cookies"],"optional_host_permissions":["https://api.example.invalid/*"],"action":{"default_popup":"popup.html"}}"#,
				"popup.html": "<body>Popup</body>",
			], browserHost: host) { ext in
				let context = try #require(ext.wkContext)
				let tab = try #require(context.openTabs.first as? MosaicExtensionTabAdapter)
				defer { context.action(for: tab)?.closePopup() }

				ext.manager.triggerAction(for: ext.record.id, profileID: profile, activeTabID: tabID, relativeTo: anchor)
				let popover = try #require(context.action(for: tab)?.popupPopover)
				#expect(await eventually { popover.isShown })
				#expect(popover.behavior == .transient)

				let popup = try #require(context.action(for: tab)?.popupWebView)
				#expect(await eventually { !popup.isLoading && popup.url != nil })

				// 1. Real NSAlert sheet keeps the popover open and runs the post-permission continuation.
				let requestTask = Task { @MainActor in
					try await popup.asyncJS("""
					const granted = await browser.permissions.request({ permissions: ["cookies"] });
					return granted && await browser.permissions.contains({ permissions: ["cookies"] });
					""") as Bool?
				}
				#expect(await eventually { window.attachedSheet != nil })
				let sheet = try #require(window.attachedSheet)
				#expect(popover.isShown && popover.behavior == .applicationDefined)
				try #require(sheet.contentView?.recursiveSubviews.compactMap { $0 as? NSButton }.first { $0.title == "Allow" }).performClick(nil)
				#expect(try await requestTask.value == true)
				#expect(popover.isShown && popover.behavior == .transient)

				// 2. Overlapping prompts keep .applicationDefined until the last prompt finishes.
				let gates = [TestGate(), TestGate()]
				var nextGate = 0
				ext.manager.permissionPromptHandler = { _, _ in
					let gate = gates[nextGate]; nextGate += 1
					await gate.waitAndPass()
					return true
				}
				let pattern = try WKWebExtension.MatchPattern(string: "https://api.example.invalid/*")
				context.setPermissionStatus(.unknown, for: .cookies)

				let first = Task { @MainActor in
					await withCheckedContinuation { cont in
						ext.manager.webExtensionController(ext.controller, promptForPermissions: [.cookies], in: tab, for: context) { allowed, _ in cont.resume(returning: allowed) }
					}
				}
				let second = Task { @MainActor in
					await withCheckedContinuation { cont in
						ext.manager.webExtensionController(ext.controller, promptForPermissionMatchPatterns: [pattern], in: tab, for: context) { allowed, _ in cont.resume(returning: allowed) }
					}
				}
				for gate in gates { await gate.waitUntilEntered() }
				#expect(popover.behavior == .applicationDefined)

				gates[0].release()
				#expect(await first.value == [.cookies] && popover.behavior == .applicationDefined)
				gates[1].release()
				#expect(await second.value == [pattern] && popover.behavior == .transient && popover.isShown)
			}
		}
	}
}
