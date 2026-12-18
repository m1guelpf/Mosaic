import os
import AppKit
import WebKit
import SwiftUI
import WebKitSPI
import Foundation
import Translation
import NaturalLanguage

// MARK: - State

enum PageTranslationState: Equatable, Sendable {
	case none
	case available(source: Locale.Language, suggestedTarget: Locale.Language)
	case translating(source: Locale.Language, target: Locale.Language)
	case translated(source: Locale.Language, target: Locale.Language)

	var isVisibleInAddressBar: Bool {
		self != .none
	}

	var isActive: Bool {
		switch self { case .translating, .translated: true; default: false }
	}

	var isTranslating: Bool {
		if case .translating = self {
			true
		} else {
			false
		}
	}

	var languages: (source: Locale.Language, target: Locale.Language)? {
		switch self {
			case .none: nil
			case let .available(source, target), let .translating(source, target), let .translated(source, target): (source, target)
		}
	}

	var addressBarTitle: String? {
		switch self {
			case .none: nil
			case .available: "Translation Available"
			case .translating: "Translating…"
			case .translated: "Translated"
		}
	}

	var contextMenuTitle: String? {
		switch self {
			case .none: nil
			case let .available(_, target): "Translate to \(target.translationDisplayName())"
			case .translating, .translated: "Use Original"
		}
	}
}

// MARK: - Language Helpers

extension Locale.Language {
	var translationGroupKey: String {
		let code = languageCode?.identifier.lowercased() ?? minimalIdentifier.lowercased()
		if code == "zh" {
			let script = script?.identifier
				?? (["TW", "HK", "MO"].contains(region?.identifier.uppercased() ?? "") ? "Hant" : "Hans")
			return "zh-\(script)"
		}
		return (code == "no" || code == "nb") ? "nb" : code
	}

	func matchesTranslationGroup(_ other: Locale.Language) -> Bool {
		translationGroupKey == other.translationGroupKey
	}

	func translationDisplayName(in locale: Locale = .current) -> String {
		let raw = locale.localizedString(forIdentifier: translationGroupKey) ?? minimalIdentifier
		return raw.first.map { $0.uppercased() + raw.dropFirst() } ?? raw
	}

	fileprivate var translationCanonicalPriority: Int {
		switch (translationGroupKey, minimalIdentifier.lowercased()) {
			case ("zh-Hans", "zh"), ("zh-Hant", "zh-tw"), ("ar", "ar-sa"): 0
			default: region == nil ? 1 : 2
		}
	}
}

@MainActor
enum TranslationLanguages {
	enum Strategy: Sendable {
		case lowLatency, highFidelity
		var value: TranslationSession.Strategy {
			self == .lowLatency ? .lowLatency : .highFidelity
		}
	}

	private(set) static var cachedSupported: [Locale.Language] = []

	private nonisolated static func fetchSupported() async -> [Locale.Language] {
		await LanguageAvailability().supportedLanguages
	}

	nonisolated static func availabilityStatus(
		from source: Locale.Language,
		to target: Locale.Language,
		strategy: Strategy = .highFidelity
	) async -> LanguageAvailability.Status {
		await LanguageAvailability(preferredStrategy: strategy.value).status(from: source, to: target)
	}

	static func supported() async -> [Locale.Language] {
		if !cachedSupported.isEmpty {
			return cachedSupported
		}
		let languages = await fetchSupported()
		cachedSupported = languages
		return languages
	}

	private nonisolated static func deduplicatedByGroup(from supported: [Locale.Language]) -> [String: Locale.Language] {
		var byGroup: [String: Locale.Language] = [:]
		for lang in supported {
			let group = lang.translationGroupKey
			if let existing = byGroup[group],
			   (existing.translationCanonicalPriority, existing.minimalIdentifier.lowercased())
			   <= (lang.translationCanonicalPriority, lang.minimalIdentifier.lowercased())
			{
				continue
			}
			byGroup[group] = lang
		}
		return byGroup
	}

