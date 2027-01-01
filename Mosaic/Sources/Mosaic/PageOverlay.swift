import AppKit
import SnapKit
import SwiftUI
import Security
import CryptoKit
import Foundation
import Observation
import SwiftNavigation

// MARK: - Overlay State & Error Model

@MainActor
@Observable
final class PageOverlayState {
	var error: PageError?
	var banner: PageBanner?

	func clearBanner(_ target: PageBanner) {
		if banner == target {
			banner = nil
		}
	}
}

enum PageBanner: Equatable, Sendable {
	enum ReloadReason: Equatable, Sendable {
		case problem
		case significantMemory
		case significantEnergy

		var message: String {
			switch self {
				case .problem: "This webpage was reloaded because a problem occurred."
				case .significantMemory: "This webpage was reloaded because it was using significant memory."
				case .significantEnergy: "This webpage was reloaded because it was using significant energy."
			}
		}
	}

	case reloaded(ReloadReason)
	case unresponsive
	case pointerLocked
}

struct CertTrust: @unchecked Sendable, Equatable {
	private static let evalQueue = DispatchQueue(label: "build.miguel.Mosaic.TrustEval", qos: .userInitiated)

	let trust: SecTrust
	let leafSHA256: Data?
	let isTrusted: Bool
	let errorCode: Int?

	init(_ trust: SecTrust, isTrusted: Bool, errorCode: Int?) {
		self.trust = trust
		leafSHA256 = Self.leafSHA256(of: trust)
		self.isTrusted = isTrusted
		self.errorCode = errorCode
	}

	static func evaluate(_ trust: SecTrust) async -> CertTrust {
		nonisolated(unsafe) let trust = trust
		return await withCheckedContinuation { continuation in
			evalQueue.async {
				let status = SecTrustEvaluateAsyncWithError(trust, evalQueue) { _, isTrusted, error in
					continuation.resume(returning: CertTrust(trust, isTrusted: isTrusted, errorCode: error.map(CFErrorGetCode)))
				}
				if status != errSecSuccess {
					continuation.resume(returning: CertTrust(trust, isTrusted: false, errorCode: Int(status)))
				}
			}
		}
	}

	static func == (lhs: Self, rhs: Self) -> Bool {
		lhs.isTrusted == rhs.isTrusted && lhs.errorCode == rhs.errorCode
			&& lhs.leafSHA256 == rhs.leafSHA256 && CFEqual(lhs.trust, rhs.trust)
	}

	static func leafSHA256(of trust: SecTrust) -> Data? {
		guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return nil }
		return Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))
	}

	var validityDates: (notBefore: Date?, notAfter: Date?) {
		guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
		      let leaf = chain.first,
		      let dict = SecCertificateCopyValues(leaf, [kSecOIDX509V1ValidityNotBefore, kSecOIDX509V1ValidityNotAfter] as CFArray, nil) as? [CFString: Any] else { return (nil, nil) }

		func date(for key: CFString) -> Date? {
			guard let raw = (dict[key] as? [CFString: Any])?[kSecPropertyKeyValue] else { return nil }
			if let d = raw as? Date {
				return d
			}
			if let s = raw as? Double {
				return Date(timeIntervalSinceReferenceDate: s)
			}
			return (raw as? NSNumber).map { Date(timeIntervalSinceReferenceDate: $0.doubleValue) }
		}
		return (date(for: kSecOIDX509V1ValidityNotBefore), date(for: kSecOIDX509V1ValidityNotAfter))
	}
}

struct PageError: Equatable, Sendable {
	enum Action: Equatable, Sendable {
		case reload, reloadWithoutContentBlockers, goBack, closePage, openDateAndTime, viewCertificate, visitUnsafeWebsite
	}

	struct Button: Equatable, Sendable {
		let title: String
		let action: Action
	}

	struct Certificate: Equatable, Sendable {
		let trust: CertTrust?
		let canBypass: Bool
		let details: [String]
		let adaptsBackOrClose: Bool
	}

	private static let clockSkewFloor = Date(timeIntervalSince1970: 1_767_225_600) // Jan 1, 2026

