import Foundation
import Dependencies

private let jsonStringEncoder: JSONEncoder = {
	let encoder = JSONEncoder()
	encoder.outputFormatting = [.withoutEscapingSlashes]
	return encoder
}()

extension String {
	var trimmed: String {
		trimmingCharacters(in: .whitespacesAndNewlines)
	}

	var nonEmptyTrimmed: String? {
		let t = trimmed; return t.isEmpty ? nil : t
	}

	var isLoopbackHost: Bool {
		let h = lowercased(); return h == "localhost" || h == "127.0.0.1" || h == "::1"
	}

	var isLoopbackOrLocalHost: Bool {
		let h = lowercased(); return h.isEmpty || h.isLoopbackHost || h.hasSuffix(".local")
	}

	var jsonEncoded: String {
		let encoded = (try? jsonStringEncoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
		return encoded.replacing("\u{2028}", with: "\\u2028").replacing("\u{2029}", with: "\\u2029")
	}
}

private let lowercaseHexDigits: [UInt8] = Array("0123456789abcdef".utf8)

extension Sequence where Element == UInt8 {
	var hexString: String {
		var bytes: [UInt8] = []
		bytes.reserveCapacity(underestimatedCount * 2)
		for byte in self {
			bytes.append(lowercaseHexDigits[Int(byte >> 4)])
			bytes.append(lowercaseHexDigits[Int(byte & 0x0F)])
		}
		return String(decoding: bytes, as: UTF8.self)
	}
}

extension URL {
	static let webExtensionScheme = "chrome-extension"
	private static let browserInternalSchemes: Set<String> = [
		"http", "https", "file", "about", "data", "blob", "javascript", "vbscript", webExtensionScheme, "mosaic",
	]

	var isHTTPS: Bool {
		scheme?.lowercased() == "https"
	}

	var isWebExtension: Bool {
		scheme?.lowercased() == Self.webExtensionScheme
	}

	var isHTTPOrHTTPS: Bool {
		let s = scheme?.lowercased(); return s == "http" || s == "https"
	}

	var isExternalAppScheme: Bool {
		guard let s = scheme?.lowercased(), !s.isEmpty else { return false }
		return !Self.browserInternalSchemes.contains(s)
	}

	var strippingFragment: URL {
		guard var c = URLComponents(url: self, resolvingAgainstBaseURL: false), c.percentEncodedFragment != nil else { return self }
		c.percentEncodedFragment = nil
		return c.url ?? self
	}

	var normalizedHost: String? {
		guard let host = host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
		return host
	}

	var isLocalhostHost: Bool {
		guard let raw = normalizedHost else { return false }
		let host = raw.hasSuffix(".") ? String(raw.dropLast()) : raw
		if host.isLoopbackHost || host == "[::1]" || host == "0.0.0.0" {
			return true
		}
		return host.hasSuffix(".localhost") && host.count > ".localhost".count && !host.hasPrefix(".")
	}

	var localhostPortLabel: String? {
		guard isHTTPOrHTTPS, isLocalhostHost, let port, (1...65535).contains(port) else { return nil }
		let isStandard = (scheme?.lowercased() == "https" && port == 443)
			|| (scheme?.lowercased() == "http" && port == 80)
		return isStandard ? nil : ":\(port)"
	}

	func isSameWebExtensionOrigin(as other: URL) -> Bool {
		isWebExtension && other.isWebExtension && normalizedHost == other.normalizedHost
	}

	var originKey: String {
		guard let scheme = scheme?.lowercased() else { return "about:blank" }
		guard let host = normalizedHost else { return "\(scheme):" }
		return port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
	}

	var httpOriginURL: URL? {
		guard isHTTPOrHTTPS, let host = normalizedHost else { return nil }
		var comps = URLComponents()
		comps.scheme = scheme?.lowercased(); comps.host = host; comps.port = port
		return comps.url
	}

	func isContained(in root: URL) -> Bool {
		let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
		let resolved = resolvingSymlinksInPath().standardizedFileURL.path
		let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
		return resolved == rootPath || resolved.hasPrefix(prefix)
	}
}

extension Space {
	var displayLabel: String {
		iconName.isEmpty ? name : "\(iconName) \(name)"
	}

