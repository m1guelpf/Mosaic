import AppKit
import Darwin
import WebKit
import Foundation

enum ExtensionInstallError: Error, LocalizedError, Sendable {
	case symlinkInSourceFolder(String), folderTooLarge
	case storageUnavailable, emptyDownload, userCancelled, loadFailed(String)

	var errorDescription: String? {
		switch self {
			case let .symlinkInSourceFolder(path): "Rejected symbolic link inside extension folder: \(path)."
			case .folderTooLarge: "Extension folder exceeds the 150 MB safety limit."
			case .storageUnavailable: "Could not access Mosaic extension storage directory."
			case .emptyDownload: "Chrome Web Store returned an empty package (extension may be unavailable or require a newer Chrome version)."
			case .userCancelled: "Installation was cancelled."
			case let .loadFailed(message): "WebKit rejected extension: \(message)"
		}
	}
}

@MainActor
struct ExtensionToolbarItem: Identifiable {
	let id: UUID
	let label: String
	let badgeText: String
	let icon: NSImage?
	let hasSidebar: Bool
	let hasOptionsPage: Bool
	let isPinned: Bool
}

struct ExtensionSiteAccessPolicy: Codable, Equatable, Hashable, Sendable {
	enum Mode: String, Codable, Hashable, Sendable { case allAllowed, onClick, specificSites }

	var mode: Mode = .allAllowed
	var allowedPatterns: [String] = []

	func isAllowed(_ pattern: String) -> Bool {
		mode == .allAllowed || (mode == .specificSites && allowedPatterns.contains(pattern))
	}

	mutating func setPattern(_ pattern: String, allowed: Bool, among requested: [String]) {
		var set = mode == .allAllowed ? Set(requested) : (mode == .specificSites ? Set(allowedPatterns) : Set<String>())
		if allowed {
			set.insert(pattern)
		} else {
			set.remove(pattern)
		}
		let normalized = requested.filter(set.contains)
		self = normalized.count == requested.count
			? ExtensionSiteAccessPolicy(mode: .allAllowed)
			: ExtensionSiteAccessPolicy(mode: .specificSites, allowedPatterns: normalized)
	}

	@MainActor @discardableResult
	mutating func addAllowedSite(_ rawInput: String) -> Bool {
		guard let normalized = Self.normalizeUserSitePattern(rawInput) else { return false }
		mode = .specificSites
		if !allowedPatterns.contains(normalized) {
			allowedPatterns.append(normalized); allowedPatterns.sort()
		}
		return true
	}

	mutating func removeAllowedSite(_ pattern: String) {
		mode = .specificSites
		allowedPatterns.removeAll { $0 == pattern }
	}

	@MainActor
	static func normalizeUserSitePattern(_ raw: String) -> String? {
		let trimmed = raw.trimmed
		guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
		let candidate: String
		if let schemeEnd = trimmed.range(of: "://") {
			let afterScheme = trimmed[schemeEnd.upperBound...]
			let pathStart = afterScheme.firstIndex(of: "/") ?? afterScheme.endIndex
			let host = ManifestNormalizer.stripPort(from: afterScheme[..<pathStart])
			let path = pathStart < afterScheme.endIndex ? afterScheme[pathStart...] : "/*"
			candidate = "\(trimmed[..<schemeEnd.upperBound])\(host)\(path)"
		} else {
			guard let hostPart = trimmed.split(separator: "/", maxSplits: 1).first, !hostPart.isEmpty else { return nil }
			candidate = "*://\(ManifestNormalizer.stripPort(from: hostPart))/*"
		}
		guard let pattern = try? WKWebExtension.MatchPattern(string: candidate),
		      !pattern.matchesAllURLs, !pattern.matchesAllHosts, let host = pattern.host, !host.isEmpty else { return nil }
		return pattern.string
	}
}

@MainActor
struct ExtensionInstallPrompt {
	let name: String
	let icon: NSImage?
	let hostAccessSummary: String?
	let hosts: [String]
	let permissions: [String]
	var hasWarnings: Bool {
		hostAccessSummary != nil || !permissions.isEmpty
	}
}

@MainActor
struct ExtensionDetails {
	let icon: NSImage?
	let description: String?
	let requestedPatterns: [String]
	let permissions: [String]
	let accessesAllSites: Bool
	let hasActiveTabOnly: Bool
	let hasOptionsPage: Bool
	let siteAccessPolicy: ExtensionSiteAccessPolicy
}

