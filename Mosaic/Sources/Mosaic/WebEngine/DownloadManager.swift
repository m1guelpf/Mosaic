import AppKit
import WebKit
import Foundation
import Observation
import Synchronization
import IdentifiedCollections
import UniformTypeIdentifiers

@MainActor @Observable
final class DownloadManager: NSObject, WKDownloadDelegate {
	static let shared = DownloadManager()

	struct StartedDownloadEvent: Equatable, Sendable {
		let id: Int
		let windowNumber: Int?
		let isPrivate: Bool
	}

	struct RecentDownloadEntry: Equatable, Sendable {
		let id: String
		let filename: String
		let fileURL: URL?
		let date: Date
		let activeItem: DownloadItem?
		let isFilePresent: Bool

		var readyFileURL: URL? {
			activeItem == nil && isFilePresent ? fileURL : nil
		}
	}

	private nonisolated static let previewableTypes: [UTType] = [.image, .pdf, .audiovisualContent, .plainText, .rtf, .rtfd]
	private nonisolated static let maxDataURLBytes = 100 * 1024 * 1024

	nonisolated static func isPreviewable(_ url: URL) -> Bool {
		guard let type = UTType(filenameExtension: url.pathExtension),
		      !url.hasDirectoryPath || type.conforms(to: .rtfd) else { return false }
		return previewableTypes.contains { type.conforms(to: $0) }
	}

	private(set) var items: IdentifiedArrayOf<DownloadItem> = []
	private(set) var structureRevision = 0
	private(set) var lastStartedEvent: StartedDownloadEvent?

	@ObservationIgnored var onItemCreated: ((DownloadItem) -> Void)?
	@ObservationIgnored var onItemChanged: ((_ previous: DownloadItem, _ current: DownloadItem) -> Void)?
	@ObservationIgnored var onItemErased: ((_ id: Int, _ isPrivate: Bool) -> Void)?

	private struct ActiveTransfer {
		enum Source { case webKit(WKDownload), task(Task<Void, Never>) }
		let source: Source
		var observations: [NSKeyValueObservation] = []
	}

	private struct PendingSaveAs {
		weak var download: WKDownload?
		let tabID: UUID?
		let profileID: UUID?
		let isPrivate: Bool
		weak var hostWindow: NSWindow?
	}

	private struct TabDownloadStream {
		let token: UUID
		let tabID: UUID
		let continuation: AsyncStream<(id: Int, ready: Bool)>.Continuation
	}

	@ObservationIgnored var savePanelPresenter: (@MainActor (_ suggestedFilename: String, _ directory: URL, _ hostWindow: NSWindow?) async -> URL?)?

	@ObservationIgnored private let destinationDirectory: URL?
	@ObservationIgnored private var nextID = 1
	@ObservationIgnored private var activeTransfers: [Int: ActiveTransfer] = [:]
	@ObservationIgnored private var pendingSaveAs: [ObjectIdentifier: PendingSaveAs] = [:]
	@ObservationIgnored private var pendingCancellations: [UUID: Task<Void, Never>] = [:]
	@ObservationIgnored private var tabDownloadStreams: [TabDownloadStream] = []

	init(destinationDirectory: URL? = nil) {
		self.destinationDirectory = destinationDirectory
		super.init()
	}

	var activeDownloadTabIDs: Set<UUID> {
		Set(items.lazy.filter { $0.status == .inProgress }.compactMap(\.sourceTabID))
	}

	var hasPendingTransfers: Bool {
		!pendingSaveAs.isEmpty || items.contains { $0.status == .inProgress } || !pendingCancellations.isEmpty
	}

	func activeDownloadCount(profileID: UUID? = nil) -> Int {
		items.count { $0.status == .inProgress && (profileID == nil || $0.sourceProfileID == profileID) }
	}

