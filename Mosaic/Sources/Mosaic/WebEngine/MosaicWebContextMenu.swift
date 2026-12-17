import AppKit
import WebKit
import WebKitSPI
import Foundation

@MainActor
extension NSMenuItem {
	var isWritingToolsItem: Bool {
		let id = identifier?.rawValue ?? ""
		if ["WKMenuItemIdentifierProofread", "WKMenuItemIdentifierRewrite", "WKMenuItemIdentifierSummarize"].contains(id)
			|| id.localizedCaseInsensitiveContains("WritingTools")
			|| title == "Writing Tools"
		{
			return true
		}
		return action.map { NSStringFromSelector($0).localizedCaseInsensitiveContains("WritingTools") } == true
	}

	func titled(_ newTitle: String) -> NSMenuItem {
		title = newTitle
		return self
	}

	func makeInvoker() -> (() -> Void)? {
		guard let action else { return nil }
		let capturedTarget: AnyObject? = target
		return { NSApplication.shared.sendAction(action, to: capturedTarget ?? self.target, from: self) }
	}
}

@MainActor
extension NSMenu {
	func setSections(_ sections: [[NSMenuItem?]]) {
		var result: [NSMenuItem] = []
		for section in sections {
			let items = section.compactMap(\.self)
			guard !items.isEmpty else { continue }
			if !result.isEmpty {
				result.append(.separator())
			}
			result.append(contentsOf: items)
		}
		replaceItems(result)
	}

	func replaceItems(_ newItems: [NSMenuItem]) {
		removeAllItems()
		autoenablesItems = false
		var lastWasSeparator = true
		for item in newItems {
			if item.isSeparatorItem, lastWasSeparator {
				continue
			}
			lastWasSeparator = item.isSeparatorItem
			addItem(item)
		}
		while let last = items.last, last.isSeparatorItem {
			removeItem(last)
		}
	}

	func removeWritingToolsItems() {
		guard items.contains(where: \.isWritingToolsItem) else { return }
		replaceItems(items.filter { !$0.isWritingToolsItem })
	}
}

/// Bag of WebKit-proposed menu items where taking an item consumes it, leaving only unrecognized
/// dynamic items (such as QR code actions or future OS features) in `remaining`.
@MainActor
private struct ProposedMenu {
	private(set) var remaining: [NSMenuItem]

	init(_ items: [NSMenuItem]) {
		remaining = items.filter { !$0.isSeparatorItem }
	}

	func contains(_ wkID: String) -> Bool {
		remaining.contains { $0.identifier?.rawValue == "WKMenuItemIdentifier\(wkID)" }
	}

	func contains(tag: Int) -> Bool {
		remaining.contains { $0.tag == tag }
	}

	mutating func take(_ wkID: String) -> NSMenuItem? {
		takeFirst { $0.identifier?.rawValue == "WKMenuItemIdentifier\(wkID)" }
	}

	mutating func take(tag: Int) -> NSMenuItem? {
		takeFirst { $0.tag == tag }
	}

	mutating func takeFirst(where predicate: (NSMenuItem) -> Bool) -> NSMenuItem? {
		guard let index = remaining.firstIndex(where: predicate) else { return nil }
		return remaining.remove(at: index)
	}

	mutating func takeAll(where predicate: (NSMenuItem) -> Bool) -> [NSMenuItem] {
		let matched = remaining.filter(predicate)
		remaining.removeAll(where: predicate)
		return matched
	}

	mutating func drop(_ wkIDs: String...) {
		let full = Set(wkIDs.map { "WKMenuItemIdentifier\($0)" })
		remaining.removeAll { full.contains($0.identifier?.rawValue ?? "") }
	}
}

extension MosaicWebViewDelegate {
	@objc(_webView:getContextMenuFromProposedMenu:forElement:userInfo:completionHandler:)
	func _webView(
		_: WKWebView,
		getContextMenuFromProposedMenu proposedMenu: NSMenu,
		forElement element: _WKContextMenuElementInfo?,
		userInfo _: Any?,
		completionHandler: @escaping (NSMenu?) -> Void
	) {
		MosaicTrackWebExtensionMenuContext(nil)
		customizeContextMenu(proposedMenu, hit: element?.hitTestResult)
		completionHandler(contextMenuWillPresent?(proposedMenu) == false ? nil : proposedMenu)
	}