	var theme: SpaceTheme {
		SpaceTheme.resolve(
			tintHex: tintHex,
			accentHex: accentHex,
			gradientHexes: SpaceTheme.parseGradientHexes(gradientHexes)
		)
	}
}

extension TabRecord {
	var displayTitle: String {
		customTitle?.nonEmptyTrimmed ?? title
	}

	var localhostPortLabel: String? {
		URL(string: url)?.localhostPortLabel
	}

	var isPinnedURLDrifted: Bool {
		guard kind == .pinned, let pinnedURL else { return false }
		if url == pinnedURL {
			return false
		}
		return Self.normalizedComparisonURL(url) != Self.normalizedComparisonURL(pinnedURL)
	}

	private static func normalizedComparisonURL(_ raw: String) -> String {
		guard var c = URLComponents(string: raw) else { return raw }
		c.scheme = c.scheme?.lowercased(); c.host = c.host?.lowercased()
		while c.path.hasSuffix("/") {
			c.path.removeLast()
		}
		return c.string ?? raw
	}
}

private enum MosaicStorageRootKey: DependencyKey {
	static let liveValue: URL? = nil
	static let testValue: URL? = nil
}

extension DependencyValues {
	var mosaicStorageRoot: URL? {
		get { self[MosaicStorageRootKey.self] }
		set { self[MosaicStorageRootKey.self] = newValue }
	}
}

enum MosaicPaths: Sendable {
	static var rootURL: URL {
		@Dependency(\.mosaicStorageRoot) var override
		return override ?? URL.applicationSupportDirectory.appending(path: "Mosaic", directoryHint: .isDirectory)
	}

	static func applicationSupportDirectory() throws -> URL {
		let dir = rootURL
		try ensurePrivateDirectory(at: dir)
		return dir
	}

	static func subdirectory(_ name: String) throws -> URL {
		let dir = rootURL.appending(path: name, directoryHint: .isDirectory)
		try ensurePrivateDirectory(at: dir)
		return dir
	}

	static func ensurePrivateDirectory(at url: URL) throws {
		let fm = FileManager.default
		if !fm.fileExists(atPath: url.path) {
			try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
		} else if (try? fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue != 0o700 {
			try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
		}
	}

	static func writePrivateFile(_ data: Data, to url: URL) throws {
		try data.write(to: url, options: [.atomic])
		try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
	}
}

enum HTTPSFetchError: Error, Equatable, LocalizedError, Sendable {
	case nonHTTPS, invalidResponse, httpStatus(Int), responseTooLarge(Int)

	var errorDescription: String? {
		switch self {
			case .nonHTTPS: "Only HTTPS URLs are permitted."
			case .invalidResponse: "Invalid HTTP response."
			case let .httpStatus(code): "HTTP \(code)"
			case let .responseTooLarge(limit): "Download exceeded \(limit / (1024 * 1024)) MB limit."
		}
	}
}

enum HTTPSFetchResult: Equatable, Sendable {
	case notModified
	case data(Data, etag: String?)
}

enum HTTPSFetcher: Sendable {
	private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
		func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
			guard let url = request.url, url.isHTTPS, url.normalizedHost?.isLoopbackOrLocalHost == false else { return nil }
			return request
		}
	}

	private static let redirectGuard = RedirectGuard()

	static func fetch(url: URL, timeout: TimeInterval = 30, maxBytes: Int, etag: String? = nil, accept: String? = nil) async throws -> HTTPSFetchResult {
		guard url.isHTTPS else { throw HTTPSFetchError.nonHTTPS }
		var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
		if let etag, !etag.isEmpty {
			request.setValue(etag, forHTTPHeaderField: "If-None-Match")
		}
		if let accept {
			request.setValue(accept, forHTTPHeaderField: "Accept")
		}
		let (data, response) = try await URLSession.shared.data(for: request, delegate: redirectGuard)
		guard let http = response as? HTTPURLResponse else { throw HTTPSFetchError.invalidResponse }
		guard http.url?.isHTTPS == true, http.url?.normalizedHost?.isLoopbackOrLocalHost == false else { throw HTTPSFetchError.nonHTTPS }
		if http.statusCode == 304 {
			return .notModified
		}
		guard (200...299).contains(http.statusCode) else { throw HTTPSFetchError.httpStatus(http.statusCode) }
		guard data.count <= maxBytes else { throw HTTPSFetchError.responseTooLarge(maxBytes) }
		return .data(data, etag: http.value(forHTTPHeaderField: "ETag"))
	}
}