	func captureWebKitDownload(
		fromTabID tabID: UUID,
		timeout: Duration,
		metadataTimeout: Duration = .milliseconds(500),
		trigger: @MainActor () async throws -> Void
	) async throws -> Int? {
		let (stream, cont) = AsyncStream.makeStream(of: (id: Int, ready: Bool).self)
		let token = UUID()
		tabDownloadStreams.append(TabDownloadStream(token: token, tabID: tabID, continuation: cont))
		var deadlineTask: Task<Void, Never>?
		defer {
			deadlineTask?.cancel()
			tabDownloadStreams.removeAll { $0.token == token }
			cont.finish()
		}
		try await trigger()

		func armDeadline(_ duration: Duration) {
			deadlineTask?.cancel()
			deadlineTask = Task {
				try? await Task.sleep(for: duration)
				if !Task.isCancelled {
					cont.finish()
				}
			}
		}

		armDeadline(timeout)
		var startedID: Int?
		for await event in stream {
			if startedID == nil {
				startedID = event.id
				if event.ready || items[id: event.id]?.destinationURL != nil || items[id: event.id]?.status != .inProgress {
					break
				}
				armDeadline(metadataTimeout)
			} else if event.id == startedID, event.ready {
				break
			}
		}
		return startedID
	}

	private func notifyTabDownloadStreams(for item: DownloadItem, ready: Bool) {
		guard !item.isPrivate, let tabID = item.sourceTabID else { return }
		for stream in tabDownloadStreams where stream.tabID == tabID {
			stream.continuation.yield((item.id, ready))
		}
	}

	func currentItem(for id: Int, includePrivate: Bool = false) -> DownloadItem? {
		guard let item = items[id: id], includePrivate || !item.isPrivate else { return nil }
		return liveItem(item)
	}

	func currentItems(includePrivate: Bool = false) -> [DownloadItem] {
		items.compactMap { includePrivate || !$0.isPrivate ? liveItem($0) : nil }
	}

	private func liveItem(_ item: DownloadItem) -> DownloadItem {
		var item = item
		if item.status == .inProgress, case let .webKit(download) = activeTransfers[item.id]?.source {
			let prog = download.progress
			if prog.completedUnitCount > item.bytesWritten {
				item.bytesWritten = prog.completedUnitCount
			}
			if prog.totalUnitCount > 0 {
				item.totalBytes = prog.totalUnitCount
			}
		}
		return item
	}

	private func activeID(for download: WKDownload) -> Int? {
		activeTransfers.first {
			if case let .webKit(d) = $0.value.source {
				d === download
			} else {
				false
			}
		}?.key
	}

	@discardableResult
	func attach(
		_ download: WKDownload,
		fromTabID tabID: UUID? = nil,
		fromProfileID profileID: UUID? = nil,
		isPrivate: Bool = false,
		promptForDestination: Bool = false,
		hostWindow: NSWindow? = nil,
		silent: Bool = false
	) -> Int? {
		if let existing = activeID(for: download) {
			return existing
		}
		if promptForDestination {
			pendingSaveAs[ObjectIdentifier(download)] = PendingSaveAs(download: download, tabID: tabID, profileID: profileID, isPrivate: isPrivate, hostWindow: hostWindow)
			download.delegate = self
			return nil
		}
		return registerWebKitTransfer(download, fromTabID: tabID, fromProfileID: profileID, isPrivate: isPrivate, sourceWindow: hostWindow ?? download.webView?.window, silent: silent)
	}

	private func registerWebKitTransfer(
		_ download: WKDownload, fromTabID tabID: UUID?, fromProfileID profileID: UUID? = nil, isPrivate: Bool, sourceWindow: NSWindow?, filename: String? = nil, silent: Bool = false
	) -> Int {
		let sourceURL = download.originalRequest?.url ?? URL(string: "about:blank")!
		let item = registerItem(
			sourceURL: sourceURL, filename: Self.sanitizeFilename(filename ?? sourceURL.lastPathComponent),
			sourceTabID: tabID, sourceProfileID: profileID, isPrivate: isPrivate, sourceWindow: sourceWindow, silent: silent
		)
		download.delegate = self
		activeTransfers[item.id] = ActiveTransfer(source: .webKit(download), observations: makeProgressObservations(download.progress, for: item.id))
		return item.id
	}

