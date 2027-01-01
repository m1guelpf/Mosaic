import AppKit
import QuartzCore
import WebKit
import Testing
import WebKitSPI
import Foundation
@testable import Mosaic

extension LiveSuite {
	@Suite("WebKit Engine SPI", .serialized)
	@MainActor
	struct WebKitEngineTests {
		@Test func `Live WKWebView supports audio muting and immediate close`() async throws {
			let runtime = MosaicEngineRuntime()
			let webView = runtime.makeWebView(profileID: UUID(), isPrivate: true)
			try await webView.loadHTMLAndWait("<!doctype html><html><body>Hi</body></html>", baseURL: #require(URL(string: "https://mosaic.local")))

			#expect(!webView.isAudioMuted)
			webView.isAudioMuted = true
			#expect(webView.isAudioMuted)
			webView.isAudioMuted = false
			#expect(!webView.isAudioMuted)

			webView.closeImmediately()
			#expect(webView.isClosedPage)
		}

		@Test func `Blob fetches and blob Web Workers succeed on HTTPS pages`() async throws {
			let runtime = MosaicEngineRuntime()
			let webView = runtime.makeWebView(profileID: UUID(), isPrivate: true)
			defer { webView.closeImmediately() }

			try await webView.loadHTMLAndWait(
				"<!doctype html><html><body>ok</body></html>",
				baseURL: #require(URL(string: "https://example.com/"))
			)

			let result = try await webView.callAsyncJavaScript(
				"""
				const htmlURL = URL.createObjectURL(new Blob(['<p>blob-ok</p>'], { type: 'text/html' }));
				const fetched = await (await fetch(htmlURL)).text();
				URL.revokeObjectURL(htmlURL);

				const workerURL = URL.createObjectURL(new Blob(["postMessage('worker-ok');"], { type: 'application/javascript' }));
				const workerMsg = await new Promise((resolve, reject) => {
					const w = new Worker(workerURL);
					w.onmessage = (e) => { w.terminate(); resolve(e.data); };
					w.onerror = (e) => { w.terminate(); reject(e.message || 'worker error'); };
				});
				URL.revokeObjectURL(workerURL);
				return fetched + '|' + workerMsg;
				""",
				contentWorld: .page
			) as? String
			#expect(result == "<p>blob-ok</p>|worker-ok")
		}

		@Test func `Unstyled pages keep a white background in dark appearance while matching prefers-color-scheme: dark`() async throws {
			let runtime = MosaicEngineRuntime()
			let webView = MosaicWebView(
				frame: CGRect(x: 0, y: 0, width: 200, height: 120),
				configuration: runtime.makeConfiguration(profileID: UUID(), isPrivate: true)
			)
			webView.appearance = NSAppearance(named: .darkAqua)
			defer { webView.closeImmediately() }

			try await webView.loadHTMLAndWait(#"<!doctype html><html><body style="color:#202124">Hi</body></html>"#, baseURL: #require(URL(string: "about:blank")))
			let prefersDark: Bool? = try await webView.js("window.matchMedia('(prefers-color-scheme: dark)').matches")
			#expect(prefersDark == true)

			let snap = try await webView.takeSnapshot(configuration: nil)
			let rep = try #require(snap.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
			let pixel = try #require(rep.colorAt(x: rep.pixelsWide - 10, y: rep.pixelsHigh - 10)?.usingColorSpace(.sRGB))
			#expect(pixel.redComponent > 0.95 && pixel.greenComponent > 0.95 && pixel.blueComponent > 0.95)
		}

		@Test func `Websites follow system appearance regardless of light or dark space theme`() async throws {
			let originalAppearance = NSApplication.shared.appearance
			defer { NSApplication.shared.appearance = originalAppearance }

			NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
			let store = BrowserStore()
			let space = try #require(store.activeSpace)
			let lightTheme = SpaceTheme.presetPages[0].presets[0] // Cream (#F2EAE4)
			let darkTheme = SpaceTheme.default // Charcoal (#1A1A1A)
			#expect(!lightTheme.isDark && darkTheme.isDark)
			store.updateSpace(space.id, theme: lightTheme)

			try await withMainWindow(store: store) { controller, _, window in
				#expect(await eventually { window.trafficLightButtons.allSatisfy { $0.appearance?.name == .aqua } })

				let blankURL = try #require(URL(string: "about:blank"))
				let opened = try #require(controller.openTab(url: blankURL, select: true))
				let webView = opened.session.webView
				await webView.waitUntilLoaded()
				webView.setWindowOcclusionDetectionEnabled(false)
				try await webView.loadHTMLAndWait(
					"""
					<!doctype html><html><head>
					<meta name="color-scheme" content="light dark">
					<style>
					body { color: rgb(10, 10, 10); }
					@media (prefers-color-scheme: dark) { body { color: rgb(240, 240, 240); } }
					</style>
					</head><body>
					<script>
					window.__schemeChanges = [];
					window.__mq = window.matchMedia('(prefers-color-scheme: dark)');
					window.__mq.addEventListener('change', (e) => {
						window.__schemeChanges.push(e.matches);
					});
					</script></body></html>
					""",
					baseURL: #require(URL(string: "https://example.com/"))
				)

				// Light space theme with Dark system preference -> window inherits system appearance, website stays dark, traffic lights match space theme.
				#expect(window.appearance == nil)
				#expect(window.trafficLightButtons.allSatisfy { $0.appearance?.name == .aqua })
				#expect(webView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
				#expect(try await webView.js("window.matchMedia('(prefers-color-scheme: dark)').matches") as Bool? == true)
				#expect(try await webView.js("getComputedStyle(document.body).color") as String? == "rgb(240, 240, 240)")

				// Switching system preference to Light updates the live website while traffic lights keep the light space theme.
				NSApplication.shared.appearance = NSAppearance(named: .aqua)
				#expect(await eventually {
					(try? await webView.js("window.matchMedia('(prefers-color-scheme: dark)').matches")) as Bool? == false
				})
				#expect(try await webView.js("getComputedStyle(document.body).color") as String? == "rgb(10, 10, 10)")
				#expect(await eventually {
					(try? await webView.js("JSON.stringify(window.__schemeChanges)")) as String? == "[false]"
				})

