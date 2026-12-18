import AppKit
import WebKit
import Testing
import Security
import Foundation
@testable import Mosaic

extension CoreSuite {
	@Suite("Page Errors & Certificate Exceptions")
	struct PageErrorTests {
		private static let sampleURL = URL(string: "https://example.com/path/to/page")!
		private static let fixedNow = Date(timeIntervalSince1970: 1_797_200_000)
		private static let expiredNow = Date(timeIntervalSince1970: 1_830_000_000)
		private static let skewedClock = Date(timeIntervalSince1970: 1_577_836_800)
		private static let sampleCertBase64 = "MIIBaTCCARCgAwIBAgIUWvC+QDkSTVkHl7HiOM6zC9FD6ogwCgYIKoZIzj0EAwIwGzEZMBcGA1UEAwwQdGVzdC5leGFtcGxlLmNvbTAeFw0yNjEyMTQwNjU0MTJaFw0yNzEyMTQwNjU0MTJaMBsxGTAXBgNVBAMMEHRlc3QuZXhhbXBsZS5jb20wWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAT+d94Lb5nNZcuLukK7JcVSoYrswnrM1JEm903gIb9QpHD8DChAdhW/QTfQdkPY5DwggD7pNs0btPkm83tZfXvCozIwMDAdBgNVHQ4EFgQU9W8vkT6atqAFuLbcJ6JA1p9LvTYwDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAgNHADBEAiApQIyP7iVdBtAD+qIMo3TWiFVwqwukgr4eren3d7k+NwIgTQ8QeFjnLTACeQiq/YeGcM3FVIjUf7TeLaLNV613Fto="

		private static func makeSampleTrust() throws -> SecTrust {
			let cert = try #require(Data(base64Encoded: sampleCertBase64).flatMap { SecCertificateCreateWithData(nil, $0 as CFData) })
			var trust: SecTrust?
			try #require(SecTrustCreateWithCertificates(cert, SecPolicyCreateSSL(true, "mismatch.example.com" as CFString), &trust) == errSecSuccess)
			return try #require(trust)
		}

		@Test(arguments: [(NSURLErrorDomain, NSURLErrorCancelled), ("WebKitErrorDomain", 102), ("WebKitErrorDomain", 204)])
		func `Benign navigation cancellations return nil`(domain: String, code: Int) {
			#expect(PageError.classify(domain: domain, code: code, url: Self.sampleURL) == nil)
		}