extension InstalledExtension {
	func matchesHost(_ host: String?) -> Bool {
		guard let host else { return false }
		return chromeID?.lowercased() == host || id.uuidString.lowercased() == host
	}
}

enum ExtensionInstaller {
	static let defaultDownload: ExtensionManager.CRXDownloader = { url in
		guard case let .data(data, _) = try await HTTPSFetcher.fetch(url: url, timeout: 45, maxBytes: ChromeWebStore.maxCRXDownloadBytes) else {
			throw HTTPSFetchError.httpStatus(304)
		}
		guard !data.isEmpty else { throw ExtensionInstallError.emptyDownload }
		return data
	}

	static func verifyAndExtractCRX(_ data: Data, expectedChromeID: String?, to destURL: URL) async throws -> String {
		try await Task.detached(priority: .utility) {
			let verified = try CRX3Verifier.verify(data, expectedExtensionID: expectedChromeID)
			try SafeZipExtractor.extract(zipData: verified.zipData, to: destURL)
			return verified.extensionID
		}.value
	}

	static func copyDirectorySafely(from sourceURL: URL, to destinationURL: URL, maxTotalBytes: UInt64 = 150 * 1024 * 1024) throws {
		let root = sourceURL.resolvingSymlinksInPath().standardizedFileURL
		let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
		guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else {
			throw ManifestNormalizerError.missingManifest
		}
		try MosaicPaths.ensurePrivateDirectory(at: destinationURL)
		let basePath = (try? root.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? root.path(percentEncoded: false)
		let rootPrefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
		var totalBytes: UInt64 = 0

		for case let itemURL as URL in enumerator {
			let rawPath = itemURL.path(percentEncoded: false)
			guard rawPath.hasPrefix(rootPrefix) else { continue }
			let relative = String(rawPath.dropFirst(rootPrefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
			guard !relative.isEmpty else { continue }
			let values = try itemURL.resourceValues(forKeys: Set(keys))
			if values.isSymbolicLink == true {
				throw ExtensionInstallError.symlinkInSourceFolder(relative)
			}
			let targetURL = destinationURL.appending(path: relative)
			if values.isDirectory == true {
				try MosaicPaths.ensurePrivateDirectory(at: targetURL)
			} else if values.isRegularFile == true {
				guard UInt64(max(0, values.fileSize ?? 0)) <= maxTotalBytes - totalBytes else { throw ExtensionInstallError.folderTooLarge }
				let fileData = try Data(contentsOf: itemURL)
				guard UInt64(fileData.count) <= maxTotalBytes - totalBytes else { throw ExtensionInstallError.folderTooLarge }
				totalBytes += UInt64(fileData.count)
				try MosaicPaths.ensurePrivateDirectory(at: targetURL.deletingLastPathComponent())
				try MosaicPaths.writePrivateFile(fileData, to: targetURL)
			}
		}
	}

	/// WebKit 27.2 duplicates content-script injection when overlapping path-level patterns are granted;
	/// collapse to minimal host-level wildcards so every page injects exactly once.
	@MainActor
	static func minimalGrantMatchPatterns(from patterns: Set<WKWebExtension.MatchPattern>) -> [WKWebExtension.MatchPattern] {
		if let all = patterns.first(where: \.matchesAllURLs) {
			return [all]
		}
		var unique: [String: WKWebExtension.MatchPattern] = [:]
		for pattern in patterns {
			let norm = ManifestNormalizer.normalizeHostPermissionPattern(pattern.string)
			guard unique[norm] == nil else { continue }
			let chosen = (norm != pattern.string ? (try? WKWebExtension.MatchPattern(string: norm)) : nil) ?? pattern
			unique[chosen.string] = chosen
		}
		let key: (WKWebExtension.MatchPattern) -> (Int, Int, Int, Int, String) = {
			let host = $0.host ?? ""
			return ($0.matchesAllHosts ? 0 : 1, $0.scheme == "*" ? 0 : 1, host.hasPrefix("*.") ? 0 : 1, host.count, $0.string)
		}
		return unique.values.sorted { key($0) < key($1) }.reduce(into: []) { acc, p in
			if !acc.contains(where: { $0.matches(p) }) {
				acc.append(p)
			}
		}
	}

	@MainActor
	static func requestedSitePatterns(for ext: WKWebExtension?) -> (patterns: [WKWebExtension.MatchPattern], allSites: Bool) {
		guard let ext else { return ([], false) }
		let patterns = minimalGrantMatchPatterns(from: ext.allRequestedMatchPatterns)
		return (patterns, patterns.contains { $0.matchesAllURLs || $0.matchesAllHosts })
	}

	private static let eagerPermissions: Set<String> = [
		"alarms", "contextMenus", "menus", "downloads", "webRequestAuthProvider",
		"declarativeNetRequest", "declarativeNetRequestWithHostAccess", "declarativeNetRequestFeedback",
	]

	/// Collapsed site match patterns on which an extension can load lazily, or `nil` if it needs eager startup.
	@MainActor
	static func lazyActivationPatterns(
		for ext: WKWebExtension,
		record: InstalledExtension,
		requested: (patterns: [WKWebExtension.MatchPattern], allSites: Bool)? = nil
	) -> [WKWebExtension.MatchPattern]? {
		let manifest = ext.manifest
		let declaredPermissions = Set(record.manifestMeta.requiredPermissions)
			.union(record.manifestMeta.compatPermissions)
			.union(ext.requestedPermissions.map(\.rawValue))
		guard let scripts = manifest["content_scripts"] as? [[String: Any]], !scripts.isEmpty,
		      !ext.hasPersistentBackgroundContent, !ext.hasContentModificationRules,
		      manifest["chrome_url_overrides"] == nil,
		      manifest["commands"] == nil, manifest["externally_connectable"] == nil,
		      declaredPermissions.isDisjoint(with: eagerPermissions) else { return nil }

		var csPatterns: Set<WKWebExtension.MatchPattern> = []
		for raw in scripts.flatMap({ $0["matches"] as? [String] ?? [] }) {
			guard let p = try? WKWebExtension.MatchPattern(string: ManifestNormalizer.normalizeHostPermissionPattern(raw)),
			      !p.matchesAllURLs, !p.matchesAllHosts else { return nil }
			csPatterns.insert(p)
		}
		guard !csPatterns.isEmpty else { return nil }

		let (requestedPatterns, allSites) = requested ?? requestedSitePatterns(for: ext)
		if allSites {
			guard !ext.requestedPermissions.contains(.webRequest), !ext.requestedPermissions.contains(.webNavigation) else { return nil }
			return minimalGrantMatchPatterns(from: csPatterns)
		}
		return minimalGrantMatchPatterns(from: csPatterns.union(requestedPatterns))
	}

	@MainActor
	static func makeInstallPrompt(webExtension ext: WKWebExtension, result: ManifestNormalizationResult, fallbackName: String) -> ExtensionInstallPrompt {
		let resolvedName = ext.displayName?.nonEmptyTrimmed ?? result.name.nonEmptyTrimmed ?? fallbackName
		let (patterns, allSites) = requestedSitePatterns(for: ext)
		let hosts = allSites ? [] : Array(Set(patterns.compactMap { $0.host?.nonEmptyTrimmed })).sorted()
		let hostSummary: String? =
			if allSites {
				"Read and change all your data on all websites"
			} else if hosts.count == 1 {
				"Read and change your data on \(hosts[0])"
			} else if (2...3).contains(hosts.count) {
				"Read and change your data on \(hosts.joined(separator: ", "))"
			} else if hosts.count >= 4 {
				"Read and change your data on \(hosts.count) websites"
			} else {
				nil
			}
		return ExtensionInstallPrompt(
			name: resolvedName,
			icon: ext.icon(for: CGSize(width: 96, height: 96)),
			hostAccessSummary: hostSummary,
			hosts: hosts,
			permissions: ManifestNormalizer.permissionDescriptions(for: result.metadata.requiredPermissions)
		)
	}

	static func isNavigableExtensionResource(_ path: String, manifest: [String: Any]) -> Bool {
		let pages = [
			(manifest["options_ui"] as? [String: Any])?["page"] as? String,
			manifest["options_page"] as? String,
			(manifest["side_panel"] as? [String: Any])?["default_path"] as? String,
		].compactMap { $0?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
		if pages.contains(path) {
			return true
		}
		let patterns = (manifest["web_accessible_resources"] as? [Any] ?? []).flatMap { entry -> [String] in
			(entry as? String).map { [$0] } ?? ((entry as? [String: Any])?["resources"] as? [String] ?? [])
		}
		return patterns.contains { fnmatch($0.hasPrefix("/") ? String($0.dropFirst()) : $0, path, 0) == 0 }
	}
}