struct SearchEngine: Equatable, Hashable, Sendable, Identifiable {
	var id: String
	var name: String
	var searchTemplate: String
	var suggestTemplate: String?

	static let builtIn: [SearchEngine] = [
		SearchEngine(id: "google", name: "Google", searchTemplate: "https://www.google.com/search?q={query}", suggestTemplate: "https://suggestqueries.google.com/complete/search?client=firefox&q={query}"),
		SearchEngine(id: "duckduckgo", name: "DuckDuckGo", searchTemplate: "https://duckduckgo.com/?q={query}", suggestTemplate: "https://duckduckgo.com/ac/?q={query}&type=list"),
		SearchEngine(id: "bing", name: "Bing", searchTemplate: "https://www.bing.com/search?q={query}", suggestTemplate: "https://api.bing.com/osjson.aspx?query={query}"),
		SearchEngine(id: "kagi", name: "Kagi", searchTemplate: "https://kagi.com/search?q={query}", suggestTemplate: "https://kagi.com/api/autosuggest?q={query}"),
		SearchEngine(id: "ecosia", name: "Ecosia", searchTemplate: "https://www.ecosia.org/search?q={query}", suggestTemplate: "https://ac.ecosia.org/autocomplete?q={query}&type=list"),
		SearchEngine(id: "startpage", name: "Startpage", searchTemplate: "https://www.startpage.com/do/search?q={query}", suggestTemplate: "https://www.startpage.com/osuggestions?q={query}"),
		SearchEngine(id: "perplexity", name: "Perplexity", searchTemplate: "https://www.perplexity.ai/search?q={query}", suggestTemplate: nil),
	]

	static let google = builtIn[0]
	static let duckDuckGo = builtIn[1]
	static let kagi = builtIn[3]

	static func byID(_ id: String) -> SearchEngine {
		builtIn.first { $0.id == id } ?? .google
	}

	var homeURL: URL {
		URL(string: searchTemplate)?.httpOriginURL ?? URL(string: "https://www.google.com")!
	}

	private static let queryValueAllowed: CharacterSet = {
		var allowed = CharacterSet.urlQueryAllowed
		allowed.remove(charactersIn: "+&=?/#")
		return allowed
	}()

	static func expandTemplate(_ template: String, query: String) -> URL? {
		guard let encoded = query.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) else { return nil }
		return URL(string: template.replacing("{query}", with: encoded))
	}

	func searchURL(for query: String) -> URL? {
		Self.expandTemplate(searchTemplate, query: query)
	}

	func suggestURL(for query: String) -> URL? {
		suggestTemplate.flatMap { Self.expandTemplate($0, query: query) }
	}
}

enum URLResolver: Sendable {
	static func hasExplicitScheme(_ lowered: String) -> Bool {
		lowered.hasPrefix("http://") || lowered.hasPrefix("https://") || lowered.hasPrefix("file://") || lowered.hasPrefix("about:")
	}

	private static func isLoopback(_ lowered: String) -> Bool {
		lowered == "localhost" || lowered.hasPrefix("localhost:") || lowered.hasPrefix("localhost/")
			|| lowered.hasPrefix("127.0.0.1") || lowered.hasPrefix("[::1]")
	}

	static func stripWWW(_ host: String) -> String {
		host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
	}

	static func directURL(for raw: String) -> URL? {
		let trimmed = raw.trimmed
		guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
		let lowered = trimmed.lowercased()
		if hasExplicitScheme(lowered) {
			return URL(string: trimmed)
		}
		if isLoopback(lowered) {
			return URL(string: "http://" + trimmed)
		}
		return looksLikeDomainOrIP(trimmed) ? URL(string: "https://" + trimmed) : nil
	}