	nonisolated static func canonicalSupported(_ candidate: Locale.Language, in supported: [Locale.Language]) -> Locale.Language? {
		guard !supported.isEmpty else { return nil }
		let id = candidate.minimalIdentifier.lowercased()
		return supported.first { $0.minimalIdentifier.lowercased() == id }
			?? deduplicatedByGroup(from: supported)[candidate.translationGroupKey]
			?? supported.first { $0.isEquivalent(to: candidate) }
	}

	nonisolated static func menuLanguages(
		from supported: [Locale.Language],
		excluding source: Locale.Language? = nil,
		preferredIdentifiers: [String] = Locale.preferredLanguages,
		locale: Locale = .current
	) -> (preferred: [Locale.Language], others: [Locale.Language]) {
		let sourceGroup = source?.translationGroupKey
		let preferredGroups = Set(preferredIdentifiers.map { Locale.Language(identifier: $0).translationGroupKey })
		let sorted = deduplicatedByGroup(from: supported).values
			.filter { $0.translationGroupKey != sourceGroup }
			.sorted { $0.translationDisplayName(in: locale).localizedStandardCompare($1.translationDisplayName(in: locale)) == .orderedAscending }
		return (
			sorted.filter { preferredGroups.contains($0.translationGroupKey) },
			sorted.filter { !preferredGroups.contains($0.translationGroupKey) }
		)
	}

	nonisolated static func preferredTarget(
		excluding source: Locale.Language,
		preferredIdentifiers: [String] = Locale.preferredLanguages,
		supported: [Locale.Language]
	) -> Locale.Language? {
		let candidates = preferredIdentifiers.map(Locale.Language.init(identifier:)) + [Locale.Language(identifier: "en")]
		for candidate in candidates {
			if let match = canonicalSupported(candidate, in: supported), !match.matchesTranslationGroup(source) {
				return match
			}
		}
		return supported.first { !$0.matchesTranslationGroup(source) }
	}

	nonisolated static func isPreferredUserLanguage(_ source: Locale.Language, preferredIdentifiers: [String] = Locale.preferredLanguages) -> Bool {
		preferredIdentifiers.contains { Locale.Language(identifier: $0).matchesTranslationGroup(source) }
	}

	nonisolated static func detectLanguage(htmlLang: String?, sampleText: String) -> Locale.Language? {
		let sample = sampleText.trimmingCharacters(in: .whitespacesAndNewlines)
		let letters = sample.unicodeScalars.count { CharacterSet.letters.contains($0) }
		var nlCandidate: (lang: Locale.Language, confidence: Double)?
		if letters >= 12 {
			let recognizer = NLLanguageRecognizer()
			recognizer.processString(sample)
			if let (nlLang, conf) = recognizer.languageHypotheses(withMaximum: 1).first, nlLang != .undetermined {
				nlCandidate = (Locale.Language(identifier: nlLang.rawValue), conf)
			}
		}
		if let nlCandidate, letters >= 24, nlCandidate.confidence >= 0.65 {
			return nlCandidate.lang
		}
		if let rawLang = htmlLang?.nonEmptyTrimmed {
			let parsed = Locale.Language(identifier: rawLang)
			if parsed.languageCode != nil {
				return parsed
			}
		}
		return (nlCandidate?.confidence ?? 0) >= 0.45 ? nlCandidate?.lang : nil
	}
}

// MARK: - Token <-> AttributedString Codec

enum MosaicTokenIDAttribute: AttributedStringKey {
	typealias Value = String
	static let name = "MosaicTMTokenID"
}

private extension MosaicTextManipulationToken {
	func replacingContent(_ content: String) -> MosaicTextManipulationToken {
		MosaicTextManipulationToken(identifier: identifier, content: content, isExcluded: false, isVisible: isVisible, tagName: tagName)
	}
}