				// Switching the space to a Dark theme updates traffic lights to dark while the website stays light.
				store.updateSpace(space.id, theme: darkTheme)
				#expect(await eventually { window.trafficLightButtons.allSatisfy { $0.appearance?.name == .darkAqua } })
				#expect(window.appearance == nil)
				#expect(webView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua)
				#expect(try await webView.js("window.matchMedia('(prefers-color-scheme: dark)').matches") as Bool? == false)
				#expect(try await webView.js("getComputedStyle(document.body).color") as String? == "rgb(10, 10, 10)")

				// Switching system preference back to Dark updates the live website again.
				NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
				#expect(await eventually {
					(try? await webView.js("window.matchMedia('(prefers-color-scheme: dark)').matches")) as Bool? == true
				})
				#expect(try await webView.js("getComputedStyle(document.body).color") as String? == "rgb(240, 240, 240)")
				#expect(await eventually {
					(try? await webView.js("JSON.stringify(window.__schemeChanges)")) as String? == "[false,true]"
				})

				// Extension sidebar panel and extension popup anchor also follow system appearance in a light space.
				store.updateSpace(space.id, theme: lightTheme)
				#expect(await eventually { window.trafficLightButtons.allSatisfy { $0.appearance?.name == .aqua } })
				#expect(controller.extensionSidebarPanel.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
				#expect(controller.sidebarController.extensionAnchorView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)

				// Peek web view opened in a light space also follows system appearance.
				controller.presentPeek(url: blankURL, profileID: space.profileID, sourceTabID: opened.tab.id)
				let peekWebView = try #require(controller.activeTargetWebView)
				#expect(peekWebView !== webView)
				#expect(peekWebView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)

				// Mosaic Lite uses its fixed appearance-based theme (ignoring the light Space theme) and keeps its web view on system appearance.
				let lite = MosaicLiteWindowController(store: store, initialURL: URL(string: "about:blank"), runtime: controller.pool.runtime)
				defer { lite.close() }
				#expect(lite.window?.appearance == nil)
				#expect(lite.window?.trafficLightButtons.allSatisfy { $0.appearance?.name == .darkAqua } == true)
				#expect(lite.webView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
				#expect(lite.backgroundView.gradientLayer.locations == [0, 0.75, 1])
				#expect(lite.backgroundView.grainLayer.opacity == 0)
			}
		}

		@Test func `Disabling window occlusion detection keeps an occluded MosaicWebView visible`() async throws {
			let runtime = MosaicEngineRuntime()
			let webView = MosaicWebView(
				frame: CGRect(x: 0, y: 0, width: 300, height: 200),
				configuration: runtime.makeConfiguration(profileID: UUID(), isPrivate: true)
			)
			defer { webView.closeImmediately() }

			let winA = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
			let winB = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
			defer { winA.orderOut(nil); winB.orderOut(nil) }

			hideTestWindow(winA)
			hideTestWindow(winB)
			#expect(await eventually { !winA.occlusionState.contains(.visible) && !winB.occlusionState.contains(.visible) })

			webView.setWindowOcclusionDetectionEnabled(false)
			winB.contentView = webView
			try await webView.loadHTMLAndWait("<!doctype html><html><body>video</body></html>", baseURL: #require(URL(string: "about:blank")))
			let whileDisabled: String? = try await webView.js("document.visibilityState")
			#expect(!winB.occlusionState.contains(.visible) && whileDisabled == "visible")

			webView.setWindowOcclusionDetectionEnabled(true)
			winA.contentView = webView
			#expect(!winA.occlusionState.contains(.visible))
			#expect(await eventually { (try? await webView.js("document.visibilityState")) as String? == "hidden" })
		}

		@Test func `Live WKWebView supports Picture-in-Picture toggling, state tracking, and repeated detach cycles`() async {
			let runtime = MosaicEngineRuntime()
			let config = runtime.makeConfiguration(profileID: UUID(), isPrivate: true)
			config.mediaTypesRequiringUserActionForPlayback = []
			let webView = MosaicWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 400), configuration: config)
			let session = WebTabSession(tabID: UUID(), profileID: UUID(), isPrivate: true, webView: webView, runtime: runtime, host: nil)
			defer { session.tearDown() }

			let win = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
			let host = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
			win.contentView = host
			host.addSubview(webView)
			hideTestWindow(win)
			defer { win.orderOut(nil) }

			let html = """
			<!doctype html><html><body style="margin:0">
			<canvas id="c" width="320" height="240"></canvas>
			<video id="v" width="640" height="360" controls autoplay></video>
			<script>
			const c = document.getElementById('c'), ctx = c.getContext('2d');
			let n = 0; setInterval(() => { ctx.fillStyle = (n++ % 2) ? '#222' : '#444'; ctx.fillRect(0,0,320,240); }, 100);
			const ac = new AudioContext(), osc = ac.createOscillator(), g = ac.createGain(), dst = ac.createMediaStreamDestination();
			g.gain.value = 0; osc.connect(g); g.connect(dst); osc.start();
			const stream = new MediaStream([...c.captureStream(10).getVideoTracks(), ...dst.stream.getAudioTracks()]);
			const v = document.getElementById('v'); v.srcObject = stream; v.play();
			</script></body></html>
			"""
			webView.loadHTMLString(html, baseURL: URL(string: "https://mosaic.local"))

			#expect(await eventually(timeout: .seconds(4)) { webView.isAudioPlaying && webView.canTogglePictureInPicture })
			#expect(!session.isPictureInPicture)

			for cycle in 1...2 {
				webView.togglePictureInPicture()
				webView.removeFromSuperview()
				#expect(await eventually { session.runtimeState.isPictureInPicture }, "Cycle \(cycle): PiP enter")
				#expect(webView.isPictureInPictureActive)

				host.addSubview(webView)
				webView.togglePictureInPicture()
				#expect(await eventually { !session.runtimeState.isPictureInPicture }, "Cycle \(cycle): PiP exit")
				#expect(!webView.isPictureInPictureActive)
			}

			webView.loadHTMLString("<html><body>empty</body></html>", baseURL: nil)
			#expect(await eventually { !webView.canTogglePictureInPicture })
		}

		@Test func `Live WKWebView text manipulation honors code and notranslate exclusions and reorders inline tags`() async throws {
			let runtime = MosaicEngineRuntime()
			let webView = runtime.makeWebView(profileID: UUID(), isPrivate: true)
			defer {
				webView.stopTextManipulation()
				runtime.closeWebView(webView)
			}

			let html = """
			<!doctype html><html lang="fr"><head><title>Bonjour le monde</title></head><body>
			  <p id="p1">Cliquez sur <a id="lnk" href="https://example.com" onclick="window.__clicked = true">ce lien</a> et <strong>ce texte</strong> maintenant.</p>
			  <pre><code id="code">let excludedCode = 42;</code></pre>
			  <span id="nt1" translate="no">ExcludedAttrToken</span>
			  <span id="nt2" class="notranslate">ExcludedClassToken</span>
			</body></html>
			"""
			try await webView.loadHTMLAndWait(html, baseURL: #require(URL(string: "https://example.com/fr")))

			var extractedItems: [MosaicTextManipulationItem] = []
			await webView.startTextManipulation(includeSubframes: true) { extractedItems.append(contentsOf: $0) }
			#expect(await eventually { extractedItems.contains { $0.tokens.contains { $0.content.contains("ce lien") } } })

			let visibleText = extractedItems.flatMap(\.tokens).filter { !$0.isExcluded }.map(\.content).joined(separator: "\n")
			#expect(visibleText.contains("Bonjour le monde") && visibleText.contains("ce lien") && visibleText.contains("ce texte"))
			#expect(!visibleText.contains("excludedCode") && !visibleText.contains("ExcludedAttrToken") && !visibleText.contains("ExcludedClassToken"))

			let paragraphItem = try #require(extractedItems.first { $0.tokens.contains { $0.content.contains("ce lien") } })
			let linkToken = try #require(paragraphItem.tokens.first { $0.content.contains("ce lien") })
			let boldToken = try #require(paragraphItem.tokens.first { $0.content.contains("ce texte") })

			var translated = AttributedString("Now ")
			var boldRun = AttributedString("this text"); boldRun[MosaicTokenIDAttribute.self] = boldToken.identifier
			var linkRun = AttributedString("this link"); linkRun[MosaicTokenIDAttribute.self] = linkToken.identifier
			translated += boldRun + AttributedString(" and ") + linkRun + AttributedString(".")

			let completion = MosaicTextManipulationItem(
				identifier: paragraphItem.identifier,
				tokens: TextManipulationCodec.decode(translated, original: paragraphItem),
				isSubframe: paragraphItem.isSubframe,
				isCrossSiteSubframe: paragraphItem.isCrossSiteSubframe
			)
			#expect(await webView.completeTextManipulation(items: [completion]).isEmpty)

			let paragraphText: String? = try await webView.js("document.getElementById('p1').textContent")
			#expect(paragraphText?.contains("this text") == true && paragraphText?.contains("this link") == true)
			#expect(try await webView.js("Boolean(document.querySelector('#p1 strong').compareDocumentPosition(document.querySelector('#p1 a')) & Node.DOCUMENT_POSITION_FOLLOWING)") as Bool? == true)
			#expect(try await webView.js("document.getElementById('lnk').getAttribute('href')") as String? == "https://example.com")
			#expect(try await webView.js("document.getElementById('lnk').onclick(); window.__clicked === true;") as Bool? == true)
			#expect(try await webView.js("document.getElementById('code').textContent") as String? == "let excludedCode = 42;")
			#expect(try await webView.js("document.getElementById('nt1').textContent") as String? == "ExcludedAttrToken")
			#expect(try await webView.js("document.getElementById('nt2').textContent") as String? == "ExcludedClassToken")
		}

		@Test func `PageTranslationController detects foreign page, translates DOM live, and updates html lang`() async throws {
			let source = Locale.Language(identifier: "fr")
			let target = Locale.Language(identifier: "en")
			guard await TranslationLanguages.availabilityStatus(from: source, to: target) == .installed else {
				try Test.cancel("fr->en on-device translation model is not installed")
			}

			let runtime = MosaicEngineRuntime()
			let webView = runtime.makeWebView(profileID: UUID(), isPrivate: true)
			defer {
				webView.translation.reset(clearSiteContinuation: true)
				runtime.closeWebView(webView)
			}

			let html = """
			<!doctype html><html lang="fr"><head><title>Bienvenue dans Mosaic</title></head><body>
			  <h1 id="heading">Bonjour le monde</h1>
			  <p id="body">Ceci est une page en français avec <a id="inline-link" href="https://example.fr/docs">un lien utile</a> pour vérifier la traduction.</p>
			  <button id="dup1">En savoir plus</button>
			  <button id="dup2">En savoir plus</button>
			  <pre><code id="snippet">const untouched = 123;</code></pre>
			</body></html>
			"""
			try await webView.loadHTMLAndWait(html, baseURL: #require(URL(string: "https://example.fr/article")))

			let controller = webView.translation
			controller.handleDidFinish()
			if !TranslationLanguages.isPreferredUserLanguage(source) {
				#expect(await eventually { controller.state != .none })
				guard case let .available(detectedSource, _) = controller.state else {
					Issue.record("Expected .available state, got \(controller.state)")
					return
				}
				#expect(detectedSource.translationGroupKey == "fr")
			}

			controller.translate(to: target)
			#expect(await eventually(timeout: .seconds(8)) {
				if case .translated = controller.state {
					return true
				}
				return false
			})
			guard case let .translated(translatedSource, translatedTarget) = controller.state else {
				Issue.record("Expected .translated state, got \(controller.state)")
				return
			}
			#expect(translatedSource.translationGroupKey == "fr" && translatedTarget.translationGroupKey == "en")

			let heading: String? = try await webView.js("document.getElementById('heading').textContent")
			let body: String? = try await webView.js("document.getElementById('body').textContent")
			let dup1: String? = try await webView.js("document.getElementById('dup1').textContent")
			let dup2: String? = try await webView.js("document.getElementById('dup2').textContent")
			#expect(heading != nil && heading != "Bonjour le monde")
			#expect(body != nil && body != "Ceci est une page en français avec un lien utile pour vérifier la traduction.")
			#expect(try await webView.js("document.getElementById('inline-link')?.getAttribute('href')") as String? == "https://example.fr/docs")
			#expect(dup1 != nil && dup1 != "En savoir plus" && dup1 == dup2)
			#expect(try await webView.js("document.getElementById('snippet').textContent") as String? == "const untouched = 123;")
			let htmlLang: String? = try await webView.js("document.documentElement.lang")
			#expect(htmlLang?.lowercased().hasPrefix("en") == true)
		}

		@Test func `Outline tab and folder drags render a translucent Space-themed pill`() throws {
			let store = BrowserStore()
			let spaceID = try #require(store.activeSpaceID)
			store.updateSpace(spaceID, theme: SpaceTheme(id: "slate", name: "Slate", tintHex: "#666789"))
			let folder = try #require(store.createFolder(name: "Docs", in: spaceID))
			let tabURL = try #require(URL(string: "https://example.com"))
			let tab = try #require(store.openTab(url: tabURL, kind: .pinned, in: spaceID, select: true))

			let sidebar = SidebarViewController(store: store, adblockManager: AdblockManager())
			let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 260, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
			window.isReleasedWhenClosed = false
			window.contentViewController = sidebar
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 260, height: 480)
			sidebar.view.layoutSubtreeIfNeeded()
			defer { window.close() }

			let page = try #require(sidebar.view.recursiveSubviews.compactMap { $0 as? SpacePageView }.first)
			page.reloadContent()
			page.layoutSubtreeIfNeeded()

			let outline = page.outlineView
			let tabRow = try #require((0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? SidebarNode)?.kind == .tab(tab.id) })
			let folderRow = try #require((0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? SidebarNode)?.kind == .folder(folder.id) })
			let tabCell = try #require(outline.view(atColumn: 0, row: tabRow, makeIfNecessary: true) as? SidebarTabCellView)
			let folderCell = try #require(outline.view(atColumn: 0, row: folderRow, makeIfNecessary: true) as? SidebarFolderCellView)

			for cell in [tabCell as HoverTableCellView, folderCell] {
				let cellLayer = try #require(cell.layer)
				let savedBg = cellLayer.backgroundColor
				let savedBorderColor = cellLayer.borderColor
				let savedBorder = cellLayer.borderWidth
				let savedShadowOpacity = cellLayer.shadowOpacity

				let comps = cell.draggingImageComponents
				#expect(comps.count == 1)
				let comp = try #require(comps.first)
				#expect(comp.frame == cell.bounds)
				let image = try #require(comp.contents as? NSImage)
				let rep = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
				// Rounded corners remain transparent; interior is translucent and Slate-tinted (blue > red).
				#expect(rep.colorAt(x: 0, y: 0)?.alphaComponent == 0)
				let fill = try #require(rep.colorAt(x: rep.pixelsWide - 20, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
				#expect(fill.alphaComponent > 0.6 && fill.alphaComponent < 0.9)
				#expect(fill.blueComponent > fill.redComponent + 0.05)

				#expect(cellLayer.backgroundColor == savedBg)
				#expect(cellLayer.borderColor == savedBorderColor)
				#expect(cellLayer.borderWidth == savedBorder)
				#expect(cellLayer.shadowOpacity == savedShadowOpacity)
			}
		}

		@Test func `sanitizedForCopying strips WebPrivacy tracking parameters and preserves non-HTTP URLs`() async throws {
			let tracked = try #require(URL(string: "https://example.com/article?fbclid=IwAR123&gclid=Cj0KCQ&mc_eid=999&utm_source=news&keep=1"))
			#expect(tracked.sanitizedForCopying.absoluteString == "https://example.com/article?utm_source=news&keep=1")

			let ig = try #require(URL(string: "https://www.instagram.com/p/ABC123/?igshid=xyz&igsh=abc"))
			#expect(ig.sanitizedForCopying.absoluteString == "https://www.instagram.com/p/ABC123/")

			let xPost = try #require(URL(string: "https://x.com/user/status/123456?s=20&t=abcdef&cn=foo&a=bar"))
			#expect(xPost.sanitizedForCopying.absoluteString == "https://x.com/user/status/123456?s=20")

			let custom = try #require(URL(string: "chrome-extension://abcdefghijklmnopabcdefghijklmnop/page.html?fbclid=123"))
			#expect(custom.sanitizedForCopying == custom)

			// BrowserWindowController.copyURL copies sanitized URLs and only attaches Toast share URLs for HTTP(S).
			try await withMainWindow(store: BrowserStore.makePrivate()) { controller, _, _ in
				controller.copyURL(tracked, toast: "Copied Current URL")
				#expect(NSPasteboard.general.string(forType: .string) == "https://example.com/article?utm_source=news&keep=1")
				#expect(controller.toastView?.shareURL?.absoluteString == "https://example.com/article?utm_source=news&keep=1")

				controller.copyURL(custom, toast: "Copied Current URL")
				#expect(NSPasteboard.general.string(forType: .string) == custom.absoluteString)
				#expect(controller.toastView?.shareURL == nil)
			}
		}

		@Test func `Handoff NSUserActivity disables Spotlight search and public indexing`() async throws {
			let store = BrowserStore()
			try await withMainWindow(store: store) { controller, _, window in
				let tab = try #require(store.openTab(url: URL(string: "https://example.com/handoff")!, title: "Handoff Page", select: true))
				_ = controller.ensureTabSession(for: tab, restoreFromDisk: false)
				#expect(await eventually { window.userActivity?.webpageURL?.absoluteString == "https://example.com/handoff" })
				let activity = try #require(window.userActivity)
				#expect(activity.isEligibleForHandoff)
				#expect(!activity.isEligibleForSearch)
				#expect(!activity.isEligibleForPublicIndexing)
			}
		}

		@Test func `Find respects repeated commands and ignores results after dismissal or navigation`() async throws {
			try await withMainWindow(store: .makePrivate()) { controller, _, window in
				let tab = try #require(controller.openTab(url: URL(string: "about:blank")!))
				let view = tab.session.webView
				await tab.session.waitUntilReady()
				view.loadHTMLString("<p>one one one</p>", baseURL: nil)
				await view.waitUntilLoaded()
				controller.handlePageAction(.findInPage, sender: nil)
				let bar = controller.pageOverlay.findBar
				let editor = try #require(window.firstResponder as? NSTextView)
				let status = try #require(bar.recursiveSubviews.compactMap { $0 as? NSTextField }.first { !$0.isEditable })

				editor.insertText("one", replacementRange: editor.selectedRange())
				controller.handlePageAction(.findNext, sender: nil)
				controller.handlePageAction(.findNext, sender: nil)
				#expect(await eventually { (try? await view.js("getSelection().anchorOffset") as Int?) == 8 })
				controller.handlePageAction(.findPrevious, sender: nil)
				#expect(await eventually { (try? await view.js("getSelection().anchorOffset") as Int?) == 4 })

				editor.selectAll(nil)
				editor.insertText("missing", replacementRange: editor.selectedRange())
				bar.dismiss()
				await view.waitForNextPresentationUpdate()
				#expect(status.isHidden && !bar.isVisible)
				bar.present()
				#expect(await eventually { !status.isHidden })
				view.loadHTMLString("<p>another document</p>", baseURL: nil)
				await view.waitUntilLoaded()
				#expect(status.isHidden && bar.hasActiveSearch)
				bar.present()
				#expect(await eventually { !status.isHidden })
				editor.deleteBackward(nil)
				#expect(!controller.validatePageAction(.findNext))

				view.pageError = .http(500, url: URL(string: "https://example.com/")!, isProvisional: false)
				#expect(!controller.validatePageAction(.findNext))
				#expect(await eventually { !bar.isVisible })
				#expect((window.firstResponder as? NSView)?.isDescendant(of: view) != true)
				#expect(!controller.validatePageAction(.findInPage))
				bar.present()
				#expect(!bar.isVisible)

				// Setting pageError while webView itself holds focus also resigns focus behind the error overlay.
				view.pageError = nil
				#expect(await eventually { !controller.pageOverlay.isShowingError })
				#expect(window.focus(view))
				#expect((window.firstResponder as? NSView)?.isDescendant(of: view) == true)
				view.pageError = .http(500, url: URL(string: "https://example.com/")!, isProvisional: false)
				#expect(await eventually { controller.pageOverlay.isShowingError && (window.firstResponder as? NSView)?.isDescendant(of: view) != true })
			}
		}

		@Test func `Find state is isolated per tab through switching, background changes, suspension, and Peek`() async throws {
			let store = BrowserStore.makePrivate()
			try await withMainWindow(store: store) { controller, pool, window in
				let url = URL(string: "about:blank")!
				let first = try #require(controller.openTab(url: url))
				await first.session.waitUntilReady()
				let view1 = first.session.webView
				view1.loadHTMLString("<p>one one one</p>", baseURL: nil)
				await view1.waitUntilLoaded()

				let second = try #require(controller.openTab(url: url))
				await second.session.waitUntilReady()
				let view2 = second.session.webView
				view2.loadHTMLString("<p>two TWO</p>", baseURL: nil)
				await view2.waitUntilLoaded()

				let bar = controller.pageOverlay.findBar
				let input = try #require(bar.recursiveSubviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
				let status = try #require(bar.recursiveSubviews.compactMap { $0 as? NSTextField }.first { !$0.isEditable })
				let caseButton = try #require(bar.recursiveSubviews.compactMap { $0 as? NSButton }.first { $0.title == "Aa" })

				// Search on Tab 1 and move to the second match.
				controller.focusTabForDialog(first.tab.id)
				controller.handlePageAction(.findInPage, sender: nil)
				let editor1 = try #require(window.firstResponder as? NSTextView)
				editor1.insertText("one", replacementRange: editor1.selectedRange())
				controller.handlePageAction(.findNext, sender: nil)
				#expect(await eventually { (try? await view1.js("getSelection().anchorOffset") as Int?) == 4 })

				// Switching to Tab 2 hides the Find bar and does not carry over Tab 1's query.
				controller.focusTabForDialog(second.tab.id)
				#expect(!bar.isVisible && !bar.hasActiveSearch && !controller.validatePageAction(.findNext))
				#expect(input.stringValue.isEmpty)

				// Tab 2 maintains an independent query and case-sensitivity toggle.
				controller.handlePageAction(.findInPage, sender: nil)
				#expect(input.stringValue.isEmpty)
				let editor2 = try #require(window.firstResponder as? NSTextView)
				editor2.insertText("TWO", replacementRange: editor2.selectedRange())
				caseButton.sendAction(caseButton.action, to: caseButton.target)
				#expect(await eventually { (try? await view2.js("getSelection().anchorOffset") as Int?) == 4 })
				#expect(view2.find.isCaseSensitive && !view1.find.isCaseSensitive)

				// Switching back to Tab 1 restores Tab 1's Find bar, query, case mode, and active match without jumping.
				controller.focusTabForDialog(first.tab.id)
				#expect(bar.isVisible && bar.hasActiveSearch && input.stringValue == "one" && status.isHidden)
				#expect(try await view1.js("getSelection().anchorOffset") as Int? == 4)
				controller.handlePageAction(.findNext, sender: nil)
				#expect(await eventually { (try? await view1.js("getSelection().anchorOffset") as Int?) == 8 })

				// No-match status is tracked per tab and clears when a background tab navigates.
				controller.focusTabForDialog(second.tab.id)
				#expect(bar.isVisible && input.stringValue == "TWO")
				controller.handlePageAction(.findInPage, sender: nil)
				let editor2Again = try #require(window.firstResponder as? NSTextView)
				editor2Again.insertText("missing", replacementRange: editor2Again.selectedRange())
				#expect(await eventually { !status.isHidden })

				controller.focusTabForDialog(first.tab.id)
				#expect(bar.isVisible && input.stringValue == "one" && status.isHidden)

				controller.focusTabForDialog(second.tab.id)
				#expect(bar.isVisible && input.stringValue == "missing" && !status.isHidden)

				controller.focusTabForDialog(first.tab.id)
				view2.loadHTMLString("<p>fresh document</p>", baseURL: nil)
				await view2.waitUntilLoaded()
				controller.focusTabForDialog(second.tab.id)
				#expect(bar.isVisible && input.stringValue == "missing" && status.isHidden)

				// Background page error clears the background tab's Find session.
				controller.focusTabForDialog(first.tab.id)
				view2.pageError = .http(500, url: URL(string: "https://example.com/")!, isProvisional: false)
				controller.focusTabForDialog(second.tab.id)
				#expect(!bar.isVisible)
				#expect((window.firstResponder as? NSView)?.isDescendant(of: view2) != true)
				view2.pageError = nil
				#expect(!bar.isVisible)

				// Returning to a suspended tab restores its Find bar and queues find commands until resumed.
				try #require(await pool.suspendTab(first.tab.id))
				controller.focusTabForDialog(first.tab.id)
				#expect(bar.isVisible && input.stringValue == "one")
				controller.handlePageAction(.findPrevious, sender: nil)
				#expect(await eventually { view1.isInteractivePage && view1.window != nil })
				#expect(await eventually { (try? await view1.js("getSelection().anchorOffset") as Int?) == 4 })

				// Peek maintains its own isolated Find bar independent of the underlying tab.
				controller.presentPeek(url: url, profileID: first.tab.profileID)
				controller.handlePageAction(.findInPage, sender: nil)
				let peekBar = controller.activePageOverlay.findBar
				#expect(peekBar !== bar && peekBar.isVisible && !peekBar.hasActiveSearch)
				controller.cancelOperation(nil)
				#expect(!peekBar.isVisible && bar.hasActiveSearch && controller.hasOpenPeek(for: first.tab.id))
			}
		}

		@Test func `Switching tabs restores keyboard focus to the displayed web view while preserving overlay and sidebar focus`() async throws {
			let store = BrowserStore()
			try await withMainWindow(store: store) { controller, _, window in
				@MainActor func isFirstResponderInside(_ view: NSView) -> Bool {
					guard let responder = window.firstResponder as? NSView else { return false }
					return responder === view || responder.isDescendant(of: view)
				}

				let tabA = try #require(controller.openTab(url: URL(string: "about:blank")!, select: true)).tab
				let webViewA = try #require(controller.pool.webView(for: tabA.id))
				#expect(await eventually { isFirstResponderInside(webViewA) })

				let tabB = try #require(controller.openTab(url: URL(string: "about:blank")!, select: true)).tab
				let webViewB = try #require(controller.pool.webView(for: tabB.id))
				#expect(await eventually { isFirstResponderInside(webViewB) })

				// Selecting Tab A via sidebar outlineView restores focus to Tab A's web view.
				let page = try #require(controller.sidebarController.view.recursiveSubviews.compactMap { $0 as? SpacePageView }.first)
				page.reloadOutline(animated: false)
				let rowA = try #require((0..<page.outlineView.numberOfRows).first {
					(page.outlineView.item(atRow: $0) as? SidebarNode)?.kind == .tab(tabA.id)
				})
				page.outlineView.selectRowIndexes(IndexSet(integer: rowA), byExtendingSelection: false)
				#expect(await eventually { isFirstResponderInside(webViewA) })

				// Non-editing sidebar controls (e.g. an icon button focused by AppKit's key-view loop) don't block tab focus restoration.
				let sidebarButton = try #require(controller.sidebarController.view.recursiveSubviews.compactMap { $0 as? HoverIconButton }.first { !$0.isHidden && $0.isEnabled })
				#expect(window.focus(sidebarButton))
				#expect(window.firstResponder === sidebarButton)
				store.selectTab(tabB.id)
				#expect(await eventually { webViewB.superview === controller.webHost && isFirstResponderInside(webViewB) })
				store.selectTab(tabA.id)
				#expect(await eventually { webViewA.superview === controller.webHost && isFirstResponderInside(webViewA) })

				// Switching away from a tab with an open Find bar hides it and focuses the new tab's web view;
				// switching back restores the Find bar while keeping focus on the web view.
				let findBar = controller.pageOverlay.findBar
				controller.handlePageAction(.findInPage, sender: nil)
				#expect(findBar.isVisible && isFirstResponderInside(findBar))
				store.selectTab(tabB.id)
				#expect(await eventually { webViewB.superview === controller.webHost })
				#expect(!findBar.isVisible && isFirstResponderInside(webViewB))
				store.selectTab(tabA.id)
				#expect(await eventually { webViewA.superview === controller.webHost })
				#expect(findBar.isVisible && isFirstResponderInside(webViewA))
				findBar.dismiss()
				#expect(!findBar.isVisible && isFirstResponderInside(webViewA))

				// Dismissing a focused Find bar synchronously (as under Reduce Motion) still restores focus to the web view,
				// while transient sidebar dismissal preserves Find bar focus.
				controller.handlePageAction(.findInPage, sender: nil)
				#expect(findBar.isVisible && isFirstResponderInside(findBar))
				controller.transientSidebarUIDidDismiss()
				#expect(isFirstResponderInside(findBar))
				findBar.dismiss(animated: false)
				#expect(!findBar.isVisible && isFirstResponderInside(webViewA))

				// Command palette keeps keyboard focus across background tab switches.
				controller.presentCommandPalette(mode: .openLocation)
				#expect(controller.isCommandPaletteVisible)
				let paletteResponder = window.firstResponder
				store.selectTab(tabA.id)
				#expect(await eventually { webViewA.superview === controller.webHost })
				#expect(window.firstResponder === paletteResponder)
				controller.dismissCommandPalette(restoreFocus: false)

				// Inline space rename keeps keyboard focus across tab switches and restores web focus when dismissed.
				page.beginRenamingSpace()
				#expect(page.isRenamingSpace && isFirstResponderInside(controller.sidebarController.view))
				store.selectTab(tabB.id)
				#expect(await eventually { webViewB.superview === controller.webHost })
				#expect(isFirstResponderInside(controller.sidebarController.view))
				page.endSpaceRename(commit: false)
				#expect(isFirstResponderInside(webViewB))

				// Switching back to a tab with an open Peek focuses the Peek web view, not the background tab.
				store.selectTab(tabA.id)
				#expect(await eventually { webViewA.superview === controller.webHost && isFirstResponderInside(webViewA) })
				controller.presentPeek(url: URL(string: "about:blank")!, profileID: tabA.profileID, sourceTabID: tabA.id)
				let peekWebView = try #require(controller.activeTargetWebView)
				#expect(peekWebView !== webViewA)
				#expect(await eventually { isFirstResponderInside(peekWebView) })
				store.selectTab(tabB.id)
				#expect(await eventually { isFirstResponderInside(webViewB) })
				store.selectTab(tabA.id)
				#expect(await eventually { isFirstResponderInside(peekWebView) })
				#expect(!isFirstResponderInside(webViewA))

				// Returning to a tab with a parked Peek while an overlay or inline rename has focus preserves that focus.
				store.selectTab(tabB.id)
				#expect(await eventually { isFirstResponderInside(webViewB) })
				page.beginRenamingSpace()
				#expect(page.isRenamingSpace && isFirstResponderInside(controller.sidebarController.view))
				store.selectTab(tabA.id)
				#expect(await eventually { webViewA.superview === controller.webHost && controller.activeTargetWebView === peekWebView })
				#expect(isFirstResponderInside(controller.sidebarController.view))
				page.endSpaceRename(commit: false)
				#expect(isFirstResponderInside(peekWebView))
			}
		}

		@Test func `Navigation timing collection script extracts live metrics in isolated defaultClient world`() async throws {
			let server = try await LoopbackHTTPServer.start { req in
				if req.path == "/app.js" {
					return LoopbackHTTPServer.response(contentType: "application/javascript", body: "window.__loaded = true;")
				}
				return LoopbackHTTPServer.response(
					body: "<!doctype html><html><head><script src='/app.js'></script></head><body><p>Timing test</p></body></html>"
				)
			}
			defer { server.stop() }

			let runtime = MosaicEngineRuntime()
			let webView = runtime.makeWebView(profileID: UUID(), isPrivate: true)
			defer { webView.closeImmediately() }

			webView.load(URLRequest(url: server.url("/")))
			await webView.waitUntilSettled()

			let raw = try await webView.evaluateJavaScript(PerformanceNavigationTiming.collectionScript, in: nil, contentWorld: .defaultClient)
			let parsed = try #require(PerformanceNavigationTiming.parseFields(raw))
			let line = PerformanceMonitor.formatLine("nav.timing", fields: parsed)
			#expect(line.contains("ttfb_ms="))
			#expect(line.contains("dom_interactive_ms="))
			#expect(line.contains("type=navigate"))
			#expect(line.contains("resources=") && !line.contains("resources=0"))
			#expect(line.contains("decoded_kb="))
		}
	}
}