	let failedURL: URL
	let isProvisional: Bool
	let symbol: String
	let heading: String?
	let body: String?
	let suggestions: [String]
	let errorCode: String?
	let mcpCode: String
	let button: Button?
	let isRetryableOnNetworkRestore: Bool
	let certificate: Certificate?

	var isSecurityWarning: Bool {
		certificate != nil
	}

	var certificateTrust: SecTrust? {
		certificate?.trust?.trust
	}

	func resolvedBody(canGoBack: Bool, canClose: Bool) -> String? {
		guard let body else { return nil }
		guard certificate?.adaptsBackOrClose == true else { return body }
		if canGoBack {
			return "\(body) You should go back to the previous page."
		}
		if canClose {
			return "\(body) You should close this page."
		}
		return body
	}

	func resolvedButton(canGoBack: Bool, canClose: Bool) -> Button? {
		guard certificate?.adaptsBackOrClose == true else { return button }
		if canGoBack {
			return Button(title: "Go Back", action: .goBack)
		}
		if canClose {
			return Button(title: "Close Page", action: .closePage)
		}
		return nil
	}

	static func displayHost(for url: URL) -> String {
		guard let host = url.host(percentEncoded: false), !host.isEmpty else { return url.absoluteString }
		if let port = url.port {
			let isDefault = (url.scheme?.lowercased() == "https" && port == 443) || (url.scheme?.lowercased() == "http" && port == 80)
			return isDefault ? host : "\(host):\(port)"
		}
		return host
	}

	private static func standard(
		_ url: URL,
		isProvisional: Bool = true,
		symbol: String = "network.slash",
		heading: String? = "This site can’t be reached",
		body: String? = nil,
		suggestions: [String] = [],
		code: String? = nil,
		mcpCode: String? = nil,
		button: Button? = Button(title: "Reload", action: .reload),
		retryOnReconnect: Bool = false,
		certificate: Certificate? = nil
	) -> PageError {
		PageError(
			failedURL: url, isProvisional: isProvisional, symbol: symbol, heading: heading, body: body,
			suggestions: suggestions, errorCode: code, mcpCode: mcpCode ?? code ?? "UNKNOWN_ERROR",
			button: button, isRetryableOnNetworkRestore: retryOnReconnect, certificate: certificate
		)
	}

	static func http(_ statusCode: Int, url: URL, isProvisional: Bool) -> PageError {
		let host = displayHost(for: url)
		let (heading, body, canReload) = switch statusCode {
			case 500, 502, 503: ("This page isn’t working", "\(host) is currently unable to handle this request.", true)
			case 501: ("This page isn’t working", "\(host) is currently unable to handle this request.", false)
			case 504: ("This page isn’t working", "\(host) took too long to respond.", true)
			case 404: ("This \(host) page can’t be found", "No webpage was found for the web address: \(url.absoluteString)", true)
			case 410: ("This \(host) page can’t be found", "It may have been moved or deleted.", false)
			case 403: ("Access to \(host) was denied", "You don't have authorization to view this page.", true)
			default: ("This page isn’t working", "If the problem continues, contact the site owner.", true)
		}
		return standard(
			url, isProvisional: isProvisional,
			symbol: (400..<500).contains(statusCode) ? "doc.questionmark" : "exclamationmark.triangle",
			heading: heading, body: body,
			code: "HTTP ERROR \(statusCode)", mcpCode: "HTTP_ERROR_\(statusCode)",
			button: canReload ? Button(title: "Reload", action: .reload) : nil
		)
	}

	static func repeatedCrash(url: URL) -> PageError {
		standard(
			url, isProvisional: false, symbol: "exclamationmark.triangle", heading: nil,
			body: "A problem repeatedly occurred with “\(url.absoluteString)”",
			mcpCode: "WEB_PROCESS_CRASHED", button: Button(title: "Reload Webpage", action: .reload)
		)
	}

	static func isTLSError(domain: String, code: Int) -> Bool {
		guard domain == NSURLErrorDomain else { return false }
		switch code {
			case NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
			     NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
			     NSURLErrorSecureConnectionFailed:
				return true
			default:
				return false
		}
	}

	static func isIgnorableNavigationError(domain: String, code: Int) -> Bool {
		(domain == NSURLErrorDomain && code == NSURLErrorCancelled)
			|| (domain == "WebKitErrorDomain" && (code == 102 || code == 204))
	}