private extension MosaicTextManipulationItem {
	func replacingTokens(_ tokens: [MosaicTextManipulationToken]) -> MosaicTextManipulationItem {
		MosaicTextManipulationItem(identifier: identifier, tokens: tokens, isSubframe: isSubframe, isCrossSiteSubframe: isCrossSiteSubframe)
	}
}

enum TextManipulationCodec: Sendable {
	private static let inlineTags: Set<String> = [
		"A", "STRONG", "B", "EM", "I", "U", "MARK", "SPAN", "CODE", "KBD", "SAMP", "VAR", "S", "DEL", "INS", "ABBR", "CITE", "Q", "SMALL", "SUB", "SUP",
	]

	static func plainToken(for item: MosaicTextManipulationItem) -> MosaicTextManipulationToken? {
		var single: MosaicTextManipulationToken?
		for token in item.tokens where !token.content.isEmpty {
			guard single == nil, !token.isExcluded else { return nil }
			single = token
		}
		guard let single, single.content.unicodeScalars.contains(where: CharacterSet.letters.contains) else { return nil }
		return single
	}

	static func plainCompletion(for item: MosaicTextManipulationItem, token: MosaicTextManipulationToken, translatedText: String) -> MosaicTextManipulationItem {
		item.replacingTokens([token.replacingContent(translatedText)])
	}

	static func encode(_ item: MosaicTextManipulationItem) -> AttributedString? {
		var hasLetters = false
		var result = AttributedString()
		for token in item.tokens where !token.content.isEmpty {
			if !token.isExcluded, token.content.unicodeScalars.contains(where: CharacterSet.letters.contains) {
				hasLetters = true
			}
			var part = AttributedString(token.content)
			part[MosaicTokenIDAttribute.self] = token.identifier
			if token.isExcluded {
				part.skipsTranslation = true
			}
			result.append(part)
		}
		return hasLetters && !result.characters.isEmpty ? result : nil
	}

	static func decode(_ translated: AttributedString?, fallbackText: String = "", original: MosaicTextManipulationItem) -> [MosaicTextManipulationToken] {
		guard let translated else {
			return original.tokens.first.map { [$0.replacingContent(fallbackText)] } ?? []
		}

		let originalByID = Dictionary(original.tokens.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
		var merged: [(id: String, text: String, excluded: Bool)] = []
		var pendingPrefix = ""

		for run in translated.runs {
			let text = String(translated[run.range].characters)
			guard !text.isEmpty else { continue }
			guard let id = run[MosaicTokenIDAttribute.self] else {
				if let last = merged.indices.last, !merged[last].excluded {
					merged[last].text += text
				} else {
					pendingPrefix += text
				}
				continue
			}
			let excluded = run.skipsTranslation == true || (originalByID[id]?.isExcluded ?? false)
			if let last = merged.indices.last, merged[last].id == id {
				merged[last].text += pendingPrefix + text
				pendingPrefix = ""
			} else {
				if excluded, !pendingPrefix.isEmpty, let last = merged.indices.last, !merged[last].excluded {
					merged[last].text += pendingPrefix
					pendingPrefix = ""
				}
				merged.append((id, excluded ? text : pendingPrefix + text, excluded))
				if !excluded {
					pendingPrefix = ""
				}
			}
		}

		if !pendingPrefix.isEmpty {
			if let last = merged.indices.last {
				merged[last].text += pendingPrefix
			} else if let first = original.tokens.first {
				merged.append((first.identifier, pendingPrefix, first.isExcluded))
			}
		}

		// Shift stray boundary whitespace absorbed by inline elements (e.g. <a>) to adjacent container text.
		let isInline: (String?) -> Bool = { $0.map { inlineTags.contains($0.uppercased()) } ?? false }
		for i in merged.indices where !merged[i].excluded {
			guard let orig = originalByID[merged[i].id], isInline(orig.tagName), merged[i].text.count > 1 else { continue }
			if merged[i].text.hasSuffix(" "), orig.content.last?.isWhitespace != true,
			   i + 1 < merged.count, !merged[i + 1].excluded, !isInline(originalByID[merged[i + 1].id]?.tagName)
			{
				merged[i].text.removeLast()
				if merged[i + 1].text.first?.isWhitespace != true {
					merged[i + 1].text = " " + merged[i + 1].text
				}
			}
			if merged[i].text.hasPrefix(" "), orig.content.first?.isWhitespace != true,
			   i > 0, !merged[i - 1].excluded, !isInline(originalByID[merged[i - 1].id]?.tagName)
			{
				merged[i].text.removeFirst()
				if merged[i - 1].text.last?.isWhitespace != true {
					merged[i - 1].text += " "
				}
			}
		}

		return merged.map { entry in
			let orig = originalByID[entry.id]
			return MosaicTextManipulationToken(
				identifier: entry.id, content: entry.text, isExcluded: entry.excluded,
				isVisible: orig?.isVisible ?? true, tagName: orig?.tagName
			)
		}
	}
}

// MARK: - Translation Item Queue

@MainActor
private final class TranslationItemQueue {
	private static let batchLimit = 24