	private static func looksLikeDomainOrIP(_ trimmed: String) -> Bool {
		guard trimmed.contains("."), !trimmed.hasPrefix("."), !trimmed.hasSuffix(".") else { return false }
		let hostPart = trimmed.split(separator: "/", maxSplits: 1).first ?? trimmed[...]
		let bareHost: Substring
		if let colon = hostPart.firstIndex(of: ":") {
			let portPart = hostPart[hostPart.index(after: colon)...]
			guard portPart.allSatisfy(\.isNumber), let port = Int(portPart), (1...65535).contains(port) else { return false }
			bareHost = hostPart[..<colon]
		} else {
			bareHost = hostPart
		}
		let parts = bareHost.split(separator: ".")
		guard parts.count >= 2 else { return false }
		if let tld = parts.last, tld.count >= 2, tld.allSatisfy(\.isLetter) {
			return true
		}
		return parts.count == 4 && parts.allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
	}

	static func externalSchemeURL(for raw: String) -> URL? {
		let trimmed = raw.trimmed
		guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace), trimmed.last != ":",
		      directURL(for: trimmed) == nil,
		      let url = URL(string: trimmed), url.isExternalAppScheme else { return nil }
		return url
	}

	static func looksLikeURL(_ raw: String) -> Bool {
		directURL(for: raw) != nil
	}

	static func resolve(_ raw: String, searchEngine: SearchEngine = .google) -> URL? {
		let trimmed = raw.trimmed
		guard !trimmed.isEmpty else { return nil }
		return directURL(for: trimmed) ?? searchEngine.searchURL(for: trimmed)
	}

	static func displayHost(for urlString: String) -> String {
		guard let url = URL(string: urlString) else { return urlString }
		if url.isFileURL {
			return url.lastPathComponent
		}
		if url.scheme?.lowercased() == "data" {
			return urlString.lowercased().hasPrefix("data:image/") ? "Image" : "Data"
		}
		return url.host(percentEncoded: false).map(stripWWW) ?? urlString
	}

	static func cleanDisplayURL(_ url: URL) -> String {
		if url.isFileURL {
			return url.lastPathComponent
		}
		guard let host = url.host(percentEncoded: false) else { return url.absoluteString }
		let port = url.port.map { ":\($0)" } ?? ""
		let path = url.path(percentEncoded: false)
		return stripWWW(host) + port + (path == "/" ? "" : path) + (url.query.map { "?\($0)" } ?? "")
	}

	static func resolvedTitle(_ title: String?, for url: URL) -> String {
		title?.nonEmptyTrimmed ?? displayHost(for: url.absoluteString)
	}

	static func monogram(for urlString: String, title: String? = nil) -> String? {
		let candidate = displayHost(for: urlString).nonEmptyTrimmed ?? title?.nonEmptyTrimmed
		return candidate?.first(where: { $0.isLetter || $0.isNumber }).map { String($0).uppercased() }
	}
}

struct SpaceTheme: Equatable, Hashable, Sendable, Identifiable {
	struct Page: Equatable, Hashable, Sendable, Identifiable {
		let id: String
		let name: String
		let presets: [SpaceTheme]
	}

	var id: String
	var name: String
	var tintHex: String
	var accentHex: String
	var gradientHexes: [String] = []

	init(id: String, name: String, tintHex: String, accentHex: String? = nil, gradientHexes: [String] = []) {
		self.id = id
		self.name = name
		self.tintHex = tintHex
		self.accentHex = accentHex ?? Self.derivedAccentHex(for: tintHex)
		self.gradientHexes = gradientHexes
	}

	var swatchHexes: [String] {
		gradientHexes.count >= 2 ? gradientHexes : [tintHex]
	}

	var encodedGradientHexes: String? {
		gradientHexes.count >= 2 ? gradientHexes.joined(separator: ",") : nil
	}

	var isDark: Bool {
		guard let rgb = Self.parseHexRGB(tintHex) else { return true }
		return Self.isDarkRGB(r: rgb.r, g: rgb.g, b: rgb.b)
	}

	private static func singlePage(id: String, name: String, items: [(String, String)]) -> Page {
		Page(
			id: id,
			name: name,
			presets: items.enumerated().map { index, item in
				SpaceTheme(id: "\(id)-\(index + 1)", name: item.0, tintHex: item.1)
			}
		)
	}

