import Darwin
import WebKit
import Testing
import Security
import CryptoKit
import CustomDump
import Foundation
@testable import Mosaic

extension CoreSuite {
	@Suite("Extension Packaging, Manifest, Cookies, Site Access & Native Framing")
	struct ExtensionPackagingTests {
		@Test func `CRX3Verifier verifies RSA and ECDSA proofs and rejects tampered or substituted packages`() throws {
			let zip = try CRX3Fixture.zipFiles([
				"manifest.json": #"{"manifest_version":3,"name":"Demo","version":"1.0"}"#,
			])

			let ecKey = P256.Signing.PrivateKey()
			let ecCrxID = CRX3Verifier.crxIDForPublicKey(ecKey.publicKey.derRepresentation)
			let ecCRX = try CRX3Fixture.build(zip: zip, crxID: ecCrxID, ecdsaKeys: [ecKey])

			let verifiedEC = try CRX3Verifier.verify(ecCRX)
			#expect(ChromeWebStore.isValidExtensionID(verifiedEC.extensionID))
			#expect(verifiedEC.zipData == zip)

			var rsaErr: Unmanaged<CFError>?
			let rsaPriv = try #require(SecKeyCreateRandomKey([
				kSecAttrKeyType: kSecAttrKeyTypeRSA,
				kSecAttrKeySizeInBits: 2048,
			] as CFDictionary, &rsaErr))
			let rsaPub = try #require(SecKeyCopyPublicKey(rsaPriv))
			let rsaPubPKCS1 = try #require(SecKeyCopyExternalRepresentation(rsaPub, &rsaErr) as Data?)
			let rsaPubSPKI = CRX3Fixture.wrapRSAPublicKeyAsSPKI(rsaPubPKCS1)
			let rsaCrxID = CRX3Verifier.crxIDForPublicKey(rsaPubSPKI)

			let dualCRX = try CRX3Fixture.build(zip: zip, crxID: rsaCrxID, rsaKeys: [(rsaPriv, rsaPubSPKI)], ecdsaKeys: [ecKey])
			#expect(try CRX3Verifier.verify(dualCRX).extensionID == CRX3Verifier.encodeExtensionID(from: rsaCrxID))

			var tamperedZip = ecCRX
			tamperedZip[tamperedZip.count - 1] ^= 0xFF
			#expect(throws: CRX3Error.signatureVerificationFailed) { _ = try CRX3Verifier.verify(tamperedZip) }

			let substituted = try CRX3Fixture.build(zip: zip, crxID: Data(repeating: 0xAA, count: 16), ecdsaKeys: [ecKey])
			#expect(throws: CRX3Error.crxIDMismatch) { _ = try CRX3Verifier.verify(substituted) }

			let wrongExpected = verifiedEC.extensionID.hasPrefix("a") ? String(repeating: "b", count: 32) : String(repeating: "a", count: 32)
			#expect(throws: CRX3Error.extensionIDMismatch(expected: wrongExpected, actual: verifiedEC.extensionID)) {
				_ = try CRX3Verifier.verify(ecCRX, expectedExtensionID: wrongExpected)
			}

			let noProofs = try CRX3Fixture.build(zip: zip, crxID: ecCrxID)
			#expect(throws: CRX3Error.missingProofs) { _ = try CRX3Verifier.verify(noProofs) }
			#expect(throws: CRX3Error.invalidMagic) { _ = try CRX3Verifier.verify(Data("NOPE0123456789".utf8)) }

			var crx2 = ecCRX
			crx2[4] = 2
			#expect(throws: CRX3Error.unsupportedVersion(2)) { _ = try CRX3Verifier.verify(crx2) }
		}

		@Test func `SafeZipExtractor extracts STORE and DEFLATE and rejects symlinks, traversal, bad CRC, and zip bombs`() throws {
			try withTempDirectory("mosaic-zip") { tempRoot in
				let repeated = Data(repeating: 0x41, count: 4096)
				let goodZip = HostileZipBuilder.build([
					.init(name: "manifest.json", data: Data(#"{"ok":true}"#.utf8), compress: false),
					.init(name: "sub/big.txt", data: repeated, compress: true),
				])
				let goodDest = tempRoot.appending(path: "good", directoryHint: .isDirectory)
				try SafeZipExtractor.extract(zipData: goodZip, to: goodDest)
				#expect(FileManager.default.fileExists(atPath: goodDest.appending(path: "manifest.json").path))
				#expect(try Data(contentsOf: goodDest.appending(path: "sub/big.txt")) == repeated)

				let symlinkZip = HostileZipBuilder.build([.init(name: "evil_link", data: Data("/etc/passwd".utf8), unixMode: S_IFLNK | 0o777)])
				#expect(throws: SafeZipError.symlinkRejected("evil_link")) {
					_ = try SafeZipExtractor.extract(zipData: symlinkZip, to: tempRoot.appending(path: "sym"))
				}

				let traversalZip = HostileZipBuilder.build([.init(name: "../escape.txt", data: Data("pwn".utf8))])
				#expect(throws: SafeZipError.unsafeEntryPath("../escape.txt")) {
					_ = try SafeZipExtractor.extract(zipData: traversalZip, to: tempRoot.appending(path: "trav"))
				}

				let absZip = HostileZipBuilder.build([.init(name: "/etc/passwd", data: Data("pwn".utf8))])
				#expect(throws: SafeZipError.unsafeEntryPath("/etc/passwd")) {
					_ = try SafeZipExtractor.extract(zipData: absZip, to: tempRoot.appending(path: "abs"))
				}

				let badCRCZip = HostileZipBuilder.build([.init(name: "corrupt.txt", data: Data("hello".utf8), overrideCRC: 0xDEAD_BEEF)])
				#expect(throws: SafeZipError.crcMismatch("corrupt.txt")) {
					_ = try SafeZipExtractor.extract(zipData: badCRCZip, to: tempRoot.appending(path: "crc"))
				}

				let bombZip = HostileZipBuilder.build([
					.init(name: "bomb.bin", data: Data(repeating: 0x00, count: 128 * 1024), compress: true, overrideUncompressedSize: 16),
				])
				#expect(throws: SafeZipError.fileTooLarge("bomb.bin")) {
					_ = try SafeZipExtractor.extract(
						zipData: bombZip,
						to: tempRoot.appending(path: "bomb"),
						limits: SafeZipLimits(maxEntries: 10, maxFileBytes: 4096, maxTotalBytes: 8192)
					)
				}
			}
		}

		@Test func `ManifestNormalizer separates required vs optional nativeMessaging, preserves CSP, and strips unsupported perms`() throws {
			try withTempDirectory("mosaic-manifest") { root in
				let reqDir = root.appending(path: "req", directoryHint: .isDirectory)
				let optDir = root.appending(path: "opt", directoryHint: .isDirectory)
				try FileManager.default.createDirectory(at: reqDir, withIntermediateDirectories: true)
				try FileManager.default.createDirectory(at: optDir, withIntermediateDirectories: true)

				let manifestURL = reqDir.appending(path: "manifest.json")
				try Data("""
				{
				  "manifest_version": 3,
				  "name": "Mosaic Sample Ext",
				  "version": "2.1.0",
				  "update_url": "https://clients2.google.com/service/update2/crx",
				  "key": "MIIBIjAN...",
				  "minimum_chrome_version": "116",
				  "content_security_policy": { "extension_pages": "script-src 'self'; object-src 'none'" },
				  "permissions": ["storage", "activeTab", "nativeMessaging", "system.cpu", "sidePanel"],
				  "side_panel": {"default_path": "panel.html"}
				}
				""".utf8).write(to: manifestURL)

				let result = try ManifestNormalizer.normalizeDirectory(at: reqDir)
				#expect(result.name == "Mosaic Sample Ext" && result.version == "2.1.0" && result.chromeID == nil && result.metadata.usesNativeMessaging)
				expectNoDifference(result.metadata.requiredPermissions, ["activeTab", "nativeMessaging", "sidePanel", "storage", "system.cpu"])
				expectNoDifference(result.metadata.unsupportedPermissions, ["system.cpu"])

				let rewritten = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
				let csp = try #require(rewritten["content_security_policy"] as? [String: String])
				expectNoDifference(csp["extension_pages"], "script-src 'self'; object-src 'none'")
				#expect(rewritten["update_url"] == nil && rewritten["key"] == nil)
				let keptPerms = rewritten["permissions"] as? [String] ?? []
				#expect(keptPerms.contains("nativeMessaging") && !keptPerms.contains("system.cpu"))

				try Data("""
				{
				  "manifest_version": 3,
				  "name": "Optional Native",
				  "version": "1.0.0",
				  "background": { "service_worker": "bg.js" },
				  "permissions": ["storage"],
				  "optional_permissions": ["nativeMessaging", "webNavigation"]
				}
				""".utf8).write(to: optDir.appending(path: "manifest.json"))

				let optResult = try ManifestNormalizer.normalizeDirectory(at: optDir)
				#expect(!optResult.metadata.usesNativeMessaging && optResult.metadata.hasServiceWorker && optResult.chromeID == nil)
				expectNoDifference(optResult.metadata.requiredPermissions, ["storage"])
				expectNoDifference(optResult.metadata.compatPermissions, ["webNavigation"])
				let freshCompat = try String(contentsOf: optDir.appending(path: ExtensionCompatScript.compatFilename), encoding: .utf8)
				#expect(!freshCompat.contains("\"suppressInstall\":true"))
				try ExtensionCompatScript.writeCompatScript(in: optDir, permissions: Set(optResult.metadata.compatPermissions), suppressInstall: true)
				let reloadedCompat = try String(contentsOf: optDir.appending(path: ExtensionCompatScript.compatFilename), encoding: .utf8)
				#expect(reloadedCompat.contains("\"suppressInstall\":true"))
			}
		}

		@Test func `ManifestNormalizer derives chromeID from manifest key before stripping it`() throws {
			let der = P256.Signing.PrivateKey().publicKey.derRepresentation
			let expectedID = CRX3Verifier.encodeExtensionID(from: CRX3Verifier.crxIDForPublicKey(der))
			let wrappedKey = der.base64EncodedString(options: .lineLength64Characters)

			try withTempDirectory("mosaic-manifest-key") { dir in
				let manifestURL = dir.appending(path: "manifest.json")
				for (key, expected): (String?, String?) in [(wrappedKey, expectedID), ("   ", nil), ("MIIBIjAN...", nil), (nil, nil)] {
					var json: [String: Any] = ["manifest_version": 3, "name": "Key Ext", "version": "1.0.0"]
					if let key { json["key"] = key }
					try JSONSerialization.data(withJSONObject: json).write(to: manifestURL)
					let result = try ManifestNormalizer.normalizeDirectory(at: dir)
					#expect(result.chromeID == expected)
					let rewritten = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
					#expect(rewritten["key"] == nil)
				}
			}
		}

		@Test(arguments: [
			("*://*.isthereanydeal.com/", "*://*.isthereanydeal.com/*"),
			("https://isthereanydeal.com/connect", "https://isthereanydeal.com/*"),
			("https://isthereanydeal.com", "https://isthereanydeal.com/*"),
			("*://*.steampowered.com/*", "*://*.steampowered.com/*"),
			("http://127.0.0.1:6274/*", "http://127.0.0.1/*"),
			("http://localhost:3000/api", "http://localhost/*"),
			("http://[::1]:6274/*", "http://[::1]/*"),
			("http://[::1]/*", "http://[::1]/*"),
			("*://*.localhost:8080/*", "*://*.localhost/*"),
			("<all_urls>", "<all_urls>"),
			("storage", "storage"),
		])
		func `normalizeHostPermissionPattern strips ports and widens paths`(input: String, expected: String) {
			#expect(ManifestNormalizer.normalizeHostPermissionPattern(input) == expected)
		}

		@Test func `ManifestNormalizer widens host_permissions paths while leaving content_scripts path-sensitive`() throws {
			try withTempDirectory("mosaic-host-norm") { dir in
				try Data("""
				{
				  "manifest_version": 3,
				  "name": "Augmented Sample",
				  "version": "1.0.0",
				  "permissions": ["storage", "https://api.example.com/v1/"],
				  "optional_permissions": ["https://opt.example.com/"],
				  "host_permissions": ["*://*.steampowered.com/*", "*://*.isthereanydeal.com/"],
				  "optional_host_permissions": ["https://extra.example.com/auth"],
				  "content_scripts": [
				    { "matches": ["https://isthereanydeal.com/connectaugmentedsteam/*"], "js": ["cs.js"] }
				  ]
				}
				""".utf8).write(to: dir.appending(path: "manifest.json"))
				try Data("// cs\n".utf8).write(to: dir.appending(path: "cs.js"))

				_ = try ManifestNormalizer.normalizeDirectory(at: dir)
				let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appending(path: "manifest.json"))) as? [String: Any])

				expectNoDifference(json["host_permissions"] as? [String], ["*://*.steampowered.com/*", "*://*.isthereanydeal.com/*"])
				expectNoDifference(json["optional_host_permissions"] as? [String], ["https://extra.example.com/*"])
				#expect((json["permissions"] as? [String])?.contains("https://api.example.com/*") == true)
				expectNoDifference(json["optional_permissions"] as? [String], ["https://opt.example.com/*"])
				expectNoDifference((json["content_scripts"] as? [[String: Any]])?.first?["matches"] as? [String], ["https://isthereanydeal.com/connectaugmentedsteam/*"])
			}
		}

		@Test @MainActor func `ManifestNormalizer prepends content-script cleanup shim to isolated JS entries and migrates existing bundles idempotently`() throws {
			try withTempDirectory("mosaic-cs-cleanup") { root in
				let cleanupFile = ExtensionCompatScript.contentCleanupFilename

				// 1. Fresh normalization prepends shim only to isolated-world JS entries, leaving MAIN and CSS-only untouched.
				let freshDir = root.appending(path: "fresh", directoryHint: .isDirectory)
				try FileManager.default.createDirectory(at: freshDir, withIntermediateDirectories: true)
				try Data("""
				{
				  "manifest_version": 3,
				  "name": "Content Cleanup Sample",
				  "version": "1.0.0",
				  "content_scripts": [
				    { "matches": ["<all_urls>"], "all_frames": true, "run_at": "document_start", "js": ["inline.js"] },
				    { "matches": ["https://example.com/*"], "world": "ISOLATED", "js": ["iso.js"] },
				    { "matches": ["https://example.com/*"], "world": "MAIN", "js": ["page.js"] },
				    { "matches": ["https://example.com/*"], "css": ["style.css"] }
				  ]
				}
				""".utf8).write(to: freshDir.appending(path: "manifest.json"))

				_ = try ManifestNormalizer.normalizeDirectory(at: freshDir)
				let freshJSON = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: freshDir.appending(path: "manifest.json"))) as? [String: Any])
				let freshScripts = try #require(freshJSON["content_scripts"] as? [[String: Any]])
				expectNoDifference(freshScripts[0]["js"] as? [String], [cleanupFile, "inline.js"])
				expectNoDifference(freshScripts[1]["js"] as? [String], [cleanupFile, "iso.js"])
				expectNoDifference(freshScripts[2]["js"] as? [String], ["page.js"])
				#expect(freshScripts[3]["js"] == nil)
				#expect(ExtensionManager.injectedContentCount(in: freshJSON) == 4)

				let shimURL = freshDir.appending(path: cleanupFile)
				let shimSource = try String(contentsOf: shimURL, encoding: .utf8)
				#expect(shimSource.hasPrefix("// mosaic-sha256: ") && shimSource.contains("pagehide"))

				// 2. Existing already-installed bundle without shim gets migrated on load and is idempotent on repeat calls.
				let legacyDir = root.appending(path: "legacy", directoryHint: .isDirectory)
				try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
				let legacyManifestURL = legacyDir.appending(path: "manifest.json")
				try Data("""
				{
				  "manifest_version": 3,
				  "name": "Legacy 1P-like",
				  "version": "8.12.0",
				  "content_scripts": [
				    { "matches": ["<all_urls>"], "all_frames": true, "js": ["content.js"] }
				  ]
				}
				""".utf8).write(to: legacyManifestURL)

				try ManifestNormalizer.prepareBundleForLoad(at: legacyDir)
				let legacyJSON = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: legacyManifestURL)) as? [String: Any])
				expectNoDifference((legacyJSON["content_scripts"] as? [[String: Any]])?.first?["js"] as? [String], [cleanupFile, "content.js"])
				#expect(FileManager.default.fileExists(atPath: legacyDir.appending(path: cleanupFile).path))

				let migratedManifestData = try Data(contentsOf: legacyManifestURL)
				let manifestMTime = try FileManager.default.attributesOfItem(atPath: legacyManifestURL.path)[.modificationDate] as? Date
				try ManifestNormalizer.prepareBundleForLoad(at: legacyDir)
				#expect(try Data(contentsOf: legacyManifestURL) == migratedManifestData)
				#expect(try FileManager.default.attributesOfItem(atPath: legacyManifestURL.path)[.modificationDate] as? Date == manifestMTime)

				// 3. MAIN-world-only bundle does not write the cleanup shim.
				let mainOnlyDir = root.appending(path: "main-only", directoryHint: .isDirectory)
				try FileManager.default.createDirectory(at: mainOnlyDir, withIntermediateDirectories: true)
				try Data("""
				{
				  "manifest_version": 3,
				  "name": "Main Only",
				  "version": "1.0.0",
				  "content_scripts": [
				    { "matches": ["<all_urls>"], "world": "MAIN", "js": ["main.js"] }
				  ]
				}
				""".utf8).write(to: mainOnlyDir.appending(path: "manifest.json"))

				_ = try ManifestNormalizer.normalizeDirectory(at: mainOnlyDir)
				#expect(!FileManager.default.fileExists(atPath: mainOnlyDir.appending(path: cleanupFile).path))
			}
		}

		@Test(arguments: [
			("github.com", "*://github.com/*"),
			("https://store.steampowered.com/app/1", "https://store.steampowered.com/app/1"),
			("https://example.com", "https://example.com/*"),
			("localhost:3000", "*://localhost/*"),
			("http://127.0.0.1:6274/app/1", "http://127.0.0.1/app/1"),
			("*://*/*", nil as String?),
			("not a valid host", nil as String?),
		])
		@MainActor
		func `ExtensionSiteAccessPolicy normalizes user site patterns and rejects wildcards or invalid hosts`(input: String, expected: String?) {
			#expect(ExtensionSiteAccessPolicy.normalizeUserSitePattern(input) == expected)
		}

		@Test func `ExtensionSiteAccessPolicy decodes legacy JSON without optionalHosts and preserves optionalHosts across policy mutations`() throws {
			var policy = try JSONDecoder().decode(ExtensionSiteAccessPolicy.self, from: Data(#"{"allowedPatterns":[],"mode":"allAllowed"}"#.utf8))
			#expect(policy == ExtensionSiteAccessPolicy())
			policy.optionalHosts = ["https://opt.invalid/*": true]
			policy.setAllowAll(false)
			#expect(policy.mode == .specificSites && policy.allowedPatterns.isEmpty && policy.optionalHosts == ["https://opt.invalid/*": true])
			policy.setPattern("https://req.invalid/*", allowed: true, among: ["https://req.invalid/*"])
			#expect(policy.mode == .allAllowed && policy.optionalHosts == ["https://opt.invalid/*": true])
		}

		@Test @MainActor func `minimalGrantMatchPatterns collapses overlapping patterns and reduces <all_urls> to a single grant`() throws {
			let patterns = try Set([
				"*://*.steampowered.com/*",
				"*://store.steampowered.com/",
				"*://store.steampowered.com/?*",
				"*://*.steampowered.com/app/*",
				"*://*.steampowered.com/wishlist/*",
				"https://store.steampowered.com/cart/*",
				"*://steamcommunity.com/*",
				"*://steamcommunity.com/id/*/friends",
				"*://*.isthereanydeal.com/*",
			].map { try WKWebExtension.MatchPattern(string: $0) })

			expectNoDifference(
				Set(ExtensionInstaller.minimalGrantMatchPatterns(from: patterns).map(\.string)),
				["*://*.steampowered.com/*", "*://steamcommunity.com/*", "*://*.isthereanydeal.com/*"]
			)

			let withAllURLs = try patterns.union([WKWebExtension.MatchPattern(string: "<all_urls>")])
			#expect(ExtensionInstaller.minimalGrantMatchPatterns(from: withAllURLs).count == 1)
		}

		@Test func `cookiesMatching enforces domain, host-only, secure, expiry, path boundary, and longest-path ordering`() throws {
			let now = Date(timeIntervalSince1970: 1_800_000_000)
			let future = now.addingTimeInterval(3600)
			let past = now.addingTimeInterval(-60)

			func cookie(
				name: String, domain: String, path: String = "/", secure: Bool = false, expires: Date? = future
			) throws -> HTTPCookie {
				var props: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "v", .domain: domain, .path: path]
				if secure {
					props[.secure] = "TRUE"
				}
				if let expires {
					props[.expires] = expires
				}
				return try #require(HTTPCookie(properties: props))
			}

			let all = try [
				cookie(name: "root_domain", domain: ".steampowered.com"),
				cookie(name: "deep_path", domain: "store.steampowered.com", path: "/app/123"),
				cookie(name: "app_path", domain: "store.steampowered.com", path: "/app"),
				cookie(name: "host_only_other", domain: "steamcommunity.com"),
				cookie(name: "host_only_apex", domain: "steampowered.com"),
				cookie(name: "secure_only", domain: ".steampowered.com", secure: true),
				cookie(name: "expired", domain: ".steampowered.com", expires: past),
			]

			let httpsNames = try ExtensionCompatBridge.cookiesMatching(#require(URL(string: "https://store.steampowered.com/app/123/details")), from: all, now: now).map(\.name)
			#expect(httpsNames.prefix(2) == ["deep_path", "app_path"])
			expectNoDifference(Set(httpsNames), ["deep_path", "app_path", "root_domain", "secure_only"])

			let httpNames = try Set(ExtensionCompatBridge.cookiesMatching(#require(URL(string: "http://store.steampowered.com/app")), from: all, now: now).map(\.name))
			expectNoDifference(httpNames, ["app_path", "root_domain"])

			let appleNames = try Set(ExtensionCompatBridge.cookiesMatching(#require(URL(string: "https://store.steampowered.com/apple")), from: all, now: now).map(\.name))
			expectNoDifference(appleNames, ["root_domain", "secure_only"])
		}

		@Test func `NativeMessaging validates host names and frames, drains partial streams, and rejects oversized messages`() throws {
			#expect(NativeMessagingBridge.isValidHostName("com.example.helper_1"))
			#expect(NativeMessagingBridge.isValidHostName("simple"))
			for invalid in ["", ".leading", "trailing.", "a..b", "../escape", "Com.Upper"] {
				#expect(!NativeMessagingBridge.isValidHostName(invalid))
			}

			let frame1 = try NativeMessagingFraming.encodeFrame(jsonObject: ["hello": "world"])
			let frame2 = try NativeMessagingFraming.encodeFrame(jsonObject: "pong")
			var partial = Data(frame1.prefix(6))
			#expect(try NativeMessagingFraming.drainFrames(from: &partial).isEmpty)
			partial.append(frame1.dropFirst(6))
			partial.append(frame2)
			let drained = try NativeMessagingFraming.drainFrames(from: &partial)
			#expect(drained.count == 2 && partial.isEmpty)
			#expect(try (NativeMessagingFraming.decodeJSON(drained[0]) as? [String: String]) == ["hello": "world"])
			#expect(try (NativeMessagingFraming.decodeJSON(drained[1]) as? String) == "pong")

			var oversized = Data()
			var hugeLen = UInt32(NativeMessagingFraming.maxHostMessageBytes + 1)
			withUnsafeBytes(of: &hugeLen) { oversized.append(contentsOf: $0) }
			#expect(throws: NativeMessagingError.messageTooLarge(Int(hugeLen))) {
				_ = try NativeMessagingFraming.drainFrames(from: &oversized)
			}
		}
	}
}
