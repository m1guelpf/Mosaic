import os
import WebKit
import Sharing
import CryptoKit
import Foundation
import SQLiteData
import Observation
import Dependencies
import IdentifiedCollections

private struct AdblockBuiltInMeta: Codable, Sendable {
	var etag: String?
	var lastUpdatedAt: Date?
}

private struct AdblockFileFingerprint: Codable, Equatable, Sendable {
	var sha256: String
	var byteCount: Int
	var mtime: Double
}

private struct AdblockCacheManifest: Codable, Sendable {
	var builtInMeta: [String: AdblockBuiltInMeta] = [:]
	var fileFingerprints: [String: AdblockFileFingerprint]?
	var bundleSignature: String?
	var bundleRuleCount = 0
}

@MainActor
@Observable
final class AdblockManager {
	typealias FetchHandler = @Sendable (URL, String?) async throws -> HTTPSFetchResult

	private struct ManagedList: Sendable {
		let cacheKey, name, sourceURL: String
		let isEnabled: Bool
		let etag: String?
		let lastUpdatedAt: Date?
		let ruleCount: Int
		let customID: UUID?
	}

	private struct FetchedUpdate: Sendable {
		let entry: ManagedList
		let etag: String?
		let ruleCount: Int
		let stagedFile: (data: Data, sha256: String)?
	}

	private static let dnrBundlePrefix = "dnr"
	private nonisolated static let baselineSHA256 = SHA256.hash(data: AdblockCatalog.builtInBaselineDNRData).hexString

	@ObservationIgnored @Dependency(\.uuid) private var uuid
	@ObservationIgnored @Dependency(\.date.now) private var now
	@ObservationIgnored @Dependency(\.defaultDatabase) private var database

	@ObservationIgnored @Shared(.adblockBlockAds) private var blockAds
	@ObservationIgnored @Shared(.adblockBlockTrackers) private var blockTrackers
	@ObservationIgnored @Shared(.adblockBlockCookieBanners) private var blockCookieBanners

	/// User-defined custom filter lists stored in SQLite.
	private(set) var lists: IdentifiedArrayOf<AdblockList> = []
	private(set) var compiledRuleLists: [WKContentRuleList] = []
	private(set) var ruleGeneration: Int = 0
	private(set) var totalCompiledRuleCount: Int = 0
	private(set) var isRefreshing: Bool = false
	private(set) var lastError: String?

	var hasEnabledFilters: Bool {
		builtInLists.contains { categoryStorage($0.category).wrappedValue } || lists.contains(where: \.isEnabled)
	}

	var lastUpdatedAt: Date? {
		[manifest.builtInMeta.values.compactMap(\.lastUpdatedAt).max(), lists.compactMap(\.lastUpdatedAt).max()]
			.compactMap { $0 }.max()
	}

	@ObservationIgnored var onRuleListsChanged: (([WKContentRuleList], Int) -> Void)?

	@ObservationIgnored private let builtInLists: [BuiltInAdblockList]
	@ObservationIgnored private let ruleStore: WKContentRuleListStore
	@ObservationIgnored private let cacheDirectory: URL
	@ObservationIgnored private let fetchHandler: FetchHandler
	@ObservationIgnored private let logger = Logger(subsystem: "build.miguel.Mosaic", category: "Adblock")
	private var manifest = AdblockCacheManifest()
	@ObservationIgnored private var cacheLoadTask: Task<URL?, Never>?
	@ObservationIgnored private var compiledDNRKeys: Set<String> = []
	@ObservationIgnored private var loadedDNRSignature: String?
	@ObservationIgnored private var dnrSyncToken = 0
	@ObservationIgnored private var pendingRefresh = false
	@ObservationIgnored private var refreshTask: Task<Void, Never>?