		@Test func `TLS classification distinguishes overridable, revoked, protocol, expired, and clock-skew failures`() async throws {
			let rawTrust = try Self.makeSampleTrust()
			let trust = await CertTrust.evaluate(rawTrust)
			#expect(!trust.isTrusted && trust.errorCode != nil)

			let untrusted = try #require(PageError.classify(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted, url: Self.sampleURL, trust: trust, now: Self.fixedNow))
			#expect(untrusted.isSecurityWarning && untrusted.certificate?.canBypass == true)
			#expect(untrusted.resolvedButton(canGoBack: true, canClose: true)?.action == .goBack)
			#expect(untrusted.resolvedButton(canGoBack: false, canClose: true)?.action == .closePage)
			let details = try #require(untrusted.certificate?.details)
			#expect(details.contains { $0.contains("mosaic://bypass") } && details.contains { $0.contains("mosaic://certificate") })

			let secureUntrusted = try #require(PageError.classify(domain: NSURLErrorDomain, code: NSURLErrorSecureConnectionFailed, url: Self.sampleURL, trust: trust, now: Self.fixedNow))
			#expect(secureUntrusted.isSecurityWarning && secureUntrusted.mcpCode == "CERT_INVALID")

			let secureRevoked = try #require(PageError.classify(domain: NSURLErrorDomain, code: NSURLErrorSecureConnectionFailed, url: Self.sampleURL, trust: CertTrust(rawTrust, isTrusted: false, errorCode: Int(errSecCertificateRevoked)), now: Self.fixedNow))
			#expect(secureRevoked.mcpCode == "CERT_NON_OVERRIDABLE" && secureRevoked.certificate?.canBypass == false)

			let secureProtocol = try #require(PageError.classify(domain: NSURLErrorDomain, code: NSURLErrorSecureConnectionFailed, url: Self.sampleURL, trust: CertTrust(rawTrust, isTrusted: true, errorCode: nil), now: Self.fixedNow))
			#expect(!secureProtocol.isSecurityWarning && secureProtocol.mcpCode == "ERR_SSL_PROTOCOL_ERROR")

			let expired = try #require(PageError.classify(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateHasBadDate, url: Self.sampleURL, trust: trust, now: Self.expiredNow))
			let parsedClock = try AttributedString(markdown: #require(expired.certificate?.details.first))
			#expect(parsedClock.runs.contains { $0.link == URL(string: "mosaic://clock") })

			let revoked = try #require(PageError.classify(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted, url: Self.sampleURL, streamErrorCode: -9819, trust: trust, now: Self.fixedNow))
			#expect(revoked.certificate?.canBypass == false && revoked.certificate?.details.contains { $0.contains("mosaic://bypass") } == false)

			let clockErr = try #require(PageError.classify(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateHasBadDate, url: Self.sampleURL, trust: trust, now: Self.skewedClock))
			#expect(clockErr.resolvedButton(canGoBack: true, canClose: true)?.action == .openDateAndTime)
		}

		@Test @MainActor func `Session certificate exceptions scope to profile, host, and leaf SHA-256 and clear on release`() {
			let runtime = MosaicEngineRuntime()
			let (profileA, profileB) = (UUID(), UUID())
			let (leaf1, leaf2) = (Data([1, 2, 3, 4]), Data([5, 6, 7, 8]))

			var hashEvaluations = 0
			let evaluateLeaf: (Data) -> Data = { hashEvaluations += 1; return $0 }

			#expect(!runtime.isCertificateExceptionAllowed(profileID: profileA, host: "bad.local") { evaluateLeaf(leaf1) })
			#expect(hashEvaluations == 0)

			runtime.allowCertificateException(profileID: profileA, host: "BAD.local", leafSHA256: leaf1)
			#expect(!runtime.isCertificateExceptionAllowed(profileID: profileA, host: "other.local") { evaluateLeaf(leaf1) })
			#expect(!runtime.isCertificateExceptionAllowed(profileID: profileB, host: "bad.local") { evaluateLeaf(leaf1) })
			#expect(hashEvaluations == 0)

			#expect(runtime.isCertificateExceptionAllowed(profileID: profileA, host: "bad.local") { evaluateLeaf(leaf1) })
			#expect(!runtime.isCertificateExceptionAllowed(profileID: profileA, host: "bad.local") { evaluateLeaf(leaf2) })
			#expect(hashEvaluations == 2)

			runtime.releasePrivateDataStore(for: profileA)
			#expect(!runtime.isCertificateExceptionAllowed(profileID: profileA, host: "bad.local") { evaluateLeaf(leaf1) })
			#expect(hashEvaluations == 2)
		}

		@Test @MainActor func `displayedURL KVO depends on WKWebView URL key`() {
			let keys = MosaicWebView.keyPathsForValuesAffectingValue(forKey: "displayedURL")
			#expect(keys.contains(#keyPath(WKWebView.url)))
			let webView = MosaicWebView(configuration: WKWebViewConfiguration())
			defer { webView.closeImmediately() }
			var notifications = 0
			let obs = webView.observeOnMain(\.displayedURL) { _, _, _ in notifications += 1 }
			defer { withExtendedLifetime(obs) {} }
			webView.willChangeValue(forKey: #keyPath(WKWebView.url))
			webView.didChangeValue(forKey: #keyPath(WKWebView.url))
			#expect(notifications == 1)
		}
	}
}

extension CoreSuite.Store {
	@Suite("Site Permission Policy")
	@MainActor
	struct SitePermissionPolicyTests {
		@Test func `Permission query mapping and persistent decision flow honor per-profile storage and overrides`() async throws {
			let store = BrowserStore()
			let profileA = try #require(store.profiles.first?.id)
			let profileB = store.createProfile(name: "Work").id
			let runtime = MosaicEngineRuntime()
			let webView = MosaicWebView(configuration: WKWebViewConfiguration())
			let delegate = MosaicWebViewDelegate(webView: webView, profileID: profileA, isPrivate: true, store: store, runtime: runtime)
			defer { delegate.detach(closing: true) }

			// WebKit queryPermission name mapping.
			store.setSitePermission(.location, to: .granted, for: "geo.example.com", profileID: profileA)
			store.setSitePermission(.camera, to: .granted, for: "geo.example.com", profileID: profileA)
			store.setSitePermission(.microphone, to: .denied, for: "geo.example.com", profileID: profileA)
			#expect(delegate.permissionDecision(forWebKitName: "geolocation", host: "geo.example.com") == .grant)
			#expect(delegate.permissionDecision(forWebKitName: "camera", host: "geo.example.com") == .grant)
			#expect(delegate.permissionDecision(forWebKitName: "microphone", host: "geo.example.com") == .deny)
			#expect(delegate.permissionDecision(forWebKitName: "unknown", host: "geo.example.com") == .prompt)

			// Prompt once, persist per profile, honor Site Controls override, and re-prompt on reset.
			@MainActor final class PromptBox {
				var prompts: [String] = []
				var response: NSApplication.ModalResponse = .alertFirstButtonReturn
			}
			let box = PromptBox()
			delegate.permissionPrompter = { title, _, _ in box.prompts.append(title); return box.response }

			#expect(await delegate.decidePermissions([.speechRecognition], forHost: "voice.example.com", action: "use speech recognition") == .grant)
			#expect(box.prompts.count == 1 && box.prompts[0].contains("voice.example.com"))
			#expect(store.sitePermission(.speechRecognition, for: "voice.example.com", profileID: profileA) == .granted)
			#expect(store.sitePermission(.speechRecognition, for: "voice.example.com", profileID: profileB) == .default)

			#expect(await delegate.decidePermissions([.speechRecognition], forHost: "voice.example.com", action: "use speech recognition") == .grant)
			#expect(box.prompts.count == 1)

			store.setSitePermission(.speechRecognition, to: .denied, for: "voice.example.com", profileID: profileA)
			let deniedOverride = await delegate.decidePermissions([.speechRecognition], forHost: "voice.example.com", action: "use speech recognition")
			#expect(deniedOverride == .deny && box.prompts.count == 1)

			store.setSitePermission(.speechRecognition, to: .default, for: "voice.example.com", profileID: profileA)
			box.response = .alertSecondButtonReturn
			let reprompted = await delegate.decidePermissions([.speechRecognition], forHost: "voice.example.com", action: "use speech recognition")
			#expect(reprompted == .deny && box.prompts.count == 2)
			#expect(store.sitePermission(.speechRecognition, for: "voice.example.com", profileID: profileA) == .denied)
		}
	}
}