	func startProgrammaticDownload(
		urlString: String,
		filename: String?,
		conflictAction: String,
		saveAs: Bool,
		method: String,
		headers: [(String, String)],
		body: String?,
		hostWindow: NSWindow?,
		deferCommit: ((@MainActor @escaping () -> Void) -> Void)? = nil
	) async throws -> Int {
		let explicitName = filename?.nonEmptyTrimmed
		if urlString.lowercased().hasPrefix("data:") {
			let (data, mime) = try await Task.detached(priority: .userInitiated) { try Self.parseDataURL(urlString) }.value
			let dest = try await resolveProgrammaticDestination(suggested: explicitName ?? "download", conflictAction: conflictAction, saveAs: saveAs, hostWindow: hostWindow)
			let item = registerItem(
				sourceURL: URL(string: String(urlString.prefix(1024))) ?? URL(string: "data:,")!,
				filename: dest.lastPathComponent, mimeType: mime, totalBytes: Int64(data.count), sourceWindow: hostWindow
			)
			// Commit after the RPC reply is delivered so JS callers attaching onChanged in .then(id => ...) receive deltas.
			let commit: @MainActor () -> Void = { [weak self] in
				Task { @MainActor [weak self] in
					await self?.commitDownload(id: item.id, to: dest, mime: nil, fallbackSize: Int64(data.count)) { try data.write(to: $0, options: [.atomic]) }
				}
			}
			if let deferCommit {
				deferCommit(commit)
			} else {
				commit()
			}
			return item.id
		}

		guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased() else { throw CompatBridgeError("Invalid download URL: \(urlString)") }
		guard url.isHTTPOrHTTPS else { throw CompatBridgeError("Unsupported download URL scheme: \(scheme)") }

		var prechosen: URL?
		if saveAs || conflictAction == "prompt" {
			prechosen = try await resolveProgrammaticDestination(suggested: explicitName ?? (url.lastPathComponent.isEmpty ? "download" : url.lastPathComponent), conflictAction: conflictAction, saveAs: true, hostWindow: hostWindow)
		} else if let explicitName {
			_ = try Self.parseRelativeDestination(explicitName, baseDirectory: resolvedDownloadsDirectory())
		}

		var request = URLRequest(url: url)
		request.httpMethod = method.uppercased() == "POST" ? "POST" : "GET"
		for (name, value) in headers {
			request.setValue(value, forHTTPHeaderField: name)
		}
		if let body {
			request.httpBody = Data(body.utf8)
		}

		let item = registerItem(sourceURL: url, filename: Self.sanitizeFilename(prechosen?.lastPathComponent ?? explicitName ?? url.lastPathComponent), sourceWindow: hostWindow)
		let id = item.id
		let delegate = DownloadTaskProgressDelegate { [weak self] task in
			guard let self, activeTransfers[id] != nil else { return }
			activeTransfers[id]?.observations = makeProgressObservations(task.progress, for: id)
		}
		let task = Task { @MainActor [weak self] in
			do {
				let (tempURL, response) = try await URLSession.shared.download(for: request, delegate: delegate)
				defer { try? FileManager.default.removeItem(at: tempURL) }
				guard let self, activeTransfers[id] != nil else { return }
				let dest = try prechosen ?? Self.resolveRelativeDestination(explicitName ?? response.suggestedFilename ?? url.lastPathComponent, conflictAction: conflictAction, baseDirectory: resolvedDownloadsDirectory())
				await commitDownload(id: id, to: dest, mime: response.mimeType, fallbackSize: response.expectedContentLength) { destination in
					let fm = FileManager.default
					if fm.fileExists(atPath: destination.path(percentEncoded: false)) {
						try fm.removeItem(at: destination)
					}
					try fm.moveItem(at: tempURL, to: destination)
				}
			} catch {
				guard let self, activeTransfers[id] != nil else { return }
				finish(id: id, error: error)
			}
		}
		activeTransfers[id] = ActiveTransfer(source: .task(task))
		return id
	}