	private static func gradientPage(id: String, name: String, items: [(String, [String])]) -> Page {
		Page(
			id: id,
			name: name,
			presets: items.enumerated().map { index, item in
				SpaceTheme(id: "\(id)-\(index + 1)", name: item.0, tintHex: item.1[0], gradientHexes: item.1)
			}
		)
	}

	static let presetPages: [Page] = [
		singlePage(id: "brand", name: "Brand", items: [
			("Cream", "#F2EAE4"),
			("Pink", "#F29BBB"),
			("Plum", "#A6729D"),
			("Coral", "#F25E6B"),
			("Tangerine", "#FF8558"),
			("Sunflower", "#F8D558"),
			("Mint", "#34E895"),
			("Sky", "#6CBAD9"),
			("Slate", "#666789"),
		]),
		gradientPage(id: "analogous", name: "Analogous", items: [
			("Cream Blend", ["#F2EAE4", "#EFF1E3", "#F3E4E7"]),
			("Pink Blend", ["#F29BBB", "#EFB19B", "#EE9BEA"]),
			("Plum Blend", ["#A6729D", "#A6727F", "#8A73A1"]),
			("Coral Blend", ["#F25E6B", "#EAAF5A", "#F25EC3"]),
			("Tangerine Blend", ["#FF8558", "#F0E941", "#FF5597"]),
			("Sunflower Blend", ["#F8D558", "#A4F454", "#FF7567"]),
			("Mint Blend", ["#34E895", "#38E5E7", "#7BE762"]),
			("Sky Blend", ["#6CBAD9", "#7F7EDC", "#5CD8B8"]),
			("Slate Blend", ["#666789", "#7F6589", "#607D88"]),
		]),
		singlePage(id: "pastel", name: "Pastel", items: [
			("Porcelain", "#FEFBFA"),
			("Blush", "#FFE9F3"),
			("Lilac", "#F1D1EC"),
			("Rose", "#FFCBD1"),
			("Peach", "#FFE0D3"),
			("Butter", "#FFF9E5"),
			("Honeydew", "#DEFDEB"),
			("Ice", "#DCF3FC"),
			("Periwinkle", "#C5C6E5"),
		]),
		singlePage(id: "drab", name: "Drab", items: [
			("Aubergine", "#4E3A5A"),
			("Mulberry", "#693558"),
			("Terracotta", "#8F4042"),
			("Ochre", "#B16D40"),
			("Mustard", "#D7B35D"),
			("Olive", "#CDCCA4"),
			("Sage", "#7AA982"),
			("Forest", "#226149"),
			("Navy", "#26456B"),
		]),
		Page(
			id: "greyscale",
			name: "Greyscale",
			presets: [
				SpaceTheme(id: "greyscale-1", name: "White", tintHex: "#FFFFFF"),
				SpaceTheme(id: "greyscale-2", name: "Silver", tintHex: "#E6E6E6"),
				SpaceTheme(id: "greyscale-3", name: "Fog", tintHex: "#CCCCCC"),
				SpaceTheme(id: "greyscale-4", name: "Ash", tintHex: "#B3B3B3"),
				SpaceTheme(id: "greyscale-5", name: "Grey", tintHex: "#808080"),
				SpaceTheme(id: "greyscale-6", name: "Pewter", tintHex: "#666666"),
				SpaceTheme(id: "greyscale-7", name: "Graphite", tintHex: "#333333"),
				.default,
				.incognito,
			]
		),
	]

	static let `default` = SpaceTheme(id: "greyscale-8", name: "Charcoal", tintHex: "#1A1A1A")
	static let incognito = SpaceTheme(id: "greyscale-9", name: "Black", tintHex: "#000000")
	static let presets: [SpaceTheme] = presetPages.flatMap(\.presets)

	static func pageIndex(for theme: SpaceTheme) -> Int? {
		presetPages.firstIndex { page in page.presets.contains { $0.id == theme.id } }
	}

