import Foundation

enum ManifestNormalizerError: Error, LocalizedError, Equatable, Sendable {
	case missingManifest, invalidManifestJSON, missingRequiredFields

	var errorDescription: String? {
		switch self {
			case .missingManifest: "Extension folder is missing manifest.json."
			case .invalidManifestJSON: "Extension manifest.json is not valid JSON."
			case .missingRequiredFields: "Extension manifest.json is missing required fields (name, version, manifest_version)."
		}
	}
}

struct ManifestNormalizationResult: Equatable, Sendable {
	let name: String
	let version: String
	let chromeID: String?
	let metadata: ExtensionManifestMetadata
}

enum ManifestNormalizer: Sendable {
	static let compatPermissions: Set<String> = ["downloads", "notifications", "privacy", "webRequestAuthProvider"]
	private static let augmentedNativePermissions: Set<String> = ["webNavigation"]
	static let supportedPermissions: Set<String> = [
		"activeTab", "alarms", "clipboardWrite", "contextMenus", "cookies",
		"declarativeNetRequest", "declarativeNetRequestFeedback", "declarativeNetRequestWithHostAccess",
		"menus", "nativeMessaging", "offscreen", "scripting", "sidePanel", "storage", "tabs",
		"unlimitedStorage", "webNavigation", "webRequest",
	]
	private static let benignStrippedKeys = [
		"differential_fingerprint", "export", "import", "key", "minimum_chrome_version",
		"nacl_modules", "oauth2", "offline_enabled", "platforms", "update_url",
	]

	static func normalizeDirectory(at directoryURL: URL) throws -> ManifestNormalizationResult {
		let manifestURL = directoryURL.appending(path: "manifest.json", directoryHint: .notDirectory)
		guard FileManager.default.fileExists(atPath: manifestURL.path) else { throw ManifestNormalizerError.missingManifest }
		let (normalized, result, workerInfo, hasIsolatedContentScripts) = try normalizeJSON(Data(contentsOf: manifestURL))
		if result.metadata.needsCompatBridge {
			try ExtensionCompatScript.writeFiles(
				in: directoryURL,
				permissions: Set(result.metadata.compatPermissions),
				originalServiceWorker: workerInfo?.path,
				isModuleWorker: workerInfo?.isModule ?? false
			)
		}
		if hasIsolatedContentScripts {
			try ExtensionCompatScript.writeContentCleanupScript(in: directoryURL)
		}
		try writeManifest(normalized, to: manifestURL)
		return result
	}