	@objc(_webView:contextMenuDidCreateDownload:)
	func _webView(_: WKWebView, contextMenuDidCreateDownload download: WKDownload) {
		let promptSaveAs = pendingContextMenuSaveAsUntil.map { ContinuousClock.now <= $0 } ?? false
		pendingContextMenuSaveAsUntil = nil
		downloadManager.attach(download, fromTabID: ownerTabID, isPrivate: isPrivate, promptForDestination: promptSaveAs, hostWindow: hostWindow())
	}

	private func customizeContextMenu(_ menu: NSMenu, hit: _WKHitTestResult?) {
		let original = menu.items.filter { !$0.isWritingToolsItem }
		var proposed = ProposedMenu(original)

		let extensionItems = proposed.takeAll(where: \.isWebExtensionItem)
		for item in extensionItems {
			let icon = item.image ?? resolveExtensionIcon(for: item) ?? NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: item.title)
			item.setVisibleImage(icon, size: NSSize(width: 16, height: 16))
		}

		let nativeInspect = proposed.take("InspectElement")?.titled("Inspect")
		let inspectItem = nativeInspect ?? .makeAction("Inspect", symbol: "safari") { [weak webView] in webView?.inspectElements() }
		let linkURL = hit?.absoluteLinkURL
		let imageURL = hit?.absoluteImageURL
		let mediaURL = hit?.absoluteMediaURL

		if hit?.isContentEditable == true {
			menu.replaceItems(makeEditableItems(original: original, linkURL: linkURL, hit: hit, extensionItems: extensionItems, inspectItem: nativeInspect))
			return
		}

		// Video / Audio
		if mediaURL != nil || proposed.contains(tag: 81) || proposed.contains("ShowHideMediaControls") {
			let isVideo = proposed.contains("ToggleFullScreen") || proposed.contains("TogglePictureInPicture") || proposed.contains("ToggleVideoViewer")
			proposed.drop("ToggleVideoViewer")
			let pipItem = proposed.take("TogglePictureInPicture")
			if pipItem?.title == "Enter Picture in Picture" {
				pipItem?.title = "Picture in Picture"
			}

			var sections: [[NSMenuItem?]] = linkURL.map { [takeLinkItems(for: $0, from: &proposed)] } ?? []
			let playback = [proposed.take(tag: 81), proposed.take("ToggleFullScreen"), pipItem]
			let controls = [proposed.take(tag: 82), proposed.take(tag: 79), proposed.take("ShowHideMediaControls")]
			let mediaActions = makeMediaActionItems(for: mediaURL, isVideo: isVideo, from: &proposed)
			let shareItem = proposed.take("ShareMenu")
				?? (mediaURL?.isHTTPOrHTTPS == true ? mediaURL : webView.url).flatMap { $0.isHTTPOrHTTPS ? NSMenuItem.makeShareItem(for: [$0]) : nil }
			let statsItem = proposed.take("ShowHideMediaStats")

			sections += [playback, controls, mediaActions, proposed.remaining, [shareItem], extensionItems, [statsItem, inspectItem]]
			menu.setSections(sections)
			return
		}

		// Link / Image / Linked Image
		if linkURL != nil || imageURL != nil {
			var sections: [[NSMenuItem?]] = linkURL.map { [takeLinkItems(for: $0, from: &proposed)] } ?? []
			if let imageURL {
				sections.append(makeImageItems(for: imageURL, from: &proposed))
			}
			let shareItem: NSMenuItem?
			if imageURL == nil, let linkURL, linkURL.isHTTPOrHTTPS {
				proposed.drop("ShareMenu")
				shareItem = .makeShareItem(for: [linkURL])
			} else {
				shareItem = proposed.take("ShareMenu")
			}
			sections += [proposed.remaining, [shareItem], extensionItems, [inspectItem]]
			menu.setSections(sections)
			return
		}