	private var visible: ArraySlice<MosaicTextManipulationItem> = []
	private var background: ArraySlice<MosaicTextManipulationItem> = []
	private var scanFinished = false
	private var isClosed = false
	private var waiter: CheckedContinuation<[MosaicTextManipulationItem], Never>?
	private var onInitialDrain: (() -> Void)?

	init(onInitialDrain: @escaping () -> Void) {
		self.onInitialDrain = onInitialDrain
	}

	private func popBatch() -> [MosaicTextManipulationItem] {
		func take(from slice: inout ArraySlice<MosaicTextManipulationItem>) -> [MosaicTextManipulationItem] {
			let batch = Array(slice.prefix(Self.batchLimit))
			slice.removeFirst(batch.count)
			if slice.isEmpty {
				slice = []
			}
			return batch
		}
		if !visible.isEmpty {
			return take(from: &visible)
		}
		return background.isEmpty ? [] : take(from: &background)
	}

	private func fireInitialDrain() {
		let callback = onInitialDrain
		onInitialDrain = nil
		callback?()
	}

	func enqueue(_ items: [MosaicTextManipulationItem]) {
		guard !isClosed else { return }
		for item in items {
			if item.tokens.contains(where: \.isVisible) {
				visible.append(item)
			} else {
				background.append(item)
			}
		}
		if let cont = waiter, case let batch = popBatch(), !batch.isEmpty {
			waiter = nil
			cont.resume(returning: batch)
		}
	}

	func markInitialScanFinished() {
		guard !isClosed else { return }
		scanFinished = true
		if waiter != nil {
			fireInitialDrain()
		}
	}

	func nextBatch() async -> [MosaicTextManipulationItem] {
		let immediate = popBatch()
		if !immediate.isEmpty {
			return immediate
		}
		if scanFinished {
			fireInitialDrain()
		}
		guard !isClosed, !Task.isCancelled else { return [] }
		return await withTaskCancellationHandler {
			await withCheckedContinuation { waiter = $0 }
		} onCancel: {
			Task { @MainActor [weak self] in self?.close() }
		}
	}

	func close() {
		guard !isClosed else { return }
		isClosed = true
		visible = []
		background = []
		onInitialDrain = nil
		let cont = waiter
		waiter = nil
		cont?.resume(returning: [])
	}
}

// MARK: - PageTranslationController

@MainActor
@Observable
final class PageTranslationController {
	private nonisolated static let logger = Logger(subsystem: "build.miguel.Mosaic", category: "Translation")
	private static var declinedLowLatencyPairs: Set<String> = []
	private static let languageSampleScript = """
	(() => {
		const htmlLang = (document.documentElement?.lang || '').trim();
		if (!document.body) return { htmlLang, sample: '' };
		const skip = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'CODE', 'PRE', 'TEXTAREA', 'SVG', 'MATH', 'NAV']);
		const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
			acceptNode(node) {
				if (node.nodeType === Node.ELEMENT_NODE) return skip.has(node.tagName) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_SKIP;
				return NodeFilter.FILTER_ACCEPT;
			}
		});
		let sample = '', node;
		while ((node = walker.nextNode()) && sample.length < 1000) {
			const text = (node.nodeValue || '').trim();
			if (text.length >= 2) sample += (sample ? ' ' : '') + text;
		}
		return { htmlLang, sample: sample.slice(0, 1000) };
	})()
	"""