	static func classify(
		domain: String,
		code: Int,
		url: URL,
		isProvisional: Bool = true,
		streamErrorDomain: Int = 0,
		streamErrorCode: Int = 0,
		trust: CertTrust? = nil,
		now: Date = .now
	) -> PageError? {
		if isIgnorableNavigationError(domain: domain, code: code) {
			return nil
		}
		let host = displayHost(for: url)
		let unreachableBody = "The webpage at \(url.absoluteString) might be temporarily down or it may have moved permanently to a new web address."

		if domain == "WebKitErrorDomain" {
			return switch code {
				case 103: standard(url, isProvisional: isProvisional, body: unreachableBody, code: "ERR_UNSAFE_PORT")
				case 104:
					standard(
						url, isProvisional: isProvisional, symbol: "hand.raised",
						heading: "Mosaic Can’t Open the Page",
						body: "Mosaic can’t open this page because it was blocked by a content blocker.",
						mcpCode: "CONTENT_BLOCKED",
						button: Button(title: "Reload Without Content Blockers", action: .reloadWithoutContentBlockers)
					)
				default: standard(url, isProvisional: isProvisional, body: unreachableBody, code: "\(domain) (\(code))")
			}
		}

		guard domain == NSURLErrorDomain else {
			return standard(url, isProvisional: isProvisional, body: unreachableBody, code: "\(domain) (\(code))")
		}

		switch code {
			case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed:
				return standard(
					url, isProvisional: isProvisional, symbol: "wifi.slash", heading: "No internet",
					suggestions: ["Checking the network cables, modem, and router", "Reconnecting to Wi-Fi"],
					code: "ERR_INTERNET_DISCONNECTED", button: nil, retryOnReconnect: true
				)
			case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
				return standard(url, isProvisional: isProvisional, body: "\(host)’s server IP address could not be found.", code: "ERR_NAME_NOT_RESOLVED", retryOnReconnect: true)
			case NSURLErrorCannotConnectToHost:
				return standard(url, isProvisional: isProvisional, body: "\(host) refused to connect.", code: "ERR_CONNECTION_REFUSED")
			case NSURLErrorTimedOut:
				return standard(url, isProvisional: isProvisional, symbol: "clock.badge.exclamationmark", body: "\(host) took too long to respond.", code: "ERR_TIMED_OUT", retryOnReconnect: true)
			case NSURLErrorNetworkConnectionLost:
				let isReset = streamErrorDomain == 1 && streamErrorCode == 54
				return standard(
					url, isProvisional: isProvisional,
					body: isReset ? "The connection was reset." : "\(host) unexpectedly closed the connection.",
					code: isReset ? "ERR_CONNECTION_RESET" : "ERR_CONNECTION_CLOSED"
				)
			case NSURLErrorZeroByteResource:
				return standard(url, isProvisional: isProvisional, symbol: "doc.questionmark", heading: "This page isn’t working", body: "\(host) didn’t send any data.", code: "ERR_EMPTY_RESPONSE")
			case NSURLErrorHTTPTooManyRedirects, NSURLErrorRedirectToNonExistentLocation:
				return standard(url, isProvisional: isProvisional, symbol: "arrow.trianglehead.2.counterclockwise", heading: "This page isn’t working", body: "\(host) redirected you too many times.", code: "ERR_TOO_MANY_REDIRECTS")
			case NSURLErrorBadURL, NSURLErrorUnsupportedURL:
				return standard(url, isProvisional: isProvisional, body: unreachableBody, code: "ERR_INVALID_URL")
			case NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
			     NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid:
				return certificateError(code: code, url: url, isProvisional: isProvisional, streamErrorCode: streamErrorCode, trust: trust, now: now)
			case NSURLErrorSecureConnectionFailed:
				if let trust, !trust.isTrusted {
					return certificateError(code: code, url: url, isProvisional: isProvisional, streamErrorCode: streamErrorCode, trust: trust, now: now)
				}
				if streamErrorDomain == 3, [-9801, -9805, -9824, -9836].contains(streamErrorCode) {
					return standard(url, isProvisional: isProvisional, symbol: "lock.slash", heading: "This site can’t provide a secure connection", body: "\(host) uses an unsupported protocol.", code: "ERR_SSL_VERSION_OR_CIPHER_MISMATCH", button: nil)
				}
				return standard(url, isProvisional: isProvisional, symbol: "lock.slash", heading: "This site can’t provide a secure connection", body: "\(host) sent an invalid response.", code: "ERR_SSL_PROTOCOL_ERROR")
			default:
				return standard(url, isProvisional: isProvisional, body: unreachableBody, code: "\(domain) (\(code))")
		}
	}