	/// Refreshes Mosaic-managed shims on disk before loading an installed bundle,
	/// migrating pre-existing bundles to include the content-script cleanup shim when needed.
	static func prepareBundleForLoad(at directoryURL: URL, metadata: ExtensionManifestMetadata = ExtensionManifestMetadata()) throws {
		if metadata.needsCompatBridge {
			try ExtensionCompatScript.writeCompatScript(in: directoryURL, permissions: Set(metadata.compatPermissions), suppressInstall: true)
		}
		let cleanupURL = directoryURL.appending(path: ExtensionCompatScript.contentCleanupFilename, directoryHint: .notDirectory)
		if FileManager.default.fileExists(atPath: cleanupURL.path) {
			try ExtensionCompatScript.writeContentCleanupScript(in: directoryURL)
			return
		}
		let manifestURL = directoryURL.appending(path: "manifest.json", directoryHint: .notDirectory)
		guard FileManager.default.fileExists(atPath: manifestURL.path),
		      var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any] else { return }
		let (hasScripts, changed) = applyContentCleanupToManifest(&manifest)
		guard hasScripts else { return }
		if changed {
			try writeManifest(manifest, to: manifestURL)
		}
		try ExtensionCompatScript.writeContentCleanupScript(in: directoryURL)
	}

	private static func writeManifest(_ manifest: [String: Any], to url: URL) throws {
		let data = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys, .prettyPrinted])
		try MosaicPaths.writePrivateFile(data, to: url)
	}

	private static let permissionLabels: [(permissions: Set<String>, label: String)] = [
		(["history"], "Read and change your browsing history"),
		(["tabs", "webNavigation", "sessions"], "Read your browsing history"),
		(["bookmarks"], "Read and change your bookmarks"),
		(["notifications"], "Display notifications"),
		(["downloads"], "Manage your downloads"),
		(["management"], "Manage your apps, extensions, and themes"),
		(["nativeMessaging"], "Communicate with cooperating native applications"),
		(["privacy"], "Change your privacy-related settings"),
		(["cookies"], "Read and change your cookies"),
		(["clipboardRead"], "Read data you copy and paste"),
		(["clipboardWrite"], "Modify data you copy and paste"),
		(["geolocation"], "Detect your physical location"),
		(["declarativeNetRequest", "declarativeNetRequestWithHostAccess"], "Block content on any page"),
		(["webRequest", "webRequestBlocking", "webRequestAuthProvider"], "Monitor and intercept network requests"),
		(["topSites"], "Read a list of your most frequently visited websites"),
		(["desktopCapture", "tabCapture"], "Capture content of your screen"),
		(["identity"], "Know your email address and account identity"),
		(["proxy"], "Change your proxy settings"),
		(["debugger"], "Access the page debugger backend"),
	]

	static func permissionDescriptions(for permissions: some Sequence<String>) -> [String] {
		let requested = Set(permissions)
		guard !requested.isEmpty else { return [] }
		let hasFullHistory = requested.contains("history")
		return permissionLabels.compactMap { entry in
			guard !(hasFullHistory && entry.label == "Read your browsing history"),
			      !requested.isDisjoint(with: entry.permissions) else { return nil }
			return entry.label
		}
	}

	private static func normalizeJSON(_ data: Data) throws -> ([String: Any], ManifestNormalizationResult, (path: String, isModule: Bool)?, Bool) {
		guard var manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ManifestNormalizerError.invalidManifestJSON }
		guard let rawName = manifest["name"] as? String,
		      let version = manifest["version"] as? String,
		      let mv = manifest["manifest_version"] as? NSNumber,
		      CFGetTypeID(mv) != CFBooleanGetTypeID(), mv.intValue > 0 else { throw ManifestNormalizerError.missingRequiredFields }

		let chromeID = (manifest["key"] as? String)
			.flatMap { Data(base64Encoded: $0.filter { !$0.isWhitespace }) }
			.flatMap { $0.isEmpty ? nil : CRX3Verifier.encodeExtensionID(from: CRX3Verifier.crxIDForPublicKey($0)) }

		for key in benignStrippedKeys {
			manifest.removeValue(forKey: key)
		}

		var requiredPermissions: Set<String> = []
		var anyStoragePermission = false
		var compatFound: Set<String> = []
		var unsupportedFound: Set<String> = []

		for (key, isRequired) in [("permissions", true), ("optional_permissions", false)] {
			guard let rawList = manifest[key] as? [String] else { continue }
			manifest[key] = rawList.compactMap { perm -> String? in
				if perm == "<all_urls>" || perm.contains("://") {
					return normalizeHostPermissionPattern(perm)
				}
				if isRequired {
					requiredPermissions.insert(perm)
				}
				if supportedPermissions.contains(perm) {
					if perm == "storage" {
						anyStoragePermission = true
					}
					if augmentedNativePermissions.contains(perm) {
						compatFound.insert(perm)
					}
					return perm
				}
				if compatPermissions.contains(perm) {
					compatFound.insert(perm)
				} else {
					unsupportedFound.insert(perm)
				}
				return nil
			}
		}

		// Chrome treats host_permissions paths as origin-wide (/*), whereas WKWebExtensionMatchPattern matches exact paths.
		for key in ["host_permissions", "optional_host_permissions"] {
			if let rawHosts = manifest[key] as? [String] {
				manifest[key] = rawHosts.map(normalizeHostPermissionPattern)
			}
		}

		if anyStoragePermission, (manifest["storage"] as? [String: Any])?["managed_schema"] != nil {
			compatFound.insert("storage.managed")
		}

		let hasServiceWorker = (manifest["background"] as? [String: Any])?["service_worker"] is String
		let metadata = ExtensionManifestMetadata(
			requiredPermissions: requiredPermissions.sorted(),
			compatPermissions: compatFound.sorted(),
			unsupportedPermissions: unsupportedFound.sorted(),
			hasServiceWorker: hasServiceWorker
		)
		let workerInfo = metadata.needsCompatBridge ? applyCompatToManifest(&manifest) : nil
		let hasIsolatedContentScripts = applyContentCleanupToManifest(&manifest).hasScripts

		return (manifest, ManifestNormalizationResult(name: rawName, version: version, chromeID: chromeID, metadata: metadata), workerInfo, hasIsolatedContentScripts)
	}

	static func normalizeHostPermissionPattern(_ pattern: String) -> String {
		guard pattern != "<all_urls>", let schemeEnd = pattern.range(of: "://") else { return pattern }
		let scheme = pattern[..<schemeEnd.lowerBound].lowercased()
		guard ["*", "http", "https", "ws", "wss"].contains(scheme) else { return pattern }
		let afterScheme = pattern[schemeEnd.upperBound...]
		let pathStart = afterScheme.firstIndex(of: "/") ?? afterScheme.endIndex
		let rawHost = afterScheme[..<pathStart]
		guard !rawHost.isEmpty else { return pattern }
		let host = stripPort(from: rawHost)
		return "\(pattern[..<schemeEnd.upperBound])\(host)/*"
	}

	static func stripPort(from host: Substring) -> Substring {
		guard let colon = host.lastIndex(of: ":") else { return host }
		let base = host[..<colon]
		let port = host[host.index(after: colon)...]
		guard !base.isEmpty, !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }) else { return host }
		if base.hasPrefix("[") {
			return base.hasSuffix("]") ? base : host
		}
		return base.contains(":") ? host : base
	}

	private static func applyCompatToManifest(_ manifest: inout [String: Any]) -> (path: String, isModule: Bool)? {
		var perms = manifest["permissions"] as? [String] ?? []
		if !perms.contains("nativeMessaging") {
			perms.append("nativeMessaging")
			manifest["permissions"] = perms
		}
		guard var bg = manifest["background"] as? [String: Any] else { return nil }
		var workerInfo: (path: String, isModule: Bool)?
		if let sw = bg["service_worker"] as? String, sw != ExtensionCompatScript.bootstrapFilename {
			workerInfo = (sw, (bg["type"] as? String) == "module")
			bg["service_worker"] = ExtensionCompatScript.bootstrapFilename
		}
		if var scripts = bg["scripts"] as? [String], scripts.first != ExtensionCompatScript.compatFilename {
			scripts.insert(ExtensionCompatScript.compatFilename, at: 0)
			bg["scripts"] = scripts
		}
		manifest["background"] = bg
		return workerInfo
	}

	private static func applyContentCleanupToManifest(_ manifest: inout [String: Any]) -> (hasScripts: Bool, changed: Bool) {
		guard var scripts = manifest["content_scripts"] as? [[String: Any]], !scripts.isEmpty else { return (false, false) }
		let cleanupFile = ExtensionCompatScript.contentCleanupFilename
		var hasScripts = false
		var changed = false
		for i in scripts.indices {
			guard (scripts[i]["world"] as? String)?.uppercased() != "MAIN",
			      var js = scripts[i]["js"] as? [String], !js.isEmpty else { continue }
			hasScripts = true
			if js.first != cleanupFile {
				js.removeAll { $0 == cleanupFile }
				js.insert(cleanupFile, at: 0)
				scripts[i]["js"] = js
				changed = true
			}
		}
		if changed {
			manifest["content_scripts"] = scripts
		}
		return (hasScripts, changed)
	}
}