	private func cancelWebKitDownload(_ download: WKDownload) {
		download.delegate = nil
		let id = UUID()
		pendingCancellations[id] = Task { @MainActor [weak self] in
			_ = await download.cancel()
			self?.pendingCancellations.removeValue(forKey: id)
		}
	}

	func cancel(_ id: Int) {
		guard let transfer = activeTransfers[id] else { return }
		finish(id: id, status: .cancelled)
		switch transfer.source {
			case let .webKit(download):
				cancelWebKitDownload(download)
			case let .task(task):
				task.cancel()
		}
	}

	func cancelActive(profileID: UUID? = nil) {
		for (key, pending) in pendingSaveAs where profileID == nil || pending.profileID == profileID {
			pendingSaveAs.removeValue(forKey: key)
			if let download = pending.download {
				cancelWebKitDownload(download)
			}
		}
		for item in items where item.status == .inProgress && (profileID == nil || item.sourceProfileID == profileID) {
			cancel(item.id)
		}
	}

	func cancelAllActive(timeout: Duration = .milliseconds(400)) async {
		cancelActive()
		let tasks = Array(pendingCancellations.values)
		guard !tasks.isEmpty else { return }
		_ = await withTimeout(timeout) {
			for task in tasks {
				await task.value
			}
		}
	}

	func showDefaultFolder() {
		NSWorkspace.shared.open(resolvedDownloadsDirectory())
	}

	func loadRecentEntries(limit: Int = 4, includePrivate: Bool = false) async -> [RecentDownloadEntry] {
		guard limit > 0 else { return [] }
		let currentActive = {
			self.items
				.filter { $0.status == .inProgress && (includePrivate || !$0.isPrivate) }
				.sorted { $0.startedAt > $1.startedAt }
				.map { RecentDownloadEntry(id: "active:\($0.id)", filename: $0.destinationURL?.lastPathComponent ?? $0.filename, fileURL: $0.destinationURL, date: $0.startedAt, activeItem: $0, isFilePresent: false) }
		}
		let currentCompleted = {
			self.items.compactMap { item -> (url: URL, key: URL, date: Date)? in
				guard item.status == .completed, includePrivate || !item.isPrivate, let url = item.destinationURL else { return nil }
				return (url, url.standardizedFileURL, item.endedAt ?? item.startedAt)
			}
		}
		let preScanActive = currentActive()
		if preScanActive.count >= limit {
			return Array(preScanActive.prefix(limit))
		}

		let dir = resolvedDownloadsDirectory()
		let extraKeys = currentCompleted().map(\.key)
		let (scanned, existingExternal) = await Task.detached(priority: .utility) {
			Self.scanAndCheckDownloads(in: dir, extraPaths: extraKeys)
		}.value

		let active = currentActive()
		if active.count >= limit {
			return Array(active.prefix(limit))
		}
		let activeURLs = Set(active.compactMap { $0.fileURL?.standardizedFileURL })
		var completedByKey: [URL: (url: URL, date: Date)] = [:]
		for entry in scanned where !activeURLs.contains(entry.key) {
			completedByKey[entry.key] = (entry.url, entry.date)
		}
		for candidate in currentCompleted() {
			guard !activeURLs.contains(candidate.key),
			      completedByKey[candidate.key] != nil || existingExternal.contains(candidate.key),
			      (completedByKey[candidate.key]?.date ?? .distantPast) < candidate.date else { continue }
			completedByKey[candidate.key] = (candidate.url, candidate.date)
		}
		let completed: [RecentDownloadEntry] = completedByKey.map { key, entry in
			RecentDownloadEntry(id: key.path(percentEncoded: false), filename: entry.url.lastPathComponent, fileURL: entry.url, date: entry.date, activeItem: nil, isFilePresent: true)
		}
		let sorted = completed.sorted {
			$0.date != $1.date ? $0.date > $1.date : $0.filename.localizedStandardCompare($1.filename) == .orderedAscending
		}
		return Array((active + sorted).prefix(limit))
	}

