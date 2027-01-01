import AppKit
import WebKit
import SnapKit

@MainActor
class AuxiliaryBrowserWindowController: BrowserWindowController {
	let tabID = UUID()
	let profileID: UUID
	let webView: MosaicWebView
	let webDelegate: MosaicWebViewDelegate

	var onCreateChildWebView: ((AuxiliaryBrowserWindowController, Int, URL, WKWebViewConfiguration, WKWindowFeatures) -> MosaicWebView?)?
	var onClosed: ((AuxiliaryBrowserWindowController) -> Void)?

	override var activeTargetWebView: MosaicWebView? {
		webView
	}

	override var paletteRuntime: MosaicEngineRuntime? {
		webDelegate.runtime
	}

	override var activeTargetProfileID: UUID? {
		profileID
	}

	override var closeConfirmationDelegates: [MosaicWebViewDelegate] {
		[webDelegate]
	}

	var observations: [NSKeyValueObservation] = []
	let loadingIndicator = LoadingIndicatorView()
	private var didDetachDelegate = false

	init(
		profileID: UUID, isPrivate: Bool = false, initialHost: String?,
		store: BrowserStore?, window: NSWindow, webView: MosaicWebView,
		runtime: MosaicEngineRuntime, surface: WebSurface
	) {
		self.profileID = profileID
		self.webView = webView
		webDelegate = MosaicWebViewDelegate(
			webView: webView, profileID: profileID, isPrivate: isPrivate, ownerTabID: tabID,
			store: store, runtime: runtime, initialHost: initialHost, surface: surface
		)
		super.init(window: window)
		if isPrivate {
			window.sharingType = .none
		}
		window.delegate = self
		webDelegate.onCloseRequested = { [weak self] in self?.close() }
		webDelegate.onPrepareForDialog = { [weak self] in self?.present(activate: false) }
		webDelegate.onCreateChildWebView = { [weak self] frameID, url, config, features in
			self.flatMap { $0.onCreateChildWebView?($0, frameID, url, config, features) }
		}
	}

	func detachDelegateOnce(closing: Bool) {
		guard !didDetachDelegate else { return }
		didDetachDelegate = true
		webDelegate.detach(closing: closing)
	}

	func mountViewport(
		below topAnchor: ConstraintRelatableTarget,
		topOffset: CGFloat = SidebarContainerController.viewportBezel,
		edgeInset: CGFloat = SidebarContainerController.viewportBezel
	) {
		viewportView.isFramed = edgeInset > 0
		viewportView.contentView.mountWebViewport(webView, pageOverlay: pageOverlay)
		loadingIndicator.retarget(webView)
		backgroundView.addSubview(viewportView)
		viewportView.snp.makeConstraints {
			$0.leading.trailing.bottom.equalToSuperview().inset(edgeInset)
			$0.top.equalTo(topAnchor).offset(topOffset)
		}
	}

	func windowWillClose(_: Notification) {
		dismissCommandPalette(restoreFocus: false)
		dismissToast()
		pageOverlay.retarget(nil)
		loadingIndicator.retarget(nil)
		observations.removeAll()
		detachDelegateOnce(closing: true)
		onClosed?(self)
	}
}

@MainActor
final class PopupWindowController: AuxiliaryBrowserWindowController {
	private let initialURL: URL
	private let backButton = HoverIconButton(cornerRadius: 7)
	private let forwardButton = HoverIconButton(cornerRadius: 6)
	private let reloadButton = HoverIconButton(cornerRadius: 6)
	private let hostLabel = NSTextField(labelWithString: "")

	override var activePageURL: URL? {
		webView.displayedURL ?? initialURL
	}

	static func isPopupRequest(_ features: WKWindowFeatures) -> Bool {
		features.width != nil || features.height != nil
			|| features.menuBarVisibility?.boolValue == false || features.toolbarsVisibility?.boolValue == false
	}