	static func parseHexRGB(_ hex: String) -> (r: Double, g: Double, b: Double)? {
		var cleaned = hex.trimmed
		if cleaned.hasPrefix("#") {
			cleaned.removeFirst()
		}
		guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
		return (Double((value >> 16) & 0xFF) / 255.0, Double((value >> 8) & 0xFF) / 255.0, Double(value & 0xFF) / 255.0)
	}

	static func sidebarTextStyle(r: Double, g: Double, b: Double) -> (isDark: Bool, text: (r: Double, g: Double, b: Double)) {
		func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
			func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
			return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
		}
		func contrast(_ a: Double, _ b: Double) -> Double {
			(max(a, b) + 0.05) / (min(a, b) + 0.05)
		}
		func hslToRGB(h: Double, s: Double, l: Double) -> (Double, Double, Double) {
			let c = (1 - abs(2 * l - 1)) * s
			let x = c * (1 - abs((h * 6).truncatingRemainder(dividingBy: 2) - 1))
			let m = l - c / 2
			let (r1, g1, b1): (Double, Double, Double) = switch Int(h * 6) % 6 {
				case 0: (c, x, 0)
				case 1: (x, c, 0)
				case 2: (0, c, x)
				case 3: (0, x, c)
				case 4: (x, 0, c)
				default: (c, 0, x)
			}
			return (r1 + m, g1 + m, b1 + m)
		}

		let (r, g, b) = (min(max(r, 0), 1), min(max(g, 0), 1), min(max(b, 0), 1))
		let baseLum = luminance(r, g, b)
		var shaded = (r, g, b)
		if baseLum > 0.10 {
			let hi = max(r, g, b), lo = min(r, g, b), d = hi - lo
			let l = (hi + lo) / 2
			let s = d == 0 ? 0 : d / (1 - abs(2 * l - 1))
			let rawH = d == 0 ? 0
				: hi == r ? (g - b) / d + (g < b ? 6 : 0)
				: hi == g ? (b - r) / d + 2
				: (r - g) / d + 4
			let h = rawH / 6
			var (loL, hiL) = (0.0, l)
			for _ in 0..<10 {
				let mid = (loL + hiL) / 2
				let candidate = hslToRGB(h: h, s: s, l: mid)
				if luminance(candidate.0, candidate.1, candidate.2) > 0.10 {
					hiL = mid
				} else {
					loL = mid
					shaded = candidate
				}
			}
		}

		let darkText = (r: 0.30 * shaded.0, g: 0.30 * shaded.1, b: 0.30 * shaded.2)
		let lightText = (r: 0.85 + 0.15 * shaded.0, g: 0.85 + 0.15 * shaded.1, b: 0.85 + 0.15 * shaded.2)
		let isDark = contrast(baseLum, luminance(lightText.r, lightText.g, lightText.b))
			>= contrast(baseLum, luminance(darkText.r, darkText.g, darkText.b))
		return (isDark, isDark ? lightText : darkText)
	}

	static func isDarkRGB(r: Double, g: Double, b: Double) -> Bool {
		sidebarTextStyle(r: r, g: g, b: b).isDark
	}

	static func formatHexRGB(r: Double, g: Double, b: Double) -> String {
		func byte(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255.0).rounded()) }
		return String(format: "#%02X%02X%02X", byte(r), byte(g), byte(b))
	}

	static func derivedAccentHex(for tintHex: String) -> String {
		guard let rgb = parseHexRGB(tintHex) else { return "#A1A1AA" }
		let isDark = isDarkRGB(r: rgb.r, g: rgb.g, b: rgb.b)
		let target = isDark ? 1.0 : 0.0
		let mix = isDark ? 0.55 : 0.45
		return formatHexRGB(
			r: rgb.r + (target - rgb.r) * mix,
			g: rgb.g + (target - rgb.g) * mix,
			b: rgb.b + (target - rgb.b) * mix
		)
	}

	private static func normalizeHex(_ hex: String) -> String? {
		let upper = hex.trimmed.uppercased()
		let prefixed = upper.hasPrefix("#") ? upper : "#\(upper)"
		return parseHexRGB(prefixed) != nil ? prefixed : nil
	}

	static func parseGradientHexes(_ encoded: String?) -> [String] {
		guard let encoded, !encoded.isEmpty else { return [] }
		let parsed = encoded.split(separator: ",").compactMap { normalizeHex(String($0)) }
		return parsed.count >= 2 ? parsed : []
	}

	static func resolve(tintHex: String, accentHex: String? = nil, gradientHexes: [String] = []) -> SpaceTheme {
		let normalizedGradient = gradientHexes.compactMap(normalizeHex)
		let validGradient = normalizedGradient.count >= 2 ? normalizedGradient : []
		guard let normalizedTint = normalizeHex(tintHex) ?? validGradient.first else { return .default }
		let normalizedAccent = accentHex.flatMap(normalizeHex)
		if let preset = presets.first(where: {
			$0.tintHex == normalizedTint
				&& $0.gradientHexes == validGradient
				&& (normalizedAccent == nil || $0.accentHex == normalizedAccent)
		}) {
			return preset
		}
		let resolvedAccent = normalizedAccent ?? derivedAccentHex(for: normalizedTint)
		let idSuffix = validGradient.isEmpty ? normalizedTint : validGradient.joined(separator: ",")
		return SpaceTheme(
			id: "custom:\(idSuffix)",
			name: "Custom",
			tintHex: normalizedTint,
			accentHex: resolvedAccent,
			gradientHexes: validGradient
		)
	}
}