		// Selected Text
		if proposed.contains("SearchWeb") || proposed.contains("Copy") || proposed.contains("LookUp") || proposed.contains("Translate") {
			menu.setSections([
				[proposed.take("LookUp"), proposed.take("Translate")],
				[
					makeSearchItem(frame: hit?.frameInfo, native: proposed.take("SearchWeb")),
					proposed.take("Copy"),
					proposed.take("CopyLinkWithHighlight")?.titled("Copy Link to Highlight"),
					makePrintItem(),
				],
				extensionItems,
				[inspectItem],
				[proposed.take("SpeechMenu")],
			])
			return
		}

		// Blank Page
		let exitFullScreen = proposed.take("ToggleFullScreen")
		let isStopping = webView.isLoading || proposed.take(tag: 11) != nil
		proposed.drop("GoBack", "GoForward", "Reload")
		let openFrame = makeOpenFrameItem(hit: hit, native: proposed.take("OpenFrameInNewWindow"))
		let translatePage = makeTranslatePageItem()
		let animationItem = proposed.take("PauseAllAnimations") ?? proposed.take("PlayAllAnimations")

		menu.setSections([
			[exitFullScreen],
			[
				.makeAction("Back", symbol: "chevron.backward", enabled: webView.canGoBack) { [weak webView] in webView?.goBack() },
				.makeAction("Forward", symbol: "chevron.forward", enabled: webView.canGoForward) { [weak webView] in webView?.goForward() },
				isStopping
					? .makeAction("Stop", symbol: "xmark") { [weak webView] in webView?.stopLoading() }
					: .makeAction("Reload", symbol: "arrow.clockwise") { [weak webView] in webView?.reload() },
			],
			[openFrame],
			[translatePage],
			[
				.makeAction("Save As…", symbol: "square.and.arrow.down") { [weak self] in self?.webView.savePageAs(in: self?.hostWindow()) },
				makePrintItem(),
			],
			[animationItem],
			proposed.remaining,
			extensionItems,
			[
				.makeAction("View Page Source", symbol: "chevron.left.forwardslash.chevron.right") { [weak webView] in webView?.showPageSource() },
				inspectItem,
			],
		])
	}

	// MARK: - Section Builders

	private func makeEditableItems(
		original: [NSMenuItem], linkURL: URL?, hit: _WKHitTestResult?, extensionItems: [NSMenuItem], inspectItem: NSMenuItem?
	) -> [NSMenuItem] {
		let linkIDs: Set = [
			"WKMenuItemIdentifierOpenLink", "WKMenuItemIdentifierOpenLinkInNewWindow",
			"WKMenuItemIdentifierDownloadLinkedFile", "WKMenuItemIdentifierCopyLink",
		]
		let nativeDownload = original.first { $0.identifier?.rawValue == "WKMenuItemIdentifierDownloadLinkedFile" }
		var items: [NSMenuItem] = []
		var replacedLink = false
		for item in original where !item.isWebExtensionItem && item !== inspectItem {
			let id = item.identifier?.rawValue ?? ""
			if let linkURL, linkIDs.contains(id) {
				if !replacedLink {
					replacedLink = true
					items.append(contentsOf: makeLinkItems(for: linkURL, download: nativeDownload))
				}
				continue
			}
			items.append(id == "WKMenuItemIdentifierSearchWeb" ? makeSearchItem(frame: hit?.frameInfo, native: item) : item)
		}
		if !extensionItems.isEmpty {
			items.append(contentsOf: [.separator()] + extensionItems)
		}
		if let inspectItem {
			items.append(contentsOf: [.separator(), inspectItem])
		}
		return items
	}

	private func takeLinkItems(for url: URL, from proposed: inout ProposedMenu) -> [NSMenuItem] {
		let download = proposed.take("DownloadLinkedFile")
		proposed.drop("OpenLink", "OpenLinkInNewWindow", "CopyLink")
		return makeLinkItems(for: url, download: download)
	}

	private func makeLinkItems(for url: URL, download: NSMenuItem?) -> [NSMenuItem] {
		if ExternalAppOpener.isExternalAppURL(url) {
			let openItem: NSMenuItem? = externalAppOpener.resolveAppName(url).map { appName in
				.makeAction("Open in \(appName)", symbol: "arrow.up.forward.app") { [weak self] in self?.externalAppOpener.open(url) }
			}
			let copyItem = copyAddressAction("Copy Link Address", url: url, toast: "Copied Link")
			return openItem.map { [$0, .separator(), copyItem] } ?? [copyItem]
		}
		let openItems: [NSMenuItem] = [
			onOpenURLInNewTab != nil
				? .makeAction("Open Link in New Tab", symbol: "plus.square.on.square") { [weak self] in self?.openURLInNewTab(url) }
				: nil,
			.makeAction("Open Link in Mosaic Lite", symbol: "macwindow.badge.plus") { [weak self] in self?.runtime.onOpenInMosaicLite?(url) },
			.makeAction("Open Link in Incognito Window", symbol: "eye.slash") { [weak self] in self?.runtime.onOpenInIncognitoWindow?(url) },
		].compactMap(\.self)
		return openItems + [
			.separator(),
			saveAction("Save Link As…", url: url, native: download),
			copyAddressAction("Copy Link Address", url: url, sanitize: true, toast: "Copied Link"),
		]
	}

	private func makeImageItems(for url: URL, from proposed: inout ProposedMenu) -> [NSMenuItem?] {
		let removeBG = proposed.takeFirst {
			($0.identifier?.rawValue ?? "").localizedCaseInsensitiveContains("RemoveBackground")
				|| $0.title.localizedCaseInsensitiveContains("Remove Background")
		}
		return [
			openAction("Open Image in New Tab", url: url, blobFallback: proposed.take("OpenImageInNewWindow")),
			saveAction("Save Image As…", url: url, native: proposed.take("DownloadImage")),
			proposed.take("CopyImage"),
			proposed.take("CopySubject"),
			removeBG,
			copyAddressAction("Copy Image Address", url: url, toast: "Copied Image Address"),
			proposed.take("RevealImage"),
			proposed.take("PauseAnimation") ?? proposed.take("PlayAnimation"),
		]
	}

	private func makeMediaActionItems(for mediaURL: URL?, isVideo: Bool, from proposed: inout ProposedMenu) -> [NSMenuItem?] {
		let label = isVideo ? "Video" : "Audio"
		let isBlob = mediaURL?.scheme?.lowercased() == "blob"
		let nativeOpen = proposed.take("OpenMediaInNewWindow")
		let nativeDownload = proposed.take("DownloadMedia")
		let nativeCopy = proposed.take("CopyMediaLink")
		return [
			openAction("Open \(label) in New Tab", url: mediaURL, enabled: mediaURL != nil && (!isBlob || nativeOpen != nil), blobFallback: nativeOpen),
			saveAction("Save \(label) As…", url: mediaURL, enabled: nativeDownload != nil || (mediaURL != nil && !isBlob), native: nativeDownload),
			copyAddressAction("Copy \(label) Address", url: mediaURL, enabled: mediaURL != nil && (!isBlob || nativeCopy != nil), toast: "Copied \(label) Address"),
		]
	}

	private func makeOpenFrameItem(hit: _WKHitTestResult?, native: NSMenuItem?) -> NSMenuItem? {
		guard onOpenURLInNewTab != nil, hit?.frameInfo?.isMainFrame == false || native != nil else { return nil }
		let frameURL = hit?.frameInfo?.request.url
		let isNavigable = frameURL?.isHTTPOrHTTPS == true
		let invokeNative = native?.makeInvoker()
		guard isNavigable || invokeNative != nil else { return nil }
		return .makeAction("Open Frame in New Tab", symbol: "plus.square.on.square") { [weak self] in
			if isNavigable, let frameURL {
				self?.openURLInNewTab(frameURL)
			} else {
				invokeNative?()
			}
		}
	}

	private func makeSearchItem(frame: WKFrameInfo?, native: NSMenuItem?) -> NSMenuItem {
		let engine = store?.searchEngine(for: profileID) ?? .google
		let fallback = native?.makeInvoker()
		return .makeAction("Search with \(engine.name)", symbol: "magnifyingglass") { [weak self] in
			self?.searchSelection(in: frame, engine: engine, fallback: fallback)
		}
	}

	private func makePrintItem() -> NSMenuItem {
		.makeAction("Print…", symbol: "printer") { [weak self] in self?.webView.printPage(in: self?.hostWindow()) }
	}

	private func makeTranslatePageItem() -> NSMenuItem? {
		guard webView.url?.isHTTPOrHTTPS == true, webView.pageError == nil,
		      let title = webView.translation.state.contextMenuTitle else { return nil }
		return .makeAction(title, symbol: "translate") { [weak webView] in
			webView?.translation.toggleFromMenu()
		}
	}

	// MARK: - Actions

	private func openAction(_ title: String, url: URL?, enabled: Bool = true, blobFallback: NSMenuItem?) -> NSMenuItem? {
		guard onOpenURLInNewTab != nil else { return nil }
		let invokeNative = blobFallback?.makeInvoker()
		return .makeAction(title, symbol: "plus.square.on.square", enabled: enabled) { [weak self] in
			guard let url else { return }
			if url.scheme?.lowercased() == "blob", let invokeNative {
				invokeNative()
			} else {
				self?.openURLInNewTab(url)
			}
		}
	}

	private func saveAction(_ title: String, url: URL?, enabled: Bool = true, native: NSMenuItem?) -> NSMenuItem {
		let invokeNative = native?.makeInvoker()
		return .makeAction(title, symbol: "square.and.arrow.down", enabled: enabled) { [weak self] in
			guard let self else { return }
			if let invokeNative {
				self.pendingContextMenuSaveAsUntil = ContinuousClock.now + .seconds(5)
				invokeNative()
			} else if let url {
				Task { @MainActor [weak self] in
					guard let self else { return }
					let download = await self.webView.startDownload(using: URLRequest(url: url))
					self.downloadManager.attach(download, fromTabID: self.ownerTabID, isPrivate: self.isPrivate, promptForDestination: true, hostWindow: self.hostWindow())
				}
			}
		}
	}

	private func copyAddressAction(_ title: String, url: URL?, enabled: Bool = true, sanitize: Bool = false, toast: String) -> NSMenuItem {
		.makeAction(title, symbol: "link", enabled: enabled) { [weak self] in
			guard let url else { return }
			if let controller = self?.hostWindow()?.windowController as? BrowserWindowController {
				controller.copyURL(url, toast: toast, sanitize: sanitize)
			} else {
				NSPasteboard.copyURL(url, sanitize: sanitize)
			}
		}
	}

	private func searchSelection(in frame: WKFrameInfo?, engine: SearchEngine, fallback: (() -> Void)?) {
		let script = """
		(() => {
			const sel = window.getSelection()?.toString();
			if (sel) return sel;
			const el = document.activeElement;
			return (el && typeof el.selectionStart === 'number' && typeof el.selectionEnd === 'number')
				? el.value.slice(el.selectionStart, el.selectionEnd) : '';
		})()
		"""
		Task { @MainActor [weak self] in
			guard let self, self.webView.isInteractivePage else { return }
			let query = ((try? await self.webView.evaluateJavaScript(script, in: frame, contentWorld: .page)) as? String)?.nonEmptyTrimmed
			if let query, let url = engine.searchURL(for: query) {
				self.openURLInNewTab(url, inBackground: false)
			} else {
				fallback?()
			}
		}
	}

	private func resolveExtensionIcon(for item: NSMenuItem) -> NSImage? {
		let size = CGSize(width: 16, height: 16)
		let contexts = webView.configuration.webExtensionController?.extensionContexts ?? []
		let context = item.webExtensionContextID.flatMap { id in contexts.first { $0.uniqueIdentifier == id } }
			?? contexts.first { $0.webExtension.displayShortName == item.title || $0.webExtension.displayName == item.title }
		guard let context else { return nil }
		if let extID = UUID(uuidString: context.uniqueIdentifier), let cached = runtime.extensionManager?.icon(for: extID, size: size) {
			return cached
		}
		return context.webExtension.icon(for: size) ?? context.action(for: nil)?.icon(for: size)
	}
}