	private static func certificateError(
		code: Int,
		url: URL,
		isProvisional: Bool,
		streamErrorCode: Int,
		trust: CertTrust?,
		now: Date
	) -> PageError {
		let host = displayHost(for: url)
		let dateText = now.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
		let secCode = trust?.errorCode

		let nonOverridable = trust == nil || streamErrorCode == -9819 || streamErrorCode == -67820 || secCode == Int(errSecCertificateRevoked)
		let isDateError = !nonOverridable && (
			[NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateNotYetValid].contains(code)
				|| [-9814, -9815].contains(streamErrorCode)
				|| [Int(errSecCertificateExpired), Int(errSecCertificateNotValidYet)].contains(secCode ?? 0)
		)

		if isDateError, now < clockSkewFloor {
			var details = ["Because your system clock is set incorrectly, Mosaic can’t verify that your connection is private."]
			if trust != nil {
				details.append("If you understand the risks involved, you can [visit this website](mosaic://bypass).")
			}
			return standard(
				url, isProvisional: isProvisional, symbol: "clock.badge.exclamationmark",
				heading: "Your Clock Is Set Incorrectly",
				body: "Mosaic can’t connect to “\(host)” because your system clock is incorrectly set to \(dateText). Set your system clock to the correct time and try again.",
				mcpCode: "CERT_CLOCK_SKEW", button: Button(title: "Open Date & Time…", action: .openDateAndTime),
				certificate: Certificate(trust: trust, canBypass: trust != nil, details: details, adaptsBackOrClose: false)
			)
		}

		let canBypass = trust != nil && !nonOverridable
		let clockTail = "This may happen if the website is misconfigured, an attacker has compromised your connection, or your system clock is incorrect. Your system clock is set to \(dateText). If this is not right, [fixing the clock](mosaic://clock) may address this warning."
		let (lead, mcpCode): (String, String)
		if nonOverridable {
			lead = "Mosaic warns you when a website has a certificate that is not valid. This may happen if an attacker has compromised your connection. For your protection, you can’t visit this website. You can check back later to see if this issue has been resolved. You can also contact the website owner to tell them about this error."
			mcpCode = "CERT_NON_OVERRIDABLE"
		} else if isDateError, let trust {
			let (notBefore, notAfter) = trust.validityDates
			if let notBefore, now < notBefore {
				let days = max(1, Int(ceil(notBefore.timeIntervalSince(now) / 86400)))
				lead = "Mosaic warns you when a website has a certificate that is not valid. This website’s certificate will be valid \(days == 1 ? "1 day" : "\(days) days") from now. \(clockTail)"
			} else {
				let days = notAfter.map { max(1, Int(ceil(now.timeIntervalSince($0) / 86400))) } ?? 1
				lead = "Mosaic warns you when a website has an expired certificate. This website’s certificate expired \(days == 1 ? "1 day" : "\(days) days") ago. \(clockTail)"
			}
			mcpCode = "CERT_DATE_INVALID"
		} else {
			lead = "Mosaic warns you when a website has a certificate that is not valid. This may happen if the website is misconfigured or an attacker has compromised your connection."
			mcpCode = "CERT_INVALID"
		}

		var details = [lead]
		if canBypass {
			details.append("If you understand the risks involved, you can [visit this website](mosaic://bypass).")
		}
		if trust != nil {
			details.append("To learn more, you can [view the certificate](mosaic://certificate).")
		}

		return standard(
			url, isProvisional: isProvisional, symbol: "lock.slash.fill",
			heading: "This Connection Is Not Private",
			body: "This website may be impersonating “\(host)” to steal your personal or financial information.",
			mcpCode: mcpCode, button: nil,
			certificate: Certificate(trust: trust, canBypass: canBypass, details: details, adaptsBackOrClose: true)
		)
	}
}