enum TabKind: String, Equatable, Hashable, Sendable { case favorite, pinned, today, agent }

enum TabSleepState: String, Equatable, Hashable, Sendable {
	case cold, active, warm, suspended, hibernated
	var isLive: Bool {
		self == .active || self == .warm || self == .suspended
	}
}

struct MediaMetadata: Equatable, Hashable, Sendable {
	var title: String
	var artist: String?
	var album: String?
}

struct NowPlayingTrack: Equatable, Hashable, Sendable {
	var tabID: UUID
	var title: String
	var artist: String?
	var album: String?
	var isPlaying = true
	var isMuted = false
	var canTogglePictureInPicture = false
	var isPictureInPicture = false
}

enum DownloadStatus: Equatable, Hashable, Sendable { case inProgress, completed, failed(String), cancelled }

struct DownloadItem: Equatable, Identifiable, Sendable {
	var id: Int
	var sourceURL: URL
	var filename: String
	var destinationURL: URL?
	var mimeType: String?
	var bytesWritten: Int64 = 0
	var totalBytes: Int64 = -1
	var status: DownloadStatus = .inProgress
	var sourceTabID: UUID? = nil
	var sourceProfileID: UUID? = nil
	var isPrivate = false
	var startedAt = Date()
	var endedAt: Date?
}

struct WebAuthChallengeInfo: Equatable, Sendable {
	let requestID: String
	let url: URL
	let scheme: String
	let realm: String
	let host: String
	let port: Int
	let isProxy: Bool
	let isMainFrame: Bool
}

enum WebAuthChallengeResponse: Equatable, Sendable {
	case defaultHandling, cancel, credential(username: String, password: String)
}

struct TabRowIndicator: Equatable, Sendable {
	var isLive = false
	var isAudioPlaying = false
	var isResponsive = true
	var hasMediaCapture = false
}

struct AgentTabActivity: Equatable, Sendable {
	static let activeWindow: TimeInterval = 15

	var status: String
	var updatedAt: Date
	var inFlightCount: Int
	var agentName: String?

	func isAtWork(at now: Date = .now) -> Bool {
		inFlightCount > 0 || now.timeIntervalSince(updatedAt) < Self.activeWindow
	}
}

struct TabRuntimeState: Equatable, Sendable {
	var isAudioPlaying = false
	var isPictureInPicture = false
	var canTogglePictureInPicture = false
	var hasActiveMediaCapture = false
	var isProcessResponsive = true
	var sleepState: TabSleepState = .cold
	var nowPlaying: MediaMetadata?

	var rowIndicator: TabRowIndicator {
		TabRowIndicator(isLive: sleepState.isLive, isAudioPlaying: isAudioPlaying, isResponsive: isProcessResponsive, hasMediaCapture: hasActiveMediaCapture)
	}

	mutating func clearMediaState() {
		isAudioPlaying = false; isPictureInPicture = false; canTogglePictureInPicture = false; nowPlaying = nil
	}
}