	private struct SiteContinuation {
		let domain: String
		let source: Locale.Language
		let target: Locale.Language
		var forceNextLoad = false
	}

	private(set) var state: PageTranslationState = .none

	@ObservationIgnored weak var webView: MosaicWebView?
	@ObservationIgnored private var siteContinuation: SiteContinuation?
	@ObservationIgnored private var activeTask: Task<Void, Never>?

	private var hostDelegate: MosaicWebViewDelegate? {
		webView?.navigationDelegate as? MosaicWebViewDelegate
	}

	var currentHost: String? {
		webView?.displayedURL?.normalizedHost
	}

	// MARK: - Navigation Lifecycle

	func handleDidCommit(url: URL?) {
		let keep = if let url, url.isHTTPOrHTTPS, let host = url.normalizedHost, let cont = siteContinuation,
		              DomainClassifier.registrableDomain(for: host) == cont.domain
		{
			cont.forceNextLoad || !isSuppressed(host: host)
		} else {
			false
		}
		reset(clearSiteContinuation: !keep)
	}

	func handleDidFinish() {
		guard let webView, webView.isInteractivePage, webView.pageError == nil,
		      let url = webView.url, url.isHTTPOrHTTPS, let host = url.normalizedHost else { return }
		let continuation = siteContinuation
		guard continuation != nil || !isSuppressed(host: host) else { return }
		siteContinuation?.forceNextLoad = false

		cancelWork()
		activeTask = Task { @MainActor [weak self] in
			if continuation?.forceNextLoad != true {
				try? await Task.sleep(for: .milliseconds(250))
			}
			guard let self, !Task.isCancelled else { return }
			await self.detectAndEvaluate(host: host, continuation: continuation)
		}
	}

	func reset(clearSiteContinuation: Bool = false) {
		cancelWork()
		if clearSiteContinuation {
			siteContinuation = nil
		}
		state = .none
	}

	func handleSuspension() {
		cancelWork()
		if case let .translating(source, target) = state {
			state = .available(source: source, suggestedTarget: target)
		}
	}

	// MARK: - User Actions

	func translate(to requestedTarget: Locale.Language? = nil) {
		guard let webView, webView.isInteractivePage, webView.pageError == nil else { return }
		switch state {
			case let .translating(source, current), let .translated(source, current):
				let next = requestedTarget ?? current
				guard !next.matchesTranslationGroup(current) else { return }
				// WebKit's TextManipulationController is single-pass per Document; reload to switch target language.
				let domain = webView.url?.normalizedHost.map(DomainClassifier.registrableDomain(for:)) ?? ""
				siteContinuation = SiteContinuation(domain: domain, source: source, target: next, forceNextLoad: true)
				reset()
				webView.reload()

			case let .available(source, suggested):
				let target = requestedTarget.flatMap { TranslationLanguages.canonicalSupported($0, in: TranslationLanguages.cachedSupported) ?? $0 } ?? suggested
				startTranslation(source: source, target: target, allowDownloadPrompt: true)

			case .none:
				cancelWork()
				activeTask = Task { @MainActor [weak self] in
					guard let self, let (detected, supported) = await self.detectPageLanguage(), !Task.isCancelled else { return }
					let target = requestedTarget.flatMap { TranslationLanguages.canonicalSupported($0, in: supported) }
						?? TranslationLanguages.preferredTarget(excluding: detected, supported: supported)
					guard let target, !target.matchesTranslationGroup(detected) else { return }
					self.startTranslation(source: detected, target: target, allowDownloadPrompt: true)
				}
		}
	}