// MARK: - Overlay Host & SwiftUI Views

@MainActor
final class PageOverlayView: NSView {
	@MainActor
	@Observable
	final class Model {
		var overlayState: PageOverlayState?
		var palette: SpacePalette = .default
		@ObservationIgnored weak var webView: MosaicWebView?

		var delegate: MosaicWebViewDelegate? {
			webView?.navigationDelegate as? MosaicWebViewDelegate
		}
	}

	let navigationSwipe = NavigationSwipeOverlayView()
	let findBar = FindBarView()
	var isShowingError: Bool { !errorHost.isHidden }
	private let model = Model()
	private let errorHost: NSHostingView<PageErrorContent>
	private let bannerHost: NSHostingView<PageBannerContent>
	private var overlayObservation: ObserveToken?

	override init(frame frameRect: NSRect) {
		errorHost = NSHostingView(rootView: PageErrorContent(model: model))
		bannerHost = NSHostingView(rootView: PageBannerContent(model: model))
		super.init(frame: frameRect)

		errorHost.sizingOptions = []
		errorHost.isHidden = true
		mountAutoresizing(errorHost)

		bannerHost.sizingOptions = .intrinsicContentSize
		bannerHost.isHidden = true
		addSubview(bannerHost)
		bannerHost.snp.makeConstraints {
			$0.centerX.equalToSuperview()
			$0.top.equalToSuperview().offset(12)
		}
		mountAutoresizing(navigationSwipe)
		addSubview(findBar)
		findBar.snp.makeConstraints {
			$0.trailing.equalToSuperview().inset(14)
			$0.top.equalToSuperview().offset(12)
		}
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func hitTest(_ point: NSPoint) -> NSView? {
		let hit = super.hitTest(point)
		return hit === self ? nil : hit
	}

	override func swipe(with event: NSEvent) {
		if !errorHost.isHidden, navigationSwipe.handleDiscreteSwipe(event) { return }
		super.swipe(with: event)
	}

	func retarget(_ webView: MosaicWebView?) {
		// Compare strong overlayState (not weak webView) so cleanup still runs after webView deallocation.
		guard model.overlayState !== webView?.overlayState || (webView != nil && webView?.pageOverlay !== self) else { return }
		if model.webView?.pageOverlay === self { model.webView?.pageOverlay = nil }
		webView?.pageOverlay = self
		overlayObservation?.cancel()
		overlayObservation = nil
		model.webView = webView
		model.overlayState = webView?.overlayState
		navigationSwipe.retarget(webView)
		findBar.retarget(webView)
		if webView != nil {
			overlayObservation = observe { [weak self] in self?.syncVisibility() }
		} else {
			syncVisibility()
		}
	}

	func applyPalette(_ palette: SpacePalette, animatedDuration: CFTimeInterval = 0) {
		if model.palette != palette {
			let shouldAnimate = animatedDuration > 0 && !errorHost.isHidden && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
			withAnimation(shouldAnimate ? .mosaicEaseOut(duration: animatedDuration) : nil) {
				model.palette = palette
			}
		}
		errorHost.appearance = palette.appearance
	}

	private func syncVisibility() {
		let showingError = model.overlayState?.error != nil
		errorHost.isHidden = !showingError
		bannerHost.isHidden = (model.overlayState?.banner == nil)
		navigationSwipe.setErrorOverlayVisible(showingError)
		if showingError,
		   let webView = model.webView,
		   let firstResponder = window?.firstResponder as? NSView,
		   firstResponder.isDescendant(of: webView)
		{
			window?.makeFirstResponder(nil)
		}
	}
}

private struct PageErrorContent: View {
	let model: PageOverlayView.Model
	@State private var showDetails = false

