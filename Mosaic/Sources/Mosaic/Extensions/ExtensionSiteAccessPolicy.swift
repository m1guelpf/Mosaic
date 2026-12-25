import WebKit
import Foundation

extension WKWebExtensionContext.PermissionStatus {
	var isDenied: Bool { self == .deniedExplicitly || self == .deniedImplicitly }
}

struct ExtensionSiteAccessPolicy: Codable, Equatable, Hashable, Sendable {
	private typealias Pattern = WKWebExtension.MatchPattern

	enum Mode: String, Codable, Hashable, Sendable { case allAllowed, onClick, specificSites }
	private enum CodingKeys: String, CodingKey { case mode, allowedPatterns, optionalHosts }

	var mode: Mode = .allAllowed
	var allowedPatterns: [String] = []
	var optionalHosts: [String: Bool] = [:]

	init(mode: Mode = .allAllowed, allowedPatterns: [String] = [], optionalHosts: [String: Bool] = [:]) {
		self.mode = mode
		self.allowedPatterns = allowedPatterns
		self.optionalHosts = optionalHosts
	}

	init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		mode = try container.decodeIfPresent(Mode.self, forKey: .mode) ?? .allAllowed
		allowedPatterns = try container.decodeIfPresent([String].self, forKey: .allowedPatterns) ?? []
		optionalHosts = try container.decodeIfPresent([String: Bool].self, forKey: .optionalHosts) ?? [:]
	}

	func isAllowed(_ pattern: String) -> Bool {
		mode == .allAllowed || (mode == .specificSites && allowedPatterns.contains(pattern))
	}

	mutating func setAllowAll(_ allowAll: Bool) {
		mode = allowAll ? .allAllowed : .specificSites
		allowedPatterns = []
	}

	mutating func setPattern(_ pattern: String, allowed: Bool, among requested: [String]) {
		let selected = requested.filter { $0 == pattern ? allowed : isAllowed($0) }
		if selected.count == requested.count {
			mode = .allAllowed
			allowedPatterns = []
		} else {
			mode = .specificSites
			allowedPatterns = selected
		}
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
		guard let pattern = try? Pattern(string: candidate),
		      !pattern.matchesAllURLs, !pattern.matchesAllHosts, let host = pattern.host, !host.isEmpty else { return nil }
		return pattern.string
	}

	@MainActor
	func allowsAutomaticAccess(to url: URL) -> Bool {
		switch mode {
			case .allAllowed: true
			case .onClick: false
			case .specificSites:
				allowedPatterns.contains { (try? Pattern(string: $0))?.matches(url) == true }
		}
	}

	@MainActor
	func resolvedHostPermissions(for ext: WKWebExtension) -> (grants: Set<WKWebExtension.MatchPattern>, denials: Set<WKWebExtension.MatchPattern>) {
		let requested = ExtensionInstaller.requestedSitePatterns(for: ext).patterns
		switch mode {
			case .onClick:
				return ([], [])

			case .specificSites:
				var grants = Set<Pattern>()
				for site in allowedPatterns {
					guard let selection = try? Pattern(string: site) else { continue }
					if requested.contains(where: { $0.matches(selection) }) {
						grants.insert(selection)
						continue
					}
					// A site entered without a scheme can include both HTTP and HTTPS.
					guard selection.scheme == "*", let host = selection.host else { continue }
					for scheme in ["http", "https"] {
						guard let pattern = try? Pattern(scheme: scheme, host: host, path: selection.path ?? "/*"),
						      requested.contains(where: { $0.matches(pattern) }) else { continue }
						grants.insert(pattern)
					}
				}
				return (grants, [])

			case .allAllowed:
				var grants = Set(requested)
				var denials = Set<Pattern>()
				var addedOptional = false
				for (site, granted) in optionalHosts {
					guard let pattern = try? Pattern(string: site),
					      ext.optionalPermissionMatchPatterns.contains(where: { $0.matches(pattern) }) else { continue }
					if granted {
						grants.insert(pattern)
						addedOptional = true
					} else {
						denials.insert(pattern)
						grants.remove(pattern)
					}
				}
				if addedOptional {
					grants = Set(ExtensionInstaller.minimalGrantMatchPatterns(from: grants))
				}
				return (grants, denials)
		}
	}

	@MainActor
	static func optionalHostDecisions(in context: WKWebExtensionContext) -> [String: Bool] {
		let ext = context.webExtension
		let optional = ext.optionalPermissionMatchPatterns
		guard !optional.isEmpty else { return [:] }
		var decisions: [String: Bool] = [:]
		for pattern in context.grantedPermissionMatchPatterns.keys
		where optional.contains(where: { $0.matches(pattern) })
			&& !ext.allRequestedMatchPatterns.contains(where: { $0.matches(pattern) })
		{
			decisions[pattern.string] = true
		}
		for pattern in context.deniedPermissionMatchPatterns.keys where optional.contains(where: { $0.matches(pattern) }) {
			decisions[pattern.string] = false
		}
		return decisions
	}
}