	init(
		ruleStore: WKContentRuleListStore? = nil,
		cacheDirectory: URL? = nil,
		builtInLists: [BuiltInAdblockList] = AdblockCatalog.builtInLists,
		fetchHandler: @escaping FetchHandler = AdblockManager.defaultFetch
	) {
		self.builtInLists = builtInLists
		self.ruleStore = ruleStore
			?? (try? MosaicPaths.subdirectory("Adblock/Compiled")).flatMap(WKContentRuleListStore.init(url:))
			?? WKContentRuleListStore.default()
		self.cacheDirectory = cacheDirectory ?? MosaicPaths.rootURL.appending(path: "Adblock", directoryHint: .isDirectory)
		self.fetchHandler = fetchHandler
		reloadListsFromDatabase()
	}

	static let defaultFetch: FetchHandler = { url, etag in
		try await HTTPSFetcher.fetch(url: url, timeout: 30, maxBytes: AdblockCatalog.maxDownloadBytes, etag: etag)
	}

	func start() {
		refreshTask?.cancel()
		refreshTask = Task { [weak self] in
			await self?.loadCachedAndBaselineLists()
			while !Task.isCancelled {
				if let self, self.activeManagedLists().contains(where: { self.isDue(lastUpdatedAt: $0.lastUpdatedAt) }) {
					await self.refreshAllEnabled(force: false)
				}
				try? await Task.sleep(for: .seconds(6 * 3600))
			}
		}
	}

	func stop() {
		refreshTask?.cancel()
		refreshTask = nil
	}

	func loadCachedAndBaselineLists() async {
		_ = await ensureCacheLoaded()
		await syncDNRAndPublish()
	}

	func clearError() {
		lastError = nil
	}