	init(
		profileID: UUID, isPrivate: Bool = false, initialURL: URL, configuration: WKWebViewConfiguration,
		features: WKWindowFeatures, palette: SpacePalette, parentWindow: NSWindow?,
		store: BrowserStore? = nil, runtime: MosaicEngineRuntime
	) {
		self.initialURL = initialURL
		let width = min(1200, max(320, CGFloat(features.width?.doubleValue ?? 520)))
		let height = min(900, max(280, CGFloat(features.height?.doubleValue ?? 660)))
		let window = NSWindow.makeMosaicWindow(
			contentRect: NSRect(x: 0, y: 0, width: width, height: height + 38),
			minSize: NSSize(width: 300, height: 260),
			toolbarIdentifier: "MosaicPopupToolbar"
		)
		if let pf = parentWindow?.frame {
			window.setFrameOrigin(NSPoint(x: round(pf.midX - window.frame.width / 2), y: round(pf.midY - window.frame.height / 2)))
		}
		super.init(
			profileID: profileID, isPrivate: isPrivate, initialHost: initialURL.normalizedHost,
			store: store, window: window, webView: MosaicWebView(configuration: configuration),
			runtime: runtime, surface: .popup
		)
		buildUI(palette: palette)
		updateHostLabel(for: initialURL)
	}

	private func buildUI(palette: SpacePalette) {
		applyWindowTheme(palette)
		backButton.configureIcon(symbol: "chevron.left", pointSize: 14, weight: .medium, tooltip: "Back (⌘[)", size: 26) { [weak webView] in webView?.goBack() }
		forwardButton.configureIcon(symbol: "chevron.right", pointSize: 14, weight: .medium, tooltip: "Forward (⌘])", size: 26) { [weak webView] in webView?.goForward() }
		reloadButton.configureIcon(symbol: "arrow.clockwise", pointSize: 14, weight: .medium, tooltip: "Reload (⌘R)", size: 26) { [weak webView] in webView?.reloadOrStop() }
		backButton.pressEffect = .nudgeLeft
		forwardButton.pressEffect = .nudgeRight
		reloadButton.pressEffect = .rotateClockwise
		backButton.isEnabled = false
		forwardButton.isEnabled = false
		for btn in [backButton, forwardButton, reloadButton] {
			btn.contentTintColor = palette.secondaryText
			btn.hoverFill = palette.hoverFill
		}
		loadingIndicator.applyPalette(palette)

		let navStack = NSStackView.make(.horizontal, spacing: 2, views: [backButton, forwardButton, reloadButton])
		hostLabel.configureLabel(size: 12, weight: .medium, color: palette.primaryText.withAlphaComponent(0.85), lineBreak: .byTruncatingMiddle, compressible: true)
		hostLabel.alignment = .center

		let headerBar = NSView()
		headerBar.addSubviews(navStack, hostLabel, loadingIndicator)
		backgroundView.addSubview(headerBar)
		headerBar.snp.makeConstraints { $0.leading.trailing.top.equalToSuperview(); $0.height.equalTo(38) }
		navStack.snp.makeConstraints { $0.leading.equalToSuperview().offset(78); $0.centerY.equalToSuperview() }
		hostLabel.snp.makeConstraints {
			$0.leading.greaterThanOrEqualTo(navStack.snp.trailing).offset(8)
			$0.trailing.lessThanOrEqualToSuperview().inset(14)
			$0.centerX.equalToSuperview().priority(.low)
			$0.centerY.equalToSuperview()
		}
		loadingIndicator.snp.makeConstraints {
			$0.centerX.equalTo(hostLabel)
			$0.bottom.equalToSuperview().inset(2)
		}
		mountViewport(below: headerBar.snp.bottom)

		reloadButton.setReloadIcon(isLoading: webView.isLoading)
		observations = [
			webView.observeOnMain(\.displayedURL) {
				[weak self] view, _, _ in if let url = view.displayedURL {
					self?.updateHostLabel(for: url)
				}
			},
			webView.observeOnMain(\.title) {
				[weak self] view, _, _ in if let title = view.title?.nonEmptyTrimmed {
					self?.window?.title = title
				}
			},
			webView.observeOnMain(\.canGoBack) { [weak self] view, _, _ in self?.backButton.isEnabled = view.canGoBack },
			webView.observeOnMain(\.canGoForward) { [weak self] view, _, _ in self?.forwardButton.isEnabled = view.canGoForward },
			webView.observeOnMain(\.isLoading) { [weak self] view, _, _ in self?.reloadButton.setReloadIcon(isLoading: view.isLoading) },
		]
	}

	private func updateHostLabel(for url: URL) {
		let host = URLResolver.displayHost(for: url.absoluteString)
		hostLabel.stringValue = host.isEmpty ? url.absoluteString : host
		if window?.title.isEmpty != false {
			window?.title = hostLabel.stringValue
		}
	}
}