	private nonisolated static func scanAndCheckDownloads(in directory: URL, extraPaths: [URL]) -> ([(url: URL, key: URL, date: Date)], Set<URL>) {
		let keys: Set<URLResourceKey> = [.addedToDirectoryDateKey, .contentModificationDateKey, .isRegularFileKey, .isPackageKey, .isHiddenKey]
		let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
		var scanned: [(url: URL, key: URL, date: Date)] = []
		var scannedKeys = Set<URL>()
		for url in urls {
			guard url.lastPathComponent != ".localized",
			      let values = try? url.resourceValues(forKeys: keys),
			      values.isHidden != true, values.isRegularFile == true || values.isPackage == true else { continue }
			let key = url.standardizedFileURL
			scannedKeys.insert(key)
			scanned.append((url, key, values.addedToDirectoryDate ?? values.contentModificationDate ?? .distantPast))
		}
		var existingExternal = Set<URL>()
		let fm = FileManager.default
		for key in extraPaths where !scannedKeys.contains(key) {
			if fm.fileExists(atPath: key.path(percentEncoded: false)) {
				existingExternal.insert(key)
			}
		}
		return (scanned, existingExternal)
	}

	@discardableResult
	func trashFile(at url: URL) -> Bool {
		guard (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil else { return false }
		let standardized = url.standardizedFileURL
		_ = erase { $0.destinationURL?.standardizedFileURL == standardized }
		return true
	}

	func erase(matching predicate: (DownloadItem) -> Bool) -> [Int] {
		var erased: [Int] = []
		items.removeAll { item in
			guard item.status != .inProgress, predicate(item) else { return false }
			erased.append(item.id); onItemErased?(item.id, item.isPrivate)
			return true
		}
		if !erased.isEmpty {
			structureRevision &+= 1
		}
		return erased
	}

	func removeFile(forID id: Int, excludePrivate: Bool = false) throws {
		guard let item = items[id: id], !excludePrivate || !item.isPrivate else { throw CompatBridgeError("Download not found.") }
		if let url = item.destinationURL, FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
			try FileManager.default.removeItem(at: url)
		}
	}

	func clearPrivateDownloads() {
		_ = erase(matching: \.isPrivate)
	}

	// MARK: - WKDownloadDelegate