	func useOriginal() {
		guard let webView else { return }
		reset(clearSiteContinuation: true)
		webView.reload()
	}

	func toggleFromMenu() {
		if state.isActive {
			useOriginal()
		} else {
			translate()
		}
	}

	func setNeverTranslateCurrentSite(_ suppressed: Bool) {
		guard let host = currentHost, let delegate = hostDelegate, let store = delegate.store else { return }
		store.setTranslationSuppressed(suppressed, for: host, profileID: delegate.profileID)
		if suppressed {
			if state.isActive {
				useOriginal()
			} else {
				reset(clearSiteContinuation: true)
			}
		} else if state == .none {
			handleDidFinish()
		}
	}

	// MARK: - Pipeline

	private func isSuppressed(host: String) -> Bool {
		guard let delegate = hostDelegate, let store = delegate.store else { return false }
		return store.isTranslationSuppressed(for: host, profileID: delegate.profileID)
	}

	private func detectPageLanguage() async -> (source: Locale.Language, supported: [Locale.Language])? {
		guard let webView, webView.isInteractivePage, webView.pageError == nil,
		      let raw = try? await webView.evaluateJavaScript(Self.languageSampleScript, in: nil, contentWorld: .defaultClient) as? [String: Any],
		      let detected = TranslationLanguages.detectLanguage(htmlLang: raw["htmlLang"] as? String, sampleText: raw["sample"] as? String ?? "") else
		{
			return nil
		}
		let supported = await TranslationLanguages.supported()
		guard let canonical = TranslationLanguages.canonicalSupported(detected, in: supported) else { return nil }
		return (canonical, supported)
	}

	private func detectAndEvaluate(host: String, continuation: SiteContinuation?) async {
		guard let (detected, supported) = await detectPageLanguage(), !Task.isCancelled else { return }

		if let cont = continuation,
		   let target = TranslationLanguages.canonicalSupported(cont.target, in: supported),
		   !target.matchesTranslationGroup(detected),
		   cont.forceNextLoad || detected.matchesTranslationGroup(cont.source)
		{
			startTranslation(source: detected, target: target, allowDownloadPrompt: cont.forceNextLoad)
			return
		}

		guard !isSuppressed(host: host), !TranslationLanguages.isPreferredUserLanguage(detected),
		      let suggested = TranslationLanguages.preferredTarget(excluding: detected, supported: supported) else { return }
		state = .available(source: detected, suggestedTarget: suggested)
	}

	private func startTranslation(source: Locale.Language, target: Locale.Language, allowDownloadPrompt: Bool) {
		guard let webView, webView.isInteractivePage else { return }
		cancelWork()
		state = .translating(source: source, target: target)
		if let host = webView.url?.normalizedHost {
			siteContinuation = SiteContinuation(domain: DomainClassifier.registrableDomain(for: host), source: source, target: target)
		}
		activeTask = Task { @MainActor [weak self] in
			await self?.runTranslation(source: source, target: target, allowDownloadPrompt: allowDownloadPrompt)
		}
	}

	private nonisolated static func makeDownloadAction(finish: @escaping @Sendable (Bool) -> Void) -> (TranslationSession) async -> Void {
		{ session in
			do { try await session.prepareTranslation(); finish(true) }
			catch { finish(false) }
		}
	}

	private func prepareDownload(source: Locale.Language, target: Locale.Language, strategy: TranslationLanguages.Strategy, in window: NSWindow) async -> Bool {
		guard let contentView = window.contentView else { return false }
		let (stream, cont) = AsyncStream<Bool>.makeStream()
		let finish: @Sendable (Bool) -> Void = { cont.yield($0); cont.finish() }
		let config = TranslationSession.Configuration(source: source, target: target, preferredStrategy: strategy.value)
		let host = NSHostingView(
			rootView: Color.clear.frame(width: 1, height: 1).allowsHitTesting(false)
				.translationTask(config, action: Self.makeDownloadAction(finish: finish))
		)
		host.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
		contentView.addSubview(host)
		let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in finish(false) }
		defer {
			NotificationCenter.default.removeObserver(observer)
			host.removeFromSuperview()
			cont.finish()
		}
		for await ok in stream {
			return ok
		}
		return false
	}