	var body: some View {
		if let error = model.overlayState?.error {
			let canGoBack = model.webView?.canGoBack ?? false
			let canClose = model.delegate?.canClosePage ?? false
			let resolvedBody = error.resolvedBody(canGoBack: canGoBack, canClose: canClose)
			let resolvedButton = error.resolvedButton(canGoBack: canGoBack, canClose: canClose)
			let palette = model.palette
			let primary = Color(nsColor: palette.primaryText)
			let bodyColor = Color(nsColor: palette.overlay(dark: 0.72, light: 0.70))
			let codeColor = Color(nsColor: palette.overlay(dark: 0.48, light: 0.48))

			GeometryReader { proxy in
				ScrollView(.vertical) {
					VStack(alignment: .leading, spacing: 0) {
						Spacer(minLength: 40).frame(maxHeight: max(40, proxy.size.height * 0.22))

						VStack(alignment: .leading, spacing: 0) {
							Image(systemName: error.symbol)
								.font(.system(size: 42, weight: .regular))
								.foregroundStyle(error.isSecurityWarning ? Color(nsColor: .systemRed) : primary)
								.padding(.bottom, 24)

							if let heading = error.heading {
								Text(heading)
									.font(.system(size: 28, weight: .semibold))
									.tracking(-0.4)
									.foregroundStyle(primary)
									.fixedSize(horizontal: false, vertical: true)
							}

							if let body = resolvedBody {
								Text(body)
									.font(.system(size: error.heading == nil ? 20 : 16, weight: error.heading == nil ? .medium : .regular))
									.foregroundStyle(error.heading == nil ? primary : bodyColor)
									.lineSpacing(5)
									.fixedSize(horizontal: false, vertical: true)
									.padding(.top, error.heading == nil ? 0 : 12)
							}

							if !error.suggestions.isEmpty {
								VStack(alignment: .leading, spacing: 8) {
									Text("Try:")
									ForEach(error.suggestions, id: \.self) { item in
										HStack(alignment: .firstTextBaseline, spacing: 10) {
											Text("•")
											Text(item).fixedSize(horizontal: false, vertical: true)
										}
										.padding(.leading, 8)
									}
								}
								.font(.system(size: 16))
								.foregroundStyle(bodyColor)
								.padding(.top, 14)
							}

							if let code = error.errorCode {
								Text(code)
									.font(.system(size: 13, weight: .medium, design: .monospaced))
									.tracking(0.4)
									.foregroundStyle(codeColor)
									.padding(.top, 20)
							}

							if resolvedButton != nil || error.certificate != nil {
								HStack(spacing: 12) {
									if let button = resolvedButton {
										Button(button.title) { model.delegate?.performErrorAction(button.action) }
											.buttonStyle(PageOverlayButtonStyle(isPrimary: true, palette: palette))
									}
									if error.certificate != nil {
										Button(showDetails ? "Hide Details" : "Show Details") {
											withAnimation(.easeOut(duration: 0.16)) { showDetails.toggle() }
										}
										.buttonStyle(PageOverlayButtonStyle(isPrimary: false, palette: palette))
									}
								}
								.padding(.top, 32)
							}

							if showDetails, let details = error.certificate?.details {
								VStack(alignment: .leading, spacing: 14) {
									Divider().overlay(Color(nsColor: palette.hairline)).padding(.bottom, 4)
									ForEach(details, id: \.self) { paragraph in
										Text(Self.attributedParagraph(paragraph))
											.font(.system(size: 15))
											.foregroundStyle(bodyColor)
											.lineSpacing(5)
											.fixedSize(horizontal: false, vertical: true)
											.tint(primary)
									}
								}
								.padding(.top, 28)
								.environment(\.openURL, OpenURLAction { url in
									switch url.host(percentEncoded: false) {
										case "clock": model.delegate?.performErrorAction(.openDateAndTime); return .handled
										case "certificate": model.delegate?.performErrorAction(.viewCertificate); return .handled
										case "bypass": model.delegate?.performErrorAction(.visitUnsafeWebsite); return .handled
										default: return .discarded
									}
								})
							}
						}
						.textSelection(.enabled)
						.frame(maxWidth: 560, alignment: .leading)
						.frame(maxWidth: .infinity, alignment: .center)

						Spacer(minLength: 48)
					}
					.padding(.horizontal, 36)
					.frame(minHeight: proxy.size.height, alignment: .top)
				}
			}
			.frame(maxWidth: .infinity, maxHeight: .infinity)
			.background(Color(nsColor: palette.emptyViewportFill))
			.onChange(of: error) { _, _ in showDetails = false }
		}
	}