	func refreshAllEnabled(force: Bool = true) async {
		if isRefreshing {
			pendingRefresh = true; return
		}
		isRefreshing = true
		lastError = nil
		defer { isRefreshing = false }

		let dir = await ensureCacheLoaded()
		var forceCurrent = force
		repeat {
			pendingRefresh = false
			let entries = activeManagedLists()
			let compiledKeys = compiledDNRKeys
			let fetch = fetchHandler

			var stagedFiles: [String: (data: Data, sha256: String)] = [:]
			var updates: [FetchedUpdate] = []

			await withTaskGroup(of: (ManagedList, Result<FetchedUpdate, any Error>).self) { group in
				for entry in entries where forceCurrent || isDue(lastUpdatedAt: entry.lastUpdatedAt) {
					group.addTask {
						do {
							let update = try await Self.fetchAndValidate(
								entry, hasCompiled: compiledKeys.contains(entry.cacheKey), dir: dir, fetchHandler: fetch
							)
							return (entry, .success(update))
						} catch {
							return (entry, .failure(error))
						}
					}
				}
				for await (entry, outcome) in group {
					switch outcome {
						case let .success(update):
							updates.append(update)
							if let staged = update.stagedFile {
								stagedFiles[entry.cacheKey] = staged
							}
						case let .failure(error):
							lastError = "\(entry.name): \(error.localizedDescription)"
							logger.error("Adblock refresh failed for \(entry.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
					}
				}
			}

			let liveKeys = Set(allManagedLists.map(\.cacheKey))
			let validUpdates = updates.filter { liveKeys.contains($0.entry.cacheKey) }
			stagedFiles = stagedFiles.filter { liveKeys.contains($0.key) }

			if !stagedFiles.isEmpty {
				do {
					let timestamp = now
					try await syncDNRBundle(stagedFiles: stagedFiles) {
						self.applyBuiltInUpdates(validUpdates, at: timestamp)
					}
					await commitCustomUpdates(validUpdates, at: timestamp)
					publishRuleLists()
				} catch {
					lastError = error.localizedDescription
					logger.error("DNR bundle compile failed: \(error.localizedDescription, privacy: .public)")
				}
			} else if !validUpdates.isEmpty {
				let timestamp = now
				if applyBuiltInUpdates(validUpdates, at: timestamp) {
					await persistDisk(stagedFiles: [:])
				}
				await commitCustomUpdates(validUpdates, at: timestamp)
			}
			forceCurrent = false
		} while pendingRefresh
	}

	func refreshList(_ listID: UUID, force: Bool = true) async throws {
		guard let previous = lists[id: listID] else { return }
		let dir = await ensureCacheLoaded()
		let entry = managedList(for: previous)
		guard force || isDue(lastUpdatedAt: entry.lastUpdatedAt) else { return }
		let update = try await Self.fetchAndValidate(
			entry, hasCompiled: compiledDNRKeys.contains(entry.cacheKey), dir: dir, fetchHandler: fetchHandler
		)
		guard lists[id: listID] != nil else { return }
		if let staged = update.stagedFile {
			try await syncDNRBundle(stagedFiles: [entry.cacheKey: staged])
			await commitCustomUpdates([update], at: now)
			lastError = nil
			publishRuleLists()
		} else {
			await commitCustomUpdates([update], at: now)
		}
	}

	@discardableResult
	func addCustomList(name: String, sourceURL: String) async throws -> AdblockList {
		let validated = try AdblockCatalog.validateSourceURL(sourceURL)
		let record = AdblockList(id: uuid(), name: name.nonEmptyTrimmed ?? validated.host ?? "Filter List", sourceURL: validated.absoluteString, isEnabled: true)
		try await writeLists { try AdblockList.insert { record }.execute($0) }
		return record
	}

	func setListEnabled(_ listID: UUID, isEnabled: Bool) async {
		await writeAndReload { try AdblockList.find(listID).update { $0.isEnabled = isEnabled }.execute($0) }
		await syncDNRAndPublish(recordError: isEnabled)
	}

	func removeList(_ listID: UUID) async {
		let dir = await ensureCacheLoaded()
		let key = listID.uuidString
		if let url = Self.cacheURL(dir: dir, key: key) {
			await Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: url) }.value
		}
		if manifest.fileFingerprints?.removeValue(forKey: key) != nil {
			await persistDisk(stagedFiles: [:])
		}
		await writeAndReload { try AdblockList.find(listID).delete().execute($0) }
		await syncDNRAndPublish()
	}

	func isCategoryEnabled(_ category: AdblockCategory) -> Bool {
		categoryStorage(category).wrappedValue
	}

	func setCategoryEnabled(_ category: AdblockCategory, isEnabled: Bool) async {
		let dir = await ensureCacheLoaded()
		categoryStorage(category).withLock { $0 = isEnabled }
		await syncDNRAndPublish(recordError: isEnabled)

		if isEnabled {
			let presets = builtInLists.filter { $0.category == category }
			let meta = manifest.builtInMeta
			let missingAny = await Task.detached(priority: .utility) {
				presets.contains { preset in
					guard meta[preset.id]?.lastUpdatedAt != nil,
					      let url = Self.cacheURL(dir: dir, key: preset.id) else { return true }
					return !FileManager.default.fileExists(atPath: url.path)
				}
			}.value
			if missingAny {
				await refreshAllEnabled(force: false)
			}
		}
	}

	private func ensureCacheLoaded() async -> URL? {
		if let task = cacheLoadTask {
			return await task.value
		}
		let dir = cacheDirectory
		let task = Task { @MainActor [weak self] () -> URL? in
			let (resolvedDir, loaded) = await Task.detached(priority: .utility) { () -> (URL?, AdblockCacheManifest?) in
				guard (try? MosaicPaths.ensurePrivateDirectory(at: dir)) != nil else { return (nil, nil) }
				let url = dir.appending(path: "adblock-cache.json", directoryHint: .notDirectory)
				guard let data = try? Data(contentsOf: url),
				      let decoded = try? JSONDecoder().decode(AdblockCacheManifest.self, from: data) else { return (dir, nil) }
				return (dir, decoded)
			}.value
			if let loaded {
				self?.manifest = loaded
			}
			return resolvedDir
		}
		cacheLoadTask = task
		return await task.value
	}

	private func persistDisk(stagedFiles: [String: (data: Data, sha256: String)]) async {
		let dir = cacheDirectory
		let snapshot = manifest
		let updatedFingerprints = await Task.detached(priority: .utility) {
			try? MosaicPaths.ensurePrivateDirectory(at: dir)
			return Self.writeDisk(dir: dir, stagedFiles: stagedFiles, manifest: snapshot)
		}.value
		if let updatedFingerprints {
			manifest.fileFingerprints = updatedFingerprints
		}
	}

	private func isDue(lastUpdatedAt: Date?) -> Bool {
		lastUpdatedAt.map { now.timeIntervalSince($0) >= AdblockCatalog.weeklyRefreshInterval } ?? true
	}

	private func categoryStorage(_ category: AdblockCategory) -> Shared<Bool> {
		switch category {
			case .ads: $blockAds
			case .trackers: $blockTrackers
			case .cookieBanners: $blockCookieBanners
		}
	}

	private var allManagedLists: [ManagedList] {
		builtInLists.map { preset in
			let meta = manifest.builtInMeta[preset.id]
			return ManagedList(
				cacheKey: preset.id, name: preset.name, sourceURL: preset.sourceURL,
				isEnabled: categoryStorage(preset.category).wrappedValue,
				etag: meta?.etag, lastUpdatedAt: meta?.lastUpdatedAt, ruleCount: 0, customID: nil
			)
		} + lists.map(managedList(for:))
	}

	private func activeManagedLists() -> [ManagedList] {
		allManagedLists.filter(\.isEnabled)
	}

	private func managedList(for list: AdblockList) -> ManagedList {
		ManagedList(
			cacheKey: list.id.uuidString, name: list.name, sourceURL: list.sourceURL,
			isEnabled: list.isEnabled, etag: list.etag, lastUpdatedAt: list.lastUpdatedAt,
			ruleCount: list.ruleCount, customID: list.id
		)
	}

	/// Compiles the built-in priority-1 baseline together with all enabled cached DNR lists into one bundle.
	private func syncDNRBundle(
		stagedFiles: [String: (data: Data, sha256: String)] = [:],
		beforePersist: (() -> Void)? = nil
	) async throws {
		var span = PerformanceMonitor.shared.begin("adblock.sync")
		let dir = await ensureCacheLoaded()
		dnrSyncToken &+= 1
		let token = dnrSyncToken
		let activeKeys = activeManagedLists().map(\.cacheKey)
		guard !activeKeys.isEmpty else {
			setDNRBundle(lists: [], count: 0, keys: [], signature: nil)
			span.finish { ["mode": "empty", "rules": 0, "chunks": 0] }
			return
		}

		let fingerprints = manifest.fileFingerprints ?? [:]
		let resolved = await Task.detached(priority: .utility) {
			Self.resolveBundleSignature(dir: dir, activeKeys: activeKeys, stagedFiles: stagedFiles, fingerprints: fingerprints)
		}.value
		guard token == dnrSyncToken else { return }
		if let dirtyFPs = resolved.dirtyFingerprints {
			manifest.fileFingerprints = dirtyFPs
		}

		let loadedSig = compiledRuleLists.isEmpty ? nil : loadedDNRSignature
		if resolved.signature == loadedSig {
			compiledDNRKeys = Set(activeKeys)
			if resolved.dirtyFingerprints != nil {
				await persistDisk(stagedFiles: [:])
			}
			return
		}

		let presentKeys = Set(resolved.orderedKeys)
		if manifest.bundleSignature == resolved.signature {
			let existing = await AdblockCompiler.loadExisting(prefix: Self.dnrBundlePrefix, in: ruleStore)
			guard token == dnrSyncToken else { return }
			if !existing.isEmpty {
				setDNRBundle(lists: existing, count: manifest.bundleRuleCount, keys: presentKeys, signature: resolved.signature)
				if resolved.dirtyFingerprints != nil {
					await persistDisk(stagedFiles: [:])
				}
				span.finish { ["mode": "cache_hit", "rules": manifest.bundleRuleCount, "chunks": existing.count] }
				return
			}
		}

		let prepared = try await Task.detached(priority: .utility) {
			try Self.prepareMergedDNR(dir: dir, orderedKeys: resolved.orderedKeys, loadedData: resolved.loadedData)
		}.value
		guard token == dnrSyncToken else { return }
		let compiled = try await AdblockCompiler.compile(chunks: prepared.jsonChunks, prefix: Self.dnrBundlePrefix, in: ruleStore)
		guard token == dnrSyncToken else { return }
		setDNRBundle(lists: compiled, count: prepared.ruleCount, keys: presentKeys, signature: resolved.signature)
		manifest.bundleSignature = resolved.signature
		manifest.bundleRuleCount = prepared.ruleCount
		beforePersist?()
		await persistDisk(stagedFiles: stagedFiles)
		span.finish { ["mode": "compile", "rules": prepared.ruleCount, "chunks": compiled.count] }
	}

	private func setDNRBundle(lists: [WKContentRuleList], count: Int, keys: Set<String>, signature: String?) {
		compiledRuleLists = lists
		totalCompiledRuleCount = count
		compiledDNRKeys = keys
		loadedDNRSignature = signature
	}

	private func syncDNRAndPublish(recordError: Bool = false) async {
		do { try await syncDNRBundle() }
		catch {
			if recordError {
				lastError = error.localizedDescription
			}
			logger.error("DNR bundle compile failed: \(error.localizedDescription, privacy: .public)")
		}
		publishRuleLists()
	}

	private func publishRuleLists() {
		ruleGeneration &+= 1
		onRuleListsChanged?(compiledRuleLists, ruleGeneration)
	}

	@discardableResult
	private func applyBuiltInUpdates(_ updates: [FetchedUpdate], at timestamp: Date) -> Bool {
		var changed = false
		for update in updates where update.entry.customID == nil {
			manifest.builtInMeta[update.entry.cacheKey] = AdblockBuiltInMeta(etag: update.etag, lastUpdatedAt: timestamp)
			changed = true
		}
		return changed
	}

	private func commitCustomUpdates(_ updates: [FetchedUpdate], at timestamp: Date) async {
		let items = updates.compactMap { u in u.entry.customID.map { (id: $0, etag: u.etag, ruleCount: u.ruleCount) } }
		guard !items.isEmpty else { return }
		await writeAndReload { db in
			for item in items {
				try AdblockList.find(item.id).update {
					$0.etag = #bind(item.etag)
					$0.lastUpdatedAt = #bind(timestamp)
					$0.ruleCount = item.ruleCount
				}.execute(db)
			}
		}
	}

	private nonisolated static func cacheURL(dir: URL?, key: String) -> URL? {
		dir?.appending(path: "\(key).dnr.json", directoryHint: .notDirectory)
	}

	private nonisolated static func statFile(at url: URL) -> (byteCount: Int, mtime: Double)? {
		guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
		      let size = attrs[.size] as? Int else { return nil }
		return (size, (attrs[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0)
	}

	private nonisolated static func fetchAndValidate(
		_ entry: ManagedList, hasCompiled: Bool, dir: URL?, fetchHandler: FetchHandler
	) async throws -> FetchedUpdate {
		let url = try AdblockCatalog.validateSourceURL(entry.sourceURL)
		let useETag = hasCompiled && cacheURL(dir: dir, key: entry.cacheKey).map { FileManager.default.fileExists(atPath: $0.path) } == true
		switch try await fetchHandler(url, useETag ? entry.etag : nil) {
			case .notModified:
				return FetchedUpdate(entry: entry, etag: entry.etag, ruleCount: entry.ruleCount, stagedFile: nil)
			case let .data(data, etag):
				let validated = try AdblockCompiler.validateDNR(rawJSONData: data, rulesetName: entry.cacheKey)
				return FetchedUpdate(entry: entry, etag: etag, ruleCount: validated.ruleCount, stagedFile: (data, SHA256.hash(data: data).hexString))
		}
	}

	/// Resolves a cheap stat-based bundle signature off-main without reading unchanged DNR files.
	private nonisolated static func resolveBundleSignature(
		dir: URL?, activeKeys: [String], stagedFiles: [String: (data: Data, sha256: String)],
		fingerprints: [String: AdblockFileFingerprint]
	) -> (signature: String, orderedKeys: [String], loadedData: [String: Data], dirtyFingerprints: [String: AdblockFileFingerprint]?) {
		var fps = fingerprints
		var fpDirty = false
		var orderedKeys: [String] = []
		var loadedData: [String: Data] = [:]
		var sigHasher = SHA256()
		sigHasher.update(data: Data("baseline:\(baselineSHA256)\n".utf8))

		for key in activeKeys.sorted() {
			let digest: String
			if let staged = stagedFiles[key] {
				digest = staged.sha256
				loadedData[key] = staged.data
			} else if let url = cacheURL(dir: dir, key: key), let stat = statFile(at: url) {
				if let cached = fps[key], cached.byteCount == stat.byteCount, cached.mtime == stat.mtime {
					digest = cached.sha256
				} else if let data = try? Data(contentsOf: url) {
					digest = SHA256.hash(data: data).hexString
					fps[key] = AdblockFileFingerprint(sha256: digest, byteCount: stat.byteCount, mtime: stat.mtime)
					fpDirty = true
					loadedData[key] = data
				} else {
					continue
				}
			} else {
				continue
			}
			orderedKeys.append(key)
			sigHasher.update(data: Data("\(key):\(digest)\n".utf8))
		}
		return (sigHasher.finalize().hexString, orderedKeys, loadedData, fpDirty ? fps : nil)
	}

	private nonisolated static func prepareMergedDNR(
		dir: URL?, orderedKeys: [String], loadedData: [String: Data]
	) throws -> PreparedAdblockChunks {
		var inputs = [AdblockDNRInput(name: "baseline", data: AdblockCatalog.builtInBaselineDNRData)]
		for key in orderedKeys {
			if let data = loadedData[key] ?? cacheURL(dir: dir, key: key).flatMap({ try? Data(contentsOf: $0) }) {
				inputs.append(AdblockDNRInput(name: key, data: data))
			}
		}
		return try AdblockCompiler.prepareMergedDNR(inputs: inputs)
	}

	private nonisolated static func writeDisk(
		dir: URL?, stagedFiles: [String: (data: Data, sha256: String)], manifest: AdblockCacheManifest
	) -> [String: AdblockFileFingerprint]? {
		guard let dir else { return nil }
		var next = manifest
		var fps = next.fileFingerprints ?? [:]
		for (key, file) in stagedFiles {
			if let url = cacheURL(dir: dir, key: key) {
				try? MosaicPaths.writePrivateFile(file.data, to: url)
				if let stat = statFile(at: url) {
					fps[key] = AdblockFileFingerprint(sha256: file.sha256, byteCount: stat.byteCount, mtime: stat.mtime)
				}
			}
		}
		next.fileFingerprints = fps
		if let data = try? JSONEncoder().encode(next) {
			try? MosaicPaths.writePrivateFile(data, to: dir.appending(path: "adblock-cache.json", directoryHint: .notDirectory))
		}
		return stagedFiles.isEmpty ? nil : fps
	}

	private nonisolated static func fetchSortedLists(in db: Database) throws -> IdentifiedArrayOf<AdblockList> {
		try IdentifiedArray(uniqueElements: AdblockList.order(by: \.name).fetchAll(db))
	}

	private func reloadListsFromDatabase() {
		withErrorReporting { lists = try database.read(Self.fetchSortedLists(in:)) }
	}

	private func writeLists(_ body: @Sendable @escaping (Database) throws -> Void) async throws {
		lists = try await database.write { db in
			try body(db)
			return try Self.fetchSortedLists(in: db)
		}
	}

	private func writeAndReload(_ body: @Sendable @escaping (Database) throws -> Void) async {
		await withErrorReporting { try await writeLists(body) }
	}
}