	private func resolveStrategy(source: Locale.Language, target: Locale.Language, allowDownloadPrompt: Bool) async -> TranslationLanguages.Strategy? {
		guard let webView else { return nil }
		let lowStatus = await TranslationLanguages.availabilityStatus(from: source, to: target, strategy: .lowLatency)
		guard !Task.isCancelled else { return nil }
		if lowStatus == .installed {
			return .lowLatency
		}

		let pairKey = "\(source.translationGroupKey)->\(target.translationGroupKey)"
		var declinedLowLatency = false
		if lowStatus == .supported, allowDownloadPrompt, let window = webView.window, !Self.declinedLowLatencyPairs.contains(pairKey) {
			let ok = await prepareDownload(source: source, target: target, strategy: .lowLatency, in: window)
			guard !Task.isCancelled else { return nil }
			if ok, await TranslationLanguages.availabilityStatus(from: source, to: target, strategy: .lowLatency) == .installed {
				return .lowLatency
			}
			declinedLowLatency = webView.window != nil
		}

		let highStatus = await TranslationLanguages.availabilityStatus(from: source, to: target, strategy: .highFidelity)
		guard !Task.isCancelled else { return nil }
		if highStatus == .installed {
			if declinedLowLatency {
				Self.declinedLowLatencyPairs.insert(pairKey)
			}
			return .highFidelity
		}
		if highStatus == .supported, !declinedLowLatency, allowDownloadPrompt, let window = webView.window,
		   await prepareDownload(source: source, target: target, strategy: .highFidelity, in: window),
		   !Task.isCancelled
		{
			return .highFidelity
		}
		if !Task.isCancelled {
			siteContinuation = nil
			state = highStatus == .unsupported ? .none : .available(source: source, suggestedTarget: target)
		}
		return nil
	}

	private func runTranslation(source: Locale.Language, target: Locale.Language, allowDownloadPrompt: Bool) async {
		guard let webView, webView.isInteractivePage,
		      let strategy = await resolveStrategy(source: source, target: target, allowDownloadPrompt: allowDownloadPrompt),
		      !Task.isCancelled, webView.isInteractivePage else { return }

		let queue = TranslationItemQueue { [weak self] in
			if let self, case .translating = self.state {
				self.state = .translated(source: source, target: target)
			}
		}

		let dirJS = source.characterDirection != target.characterDirection
			? "document.documentElement.dir = \(target.characterDirection == .rightToLeft ? "\"rtl\"" : "\"ltr\"");"
			: ""
		webView.evaluateJavaScript("(() => { if (!document.documentElement) return; document.documentElement.lang = \(target.minimalIdentifier.jsonEncoded); \(dirJS) })()", in: nil, in: .defaultClient, completionHandler: nil)

		let scanTask = Task { @MainActor [weak webView] in
			await webView?.startTextManipulation(includeSubframes: true) { queue.enqueue($0) }
			queue.markInitialScanFinished()
		}
		defer {
			scanTask.cancel()
			queue.close()
			if !Task.isCancelled {
				webView.stopTextManipulation()
			}
		}