	private static func attributedParagraph(_ markdown: String) -> AttributedString {
		var text = (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
		for run in text.runs where run.link != nil {
			text[run.range].underlineStyle = .single
		}
		return text
	}
}

private struct PageOverlayButtonStyle: ButtonStyle {
	let isPrimary: Bool
	let palette: SpacePalette

	func makeBody(configuration: Configuration) -> some View {
		BodyView(configuration: configuration, isPrimary: isPrimary, palette: palette)
	}

	private struct BodyView: View {
		let configuration: Configuration
		let isPrimary: Bool
		let palette: SpacePalette

		@Environment(\.accessibilityReduceMotion) private var reduceMotion
		@State private var isHovered = false

		var body: some View {
			let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
			let pressed = configuration.isPressed

			configuration.label
				.font(.system(size: 15, weight: .medium))
				.foregroundStyle(foregroundColor)
				.textSelection(.disabled)
				.padding(.horizontal, 20)
				.frame(height: 38)
				.background(backgroundColor(pressed: pressed), in: shape)
				.overlay(
					shape.strokeBorder(
						isPrimary ? .clear : Color(nsColor: palette.overlay(dark: isHovered ? 0.20 : 0.14, light: isHovered ? 0.18 : 0.12)),
						lineWidth: 0.5
					)
				)
				.contentShape(shape)
				.scaleEffect(pressed ? 0.98 : 1.0)
				.animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
				.animation(reduceMotion ? nil : .spring(duration: 0.16, bounce: 0.2), value: pressed)
				.onHover { isHovered = $0 }
		}

		private var foregroundColor: Color {
			guard isPrimary else { return Color(nsColor: palette.primaryText) }
			return palette.isDark ? Color(white: 0.08) : Color.white.opacity(0.96)
		}

		private func backgroundColor(pressed: Bool) -> Color {
			if isPrimary {
				if palette.isDark {
					return Color.white.opacity(pressed ? 0.80 : (isHovered ? 1.0 : 0.92))
				}
				return Color(white: pressed ? 0.22 : (isHovered ? 0.16 : 0.10))
			}
			return Color(nsColor: palette.overlay(
				dark: pressed ? 0.14 : (isHovered ? 0.11 : 0.06),
				light: pressed ? 0.11 : (isHovered ? 0.08 : 0.05)
			))
		}
	}
}

private struct PageBannerContent: View {
	let model: PageOverlayView.Model

	var body: some View {
		if let banner = model.overlayState?.banner {
			Group {
				switch banner {
					case let .reloaded(reason):
						HStack(spacing: 10) {
							Image(systemName: "arrow.clockwise.circle").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
							Text(reason.message).font(.system(size: 12, weight: .medium)).lineLimit(1)
							Button { model.webView?.overlayState.banner = nil } label: {
								Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
									.frame(width: 20, height: 20).contentShape(.rect)
							}
							.buttonStyle(.plain)
							.accessibilityLabel("Dismiss")
						}

					case .unresponsive:
						HStack(spacing: 10) {
							Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(.orange)
							VStack(alignment: .leading, spacing: 1) {
								Text("Page Unresponsive").font(.system(size: 12, weight: .semibold)).lineLimit(1)
								Text("You can wait for it to become responsive or exit the page.").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
							}
							Spacer(minLength: 4)
							Button("Wait") { model.delegate?.snoozeUnresponsiveBanner() }.controlSize(.small)
							Button("Exit page") { model.delegate?.exitUnresponsivePage() }.controlSize(.small)
						}
						.frame(minWidth: 360, maxWidth: 540)

					case .pointerLocked:
						HStack(spacing: 8) {
							Image(systemName: "cursorarrow.motionlines").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
							Text("Mouse pointer hidden · Press Esc to exit").font(.system(size: 12, weight: .medium)).lineLimit(1)
						}
				}
			}
			.padding(.horizontal, 12).padding(.vertical, 9)
			.glassEffect(.regular.interactive(), in: .rect(cornerRadius: 12))
			.shadow(color: .black.opacity(0.32), radius: 14, y: 4)
		}
	}
}