	func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
		guard download.delegate === self else { return nil }
		let dir = resolvedDownloadsDirectory()
		let safeName = Self.sanitizeFilename(suggestedFilename)
		let key = ObjectIdentifier(download)
		let id: Int
		let destination: URL
		if let pending = pendingSaveAs[key] {
			let win = pending.hostWindow ?? download.webView?.window
			let chosen = await chooseSaveDestination(suggestedFilename: safeName, directory: dir, hostWindow: win)
			guard pendingSaveAs.removeValue(forKey: key) != nil, let chosen, download.delegate === self else { return nil }
			try? FileManager.default.removeItem(at: chosen)
			destination = chosen
			id = registerWebKitTransfer(download, fromTabID: pending.tabID, fromProfileID: pending.profileID, isPrivate: pending.isPrivate, sourceWindow: win, filename: chosen.lastPathComponent)
		} else {
			id = activeID(for: download) ?? registerWebKitTransfer(download, fromTabID: nil, isPrivate: false, sourceWindow: download.webView?.window)
			destination = await Task.detached(priority: .userInitiated) { Self.uniqueDestinationURL(in: dir, filename: safeName) }.value
			guard download.delegate === self, activeTransfers[id] != nil else { return nil }
		}
		applyMetadata(id, destination: destination, mime: response.mimeType, totalBytes: response.expectedContentLength, markWritten: false)
		return destination
	}

	private func chooseSaveDestination(suggestedFilename: String, directory: URL, hostWindow: NSWindow?) async -> URL? {
		if let savePanelPresenter {
			return await savePanelPresenter(suggestedFilename, directory, hostWindow)
		}
		let panel = NSSavePanel()
		panel.directoryURL = directory
		panel.nameFieldStringValue = suggestedFilename
		panel.canCreateDirectories = true
		return await panel.presentModal(in: hostWindow) == .OK ? panel.url : nil
	}

	func downloadDidFinish(_ download: WKDownload) {
		pendingSaveAs.removeValue(forKey: ObjectIdentifier(download))
		guard let id = activeID(for: download) else { return }
		let completed = download.progress.completedUnitCount
		mutateItem(id) {
			if $0.totalBytes > 0 {
				$0.bytesWritten = $0.totalBytes
			} else if completed > 0 {
				$0.bytesWritten = completed
				$0.totalBytes = completed
			} else if let url = $0.destinationURL,
			          let size = (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.size] as? Int64)
			{
				$0.bytesWritten = size
				$0.totalBytes = size
			}
		}
		finish(id: id, status: .completed)
	}

	func download(_ download: WKDownload, didFailWithError error: any Error, resumeData _: Data?) {
		pendingSaveAs.removeValue(forKey: ObjectIdentifier(download))
		if let id = activeID(for: download) {
			finish(id: id, error: error)
		}
	}

	// MARK: - Filename & Destination Helpers

	nonisolated static func sanitizeFilename(_ raw: String) -> String {
		let stripped = raw
			.replacingOccurrences(of: "\0", with: "").replacingOccurrences(of: "..", with: "")
			.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").trimmed
		let filtered = String(stripped.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
		let cleaned = String(filtered.drop(while: { $0 == "." || $0 == "-" })).trimmed
		return cleaned.isEmpty ? "download" : String(cleaned.prefix(200))
	}

	nonisolated static func uniqueDestinationURL(in directory: URL, filename: String) -> URL {
		let safe = sanitizeFilename(filename)
		let fm = FileManager.default
		var candidate = directory.appending(path: safe, directoryHint: .notDirectory)
		if !fm.fileExists(atPath: candidate.path(percentEncoded: false)) {
			return candidate
		}
		let parsed = URL(filePath: safe, directoryHint: .notDirectory)
		let (stem, ext) = (parsed.deletingPathExtension().lastPathComponent, parsed.pathExtension)
		for n in 2...9999 {
			candidate = directory.appending(path: ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)", directoryHint: .notDirectory)
			if !fm.fileExists(atPath: candidate.path(percentEncoded: false)) {
				return candidate
			}
		}
		return directory.appending(path: ext.isEmpty ? "\(stem)-\(UUID().uuidString)" : "\(stem)-\(UUID().uuidString).\(ext)", directoryHint: .notDirectory)
	}

	private nonisolated static func parseRelativeDestination(_ rawPath: String, baseDirectory: URL) throws -> (dir: URL, file: String) {
		let normalized = rawPath.replacingOccurrences(of: "\\", with: "/")
		let parts = normalized.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
		guard !normalized.hasPrefix("/"), !normalized.contains("\0"),
		      !parts.isEmpty, !parts.contains(where: { $0 == ".." || $0 == "." || $0.isEmpty }) else
		{
			throw CompatBridgeError("Invalid relative download filename: \(rawPath)")
		}
		let base = baseDirectory.standardizedFileURL
		let dir = parts.dropLast().reduce(base) { $0.appending(path: sanitizeFilename($1), directoryHint: .isDirectory) }.standardizedFileURL
		guard dir.isContained(in: base) else { throw CompatBridgeError("Invalid relative download filename: \(rawPath)") }
		return (dir, sanitizeFilename(parts.last ?? "download"))
	}

	private nonisolated static func resolveRelativeDestination(_ rawPath: String, conflictAction: String, baseDirectory: URL) throws -> URL {
		let (dir, file) = try parseRelativeDestination(rawPath, baseDirectory: baseDirectory)
		return conflictAction == "overwrite" ? dir.appending(path: file, directoryHint: .notDirectory) : uniqueDestinationURL(in: dir, filename: file)
	}

	private func resolveProgrammaticDestination(suggested: String, conflictAction: String, saveAs: Bool, hostWindow: NSWindow?) async throws -> URL {
		let candidate = try Self.resolveRelativeDestination(suggested, conflictAction: conflictAction, baseDirectory: resolvedDownloadsDirectory())
		guard saveAs || conflictAction == "prompt" else { return candidate }
		guard let chosen = await chooseSaveDestination(suggestedFilename: candidate.lastPathComponent, directory: candidate.deletingLastPathComponent(), hostWindow: hostWindow) else {
			throw CompatBridgeError("Download canceled by the user.")
		}
		return chosen
	}

	private nonisolated static func parseDataURL(_ raw: String) throws -> (Data, String) {
		guard let comma = raw.firstIndex(of: ",") else { throw CompatBridgeError("Malformed data URL.") }
		let parts = raw[raw.index(raw.startIndex, offsetBy: 5)..<comma].split(separator: ";").map { String($0).trimmed }
		let payload = String(raw[raw.index(after: comma)...])
		let isBase64 = parts.contains { $0.caseInsensitiveCompare("base64") == .orderedSame }
		let mime = parts.first(where: { !$0.isEmpty && $0.caseInsensitiveCompare("base64") != .orderedSame && !$0.contains("=") }) ?? "application/octet-stream"
		let data: Data
		if isBase64 {
			guard (payload.count * 3) / 4 <= maxDataURLBytes else { throw CompatBridgeError("Download data URL exceeds size limit.") }
			guard let decoded = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) else { throw CompatBridgeError("Malformed data URL.") }
			data = decoded
		} else {
			data = Data((payload.removingPercentEncoding ?? payload).utf8)
		}
		guard data.count <= maxDataURLBytes else { throw CompatBridgeError("Download data URL exceeds size limit.") }
		return (data, mime)
	}

	// MARK: - Private Progress & Lifecycle

	private func resolvedDownloadsDirectory() -> URL {
		guard let destinationDirectory else { return URL.downloadsDirectory }
		try? FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
		return destinationDirectory
	}

	private func registerItem(
		sourceURL: URL, filename: String, mimeType: String? = nil, totalBytes: Int64 = -1,
		sourceTabID: UUID? = nil, sourceProfileID: UUID? = nil, isPrivate: Bool = false, sourceWindow: NSWindow? = nil, silent: Bool = false
	) -> DownloadItem {
		let item = DownloadItem(
			id: nextID, sourceURL: sourceURL, filename: filename, mimeType: mimeType,
			totalBytes: totalBytes, sourceTabID: sourceTabID, sourceProfileID: sourceProfileID, isPrivate: isPrivate
		)
		nextID += 1
		items.insert(item, at: 0)
		while items.count > 50, let lastFinished = items.lastIndex(where: { $0.status != .inProgress }) {
			let removed = items.remove(at: lastFinished)
			onItemErased?(removed.id, removed.isPrivate)
		}
		if !silent {
			lastStartedEvent = StartedDownloadEvent(id: item.id, windowNumber: sourceWindow?.windowNumber ?? NSApp.keyWindow?.windowNumber, isPrivate: isPrivate)
		}
		structureRevision &+= 1
		onItemCreated?(item)
		notifyTabDownloadStreams(for: item, ready: false)
		return item
	}

	private func commitDownload(id: Int, to destination: URL, mime: String?, fallbackSize: Int64, write: @escaping @Sendable (URL) throws -> Void) async {
		do {
			let fileSize = try await Task.detached(priority: .userInitiated) {
				try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
				try write(destination)
				return (try? FileManager.default.attributesOfItem(atPath: destination.path(percentEncoded: false))[.size] as? Int64) ?? fallbackSize
			}.value
			applyMetadata(id, destination: destination, mime: mime, totalBytes: fileSize, markWritten: true)
			finish(id: id, status: .completed)
		} catch {
			finish(id: id, status: .failed(error.localizedDescription))
		}
	}

	private func makeProgressObservations(_ progress: Progress, for id: Int) -> [NSKeyValueObservation] {
		let throttle = Mutex<(lastEmit: ContinuousClock.Instant?, lastTotal: Int64)>((nil, -1))
		let onProgress: @Sendable (Progress, NSKeyValueObservedChange<Int64>) -> Void = { [weak self] prog, _ in
			let (written, total) = (prog.completedUnitCount, prog.totalUnitCount)
			let shouldDispatch = throttle.withLock { state -> Bool in
				let now = ContinuousClock.now
				if !(total > 0 && (total != state.lastTotal || written >= total)), let last = state.lastEmit, now - last < .milliseconds(100) {
					return false
				}
				state.lastEmit = now
				if total > 0 {
					state.lastTotal = total
				}
				return true
			}
			guard shouldDispatch else { return }
			Task { @MainActor [weak self] in
				guard let self, items[id: id]?.status == .inProgress else { return }
				mutateItem(id, emitChange: false) {
					if written >= 0 {
						$0.bytesWritten = written
					}
					if total > 0 {
						$0.totalBytes = total
					}
				}
			}
		}
		return [
			progress.observe(\.completedUnitCount, options: [.new], changeHandler: onProgress),
			progress.observe(\.totalUnitCount, options: [.new], changeHandler: onProgress),
		]
	}

	private func applyMetadata(_ id: Int, destination: URL, mime: String?, totalBytes: Int64, markWritten: Bool) {
		let prevDest = items[id: id]?.destinationURL
		mutateItem(id) {
			$0.filename = destination.lastPathComponent
			$0.destinationURL = destination
			if let mime {
				$0.mimeType = mime
			}
			if totalBytes > 0 || (markWritten && totalBytes == 0) {
				$0.totalBytes = totalBytes
				if markWritten {
					$0.bytesWritten = totalBytes
				}
			}
		}
		if prevDest != destination {
			structureRevision &+= 1
		}
	}

	private func mutateItem(_ id: Int, emitChange: Bool = true, _ update: (inout DownloadItem) -> Void) {
		guard var current = items[id: id] else { return }
		let previous = current
		update(&current)
		items[id: id] = current
		guard emitChange, previous != current else { return }
		onItemChanged?(previous, current)
		if current.destinationURL != nil || current.status != .inProgress {
			notifyTabDownloadStreams(for: current, ready: true)
		}
	}

	private func finish(id: Int, error: any Error) {
		let ns = error as NSError
		let cancelled = error is CancellationError || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled)
		finish(id: id, status: cancelled ? .cancelled : .failed(error.localizedDescription))
	}

	private func finish(id: Int, status: DownloadStatus) {
		activeTransfers.removeValue(forKey: id)
		guard items[id: id]?.status == .inProgress else { return }
		mutateItem(id) { $0.status = status; $0.endedAt = .now }
		structureRevision &+= 1
	}
}

private final class DownloadTaskProgressDelegate: NSObject, URLSessionTaskDelegate, Sendable {
	private let onTask: @MainActor @Sendable (URLSessionTask) -> Void
	init(onTask: @escaping @MainActor @Sendable (URLSessionTask) -> Void) {
		self.onTask = onTask
	}

	func urlSession(_: URLSession, didCreateTask task: URLSessionTask) {
		Task { @MainActor in onTask(task) }
	}
}