		await Self.runSession(source: source, target: target, strategy: strategy, nextBatch: { await queue.nextBatch() }) { [weak webView] items in
			guard let webView, webView.isInteractivePage else { return }
			webView.completeTextManipulation(items: items) { _ in }
		}
	}

	private nonisolated static func runSession(
		source: Locale.Language,
		target: Locale.Language,
		strategy: TranslationLanguages.Strategy,
		nextBatch: @escaping @Sendable () async -> [MosaicTextManipulationItem],
		onTranslated: @escaping @MainActor ([MosaicTextManipulationItem]) -> Void
	) async {
		let session = TranslationSession(installedSource: source, target: target, preferredStrategy: strategy.value)
		defer { session.cancel() }

		var cache: [String: String] = [:]
		var pendingCommits: [MosaicTextManipulationItem] = []
		var waveStart: ContinuousClock.Instant?

		func enqueue(_ item: MosaicTextManipulationItem) {
			if waveStart == nil {
				waveStart = .now
			}
			pendingCommits.append(item)
		}

		func flush(force: Bool = false) async {
			guard !pendingCommits.isEmpty else { return }
			let elapsed = waveStart.map { ContinuousClock.now - $0 } ?? .zero
			guard force || pendingCommits.count >= 8 || elapsed >= .milliseconds(200) else { return }
			let batch = pendingCommits
			pendingCommits.removeAll(keepingCapacity: true)
			waveStart = nil
			await onTranslated(batch)
		}

		while !Task.isCancelled {
			let items = await nextBatch()
			guard !items.isEmpty, !Task.isCancelled else { break }

			var plainGroups: [String: [(MosaicTextManipulationItem, MosaicTextManipulationToken)]] = [:]
			var plainTexts: [String] = []
			var richItems: [(MosaicTextManipulationItem, AttributedString)] = []

			for item in items {
				if let token = TextManipulationCodec.plainToken(for: item) {
					if let cached = cache[token.content] {
						if !cached.isEmpty {
							enqueue(TextManipulationCodec.plainCompletion(for: item, token: token, translatedText: cached))
						}
					} else {
						if plainGroups[token.content] == nil {
							plainTexts.append(token.content)
						}
						plainGroups[token.content, default: []].append((item, token))
					}
				} else if let encoded = TextManipulationCodec.encode(item) {
					richItems.append((item, encoded))
				}
			}

			await flush()

			if !plainTexts.isEmpty {
				func commitPlain(_ sourceText: String, targetText: String) async {
					guard let entries = plainGroups.removeValue(forKey: sourceText) else { return }
					if sourceText.count <= 256 {
						cache[sourceText] = targetText
					}
					guard !targetText.isEmpty else { return }
					for (item, token) in entries {
						enqueue(TextManipulationCodec.plainCompletion(for: item, token: token, translatedText: targetText))
					}
					await flush()
				}

				let requests = plainTexts.enumerated().map { TranslationSession.Request(sourceText: $1, clientIdentifier: String($0)) }
				do {
					for try await response in session.translate(batch: requests) {
						guard !Task.isCancelled else { return }
						guard let index = response.clientIdentifier.flatMap(Int.init), plainTexts.indices.contains(index) else { continue }
						await commitPlain(plainTexts[index], targetText: response.targetText)
					}
				} catch {
					if Task.isCancelled {
						return
					}
					logger.debug("Translation batch failed: \(error.localizedDescription, privacy: .public)")
					for text in plainTexts where plainGroups[text] != nil {
						guard !Task.isCancelled else { return }
						if let response = try? await session.translate(text), !Task.isCancelled {
							await commitPlain(text, targetText: response.targetText)
						}
					}
				}
			}

			for (item, encoded) in richItems {
				guard !Task.isCancelled else { return }
				do {
					let response = try await session.translate(encoded)
					guard !Task.isCancelled else { return }
					let tokens = TextManipulationCodec.decode(response.attributedTargetText, fallbackText: response.targetText, original: item)
					if !tokens.isEmpty {
						enqueue(item.replacingTokens(tokens))
						await flush()
					}
				} catch {
					if Task.isCancelled {
						return
					}
					logger.debug("Translation item failed: \(error.localizedDescription, privacy: .public)")
				}
			}

			guard !Task.isCancelled else { return }
			await flush(force: true)
		}
	}

	private func cancelWork() {
		activeTask?.cancel()
		activeTask = nil
		webView?.stopTextManipulation()
	}
}
