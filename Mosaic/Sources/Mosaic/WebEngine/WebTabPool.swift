import AppKit
import WebKit
import WebKitSPI
import Foundation

@MainActor
final class WebTabPool {
	let runtime: MosaicEngineRuntime
	let persistence: TabStatePersistence
	weak var store: BrowserStore?
	weak var host: MainWindowController?

	private var sessions: [UUID: WebTabSession] = [:]
	private var snapshotGenerations: [UUID: Int] = [:]
	private let snapshotCache: NSCache<NSUUID, NSImage> = {
		let cache = NSCache<NSUUID, NSImage>()
		cache.countLimit = 48
		return cache
	}()

	init(
		store: BrowserStore? = nil,
		runtime: MosaicEngineRuntime,
		persistence: TabStatePersistence = TabStatePersistence()
	) {
		self.store = store
		self.runtime = runtime
		self.persistence = persistence
	}

	var liveTabCount: Int {
		sessions.count
	}

	var liveSessions: [WebTabSession] {
		Array(sessions.values)
	}

	func session(for tabID: UUID) -> WebTabSession? {
		sessions[tabID]
	}

	func webView(for tabID: UUID) -> MosaicWebView? {
		sessions[tabID]?.webView
	}

	func cachedSnapshot(for tabID: UUID) -> NSImage? {
		snapshotCache.object(forKey: tabID as NSUUID)
	}

	func resolveSnapshot(for tabID: UUID, preferLive: Bool, isPrivate: Bool) async -> NSImage? {
		if preferLive {
			return await captureSnapshot(for: tabID)
		}
		if let cached = cachedSnapshot(for: tabID) {
			return cached
		}
		if !isPrivate, let cg = await persistence.loadSnapshot(for: tabID) {
			let image = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / 2, height: CGFloat(cg.height) / 2))
			snapshotCache.setObject(image, forKey: tabID as NSUUID)
			return image
		}
		return await captureSnapshot(for: tabID, onlyIfMissing: true)
	}

	@discardableResult
	func captureSnapshot(for tabID: UUID, onlyIfMissing: Bool = false) async -> NSImage? {
		if onlyIfMissing, let existing = cachedSnapshot(for: tabID) {
			return existing
		}
		guard let session = sessions[tabID],
		      session.webView.isInteractivePage,
		      session.webView.overlayState.error == nil,
		      session.runtimeState.sleepState != .suspended, !session.hasPendingRevealReload, session.webView.url != nil,
		      session.webView.bounds.width >= 32, session.webView.bounds.height >= 32 else
		{
			return cachedSnapshot(for: tabID)
		}
		let bounds = session.webView.bounds
		let rect = CGRect(x: 0, y: 0, width: bounds.width, height: min(bounds.height, bounds.width * 10 / 16))
		let persistsState = session.persistsSessionState
		let gen = snapshotGenerations[tabID, default: 0]
		let snapURL = session.webView.url
		let captured = await PerformanceMonitor.shared.measure("snapshot", minMs: 80, tally: true) {
			await session.webView.snapshot(rect: rect, width: 360)
		} fields: { img in
			["host": Perf.host(snapURL, private: session.isPrivate), "only_if_missing": onlyIfMissing, "ok": img.map { $0.size.width > 0 && $0.size.height > 0 } ?? false]
		}
		guard let image = captured,
		      image.size.width > 0, image.size.height > 0,
		      sessions[tabID] === session, snapshotGenerations[tabID, default: 0] == gen else
		{
			return cachedSnapshot(for: tabID)
		}
		snapshotCache.setObject(image, forKey: tabID as NSUUID)
		if persistsState, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
			let persistence = persistence
			Task { @MainActor [weak self] in
				guard self?.snapshotGenerations[tabID, default: 0] == gen else { return }
				await persistence.saveSnapshot(cg, for: tabID)
				if self?.snapshotGenerations[tabID, default: 0] != gen {
					await persistence.removeSnapshot(for: tabID)
				}
			}
		}
		return image
	}

	func invalidateSnapshot(for tabID: UUID) {
		snapshotGenerations[tabID, default: 0] &+= 1
		snapshotCache.removeObject(forKey: tabID as NSUUID)
		Task { await persistence.removeSnapshot(for: tabID) }
	}

	func ensureSession(
		tabID: UUID,
		profileID: UUID,
		url: URL?,
		isPrivate: Bool = false,
		extensionProfileID: UUID? = nil,
		isMuted: Bool = false,
		activate: Bool = true,
		existingConfiguration: WKWebViewConfiguration? = nil,
		restoreFromDisk: Bool = true
	) -> WebTabSession {
		var inMemoryRestore: (state: PersistedTabState, reason: PageBanner.ReloadReason)?
		var effectiveURL = url
		var effectiveMuted = isMuted

		if let existing = sessions[tabID] {
			if existing.runtimeState.sleepState == .suspended,
			   existing.pendingRevealReload != nil || existing.webView.webProcessPID <= 0
			{
				// WebKit leaves WebPageProxy::m_isSuspended set when a suspended process exits, so reload/load
				// throws NSInternalInconsistencyException on that WKWebView; recreate from in-memory state instead.
				inMemoryRestore = (
					PersistedTabState(
						interactionState: existing.webView.interactionState as? Data,
						sessionStorage: existing.suspendedSessionStorage
					),
					existing.pendingRevealReload ?? .problem
				)
				effectiveURL = existing.webView.displayedURL ?? url
				effectiveMuted = existing.webView.isAudioMuted
				sessions.removeValue(forKey: tabID)
				existing.tearDown()
			} else {
				if case .saving = existing.hibernationPhase {
					existing.hibernationPhase = .saving(reactivated: true)
				}
				if existing.activationTask == nil, existing.runtimeState.sleepState == .suspended {
					existing.suspendedSessionStorage = nil
					existing.activationTask = Task { [weak existing] in
						defer { existing?.activationTask = nil }
						await existing?.resumeOrReload()
					}
				}
				if activate {
					existing.warmSince = nil
					existing.isHibernationProtected = false
					existing.setSleepState(.active)
				} else if existing.runtimeState.sleepState == .suspended {
					existing.warmSince = existing.warmSince ?? Date()
					existing.setSleepState(.warm)
				}
				if existing.webView.frame.isEmpty, let frame = host?.defaultViewportFrame {
					existing.webView.frame = frame
				}
				return existing
			}
		}

		let webView = runtime.makeWebView(
			profileID: profileID, isPrivate: isPrivate, extensionProfileID: extensionProfileID,
			url: effectiveURL, existingConfiguration: existingConfiguration
		)
		if let frame = host?.defaultViewportFrame {
			webView.frame = frame
		}
		let session = registerSession(
			webView: webView, tabID: tabID, profileID: profileID, isPrivate: isPrivate, isMuted: effectiveMuted,
			initialHost: effectiveURL?.normalizedHost, initialSleepState: activate ? .active : .warm
		)

		if let restore = inMemoryRestore {
			session.preserveTerminationBannerOnNextNavigation(reason: restore.reason)
			session.activationTask = Task { [weak self, weak session, weak webView] in
				defer { session?.activationTask = nil }
				guard let self, let webView, self.sessions[tabID]?.webView === webView, !webView.isClosedPage else { return }
				await webView.restoreHibernationData(restore.state)
				guard !Task.isCancelled, self.sessions[tabID]?.webView === webView, !webView.isClosedPage else { return }
				if webView.url == nil, let effectiveURL {
					webView.loadNavigableURL(effectiveURL)
				}
			}
		} else if existingConfiguration == nil {
			if !restoreFromDisk || !session.persistsSessionState || url?.isWebExtension == true {
				if let url {
					webView.loadNavigableURL(url)
				}
			} else {
				session.activationTask = Task { [weak self, weak session, weak webView] in
					defer { session?.activationTask = nil }
					guard let self, let webView else { return }
					var span = PerformanceMonitor.shared.begin("tab.restore")
					let saved = await persistence.load(for: tabID)
					guard !Task.isCancelled, self.sessions[tabID]?.webView === webView, !webView.isClosedPage, !webView.isLoading, webView.url == nil else { return }
					await webView.restoreHibernationData(saved)
					guard !Task.isCancelled, self.sessions[tabID]?.webView === webView, !webView.isClosedPage else { return }
					span.finish { [
						"host": Perf.host(webView.url ?? url, private: isPrivate),
						"nav_kb": Perf.kb(saved.interactionState?.count ?? 0),
						"ss_kb": Perf.kb(saved.sessionStorage?.count ?? 0),
						"fallback_load": webView.url == nil && url != nil,
					] }
					if webView.url == nil, let url {
						webView.loadNavigableURL(url)
					}
				}
			}
		}
		return session
	}

	@discardableResult
	func adoptWebView(_ webView: MosaicWebView, tabID: UUID, profileID: UUID, isPrivate: Bool = false, isMuted: Bool = false) -> WebTabSession {
		if let existing = sessions.removeValue(forKey: tabID), existing.webView !== webView {
			existing.tearDown()
		}
		webView.removeFromSuperview()
		return registerSession(webView: webView, tabID: tabID, profileID: profileID, isPrivate: isPrivate, isMuted: isMuted)
	}

	private func registerSession(
		webView: MosaicWebView, tabID: UUID, profileID: UUID, isPrivate: Bool, isMuted: Bool,
		initialHost: String? = nil, initialSleepState: TabSleepState = .active
	) -> WebTabSession {
		webView.isAudioMuted = isMuted
		let session = WebTabSession(
			tabID: tabID, profileID: profileID, isPrivate: isPrivate, webView: webView,
			store: store, runtime: runtime, host: host, pool: self,
			initialHost: initialHost, initialSleepState: initialSleepState
		)
		sessions[tabID] = session
		runtime.extensionManager?.notifyTabOpened(tabID, profileID: profileID)
		return session
	}

	private func evictSession(for tabID: UUID) {
		guard let session = sessions.removeValue(forKey: tabID) else { return }
		session.tearDown()
		runtime.extensionManager?.notifyTabClosed(tabID, profileID: session.profileID)
	}

	func markWarm(_ tabID: UUID, at date: Date = Date()) {
		guard let session = sessions[tabID] else { return }
		session.warmSince = date
		if session.runtimeState.sleepState == .active {
			session.setSleepState(.warm)
		}
	}

	@discardableResult
	func suspendTab(_ tabID: UUID) async -> Bool {
		guard let session = sessions[tabID], session.runtimeState.sleepState == .warm, !session.hasPendingRevealReload else { return false }
		let url = session.webView.url
		return await PerformanceMonitor.shared.measure("tab.suspend", signpost: true) {
			_ = await captureSnapshot(for: tabID, onlyIfMissing: true)
			if !session.isPrivate, session.webView.isInteractivePage, session.runtimeState.isProcessResponsive {
				session.suspendedSessionStorage = try? await session.webView.fetchData(of: .sessionStorage)
			}
			guard sessions[tabID] === session, session.runtimeState.sleepState == .warm else { return false }
			session.webView.translation.handleSuspension()
			guard await session.webView.suspendPage(), sessions[tabID] === session else { return false }
			if session.runtimeState.sleepState == .warm {
				session.setSleepState(.suspended)
				return true
			}
			session.suspendedSessionStorage = nil
			await session.resumeOrReload()
			return false
		} fields: { ok in
			["host": Perf.host(url, private: session.isPrivate), "ok": ok]
		}
	}

	@discardableResult
	func hibernateTab(_ tabID: UUID, captureSnapshot shouldCaptureSnapshot: Bool = true, checkBeforeUnload: Bool = false) async -> Bool {
		guard let session = sessions[tabID], case .idle = session.hibernationPhase else { return false }
		if checkBeforeUnload, session.isHibernationProtected {
			return false
		}
		let url = session.webView.url
		return await PerformanceMonitor.shared.measure("tab.hibernate", signpost: true) {
			session.hibernationPhase = .saving(reactivated: false)
			defer { session.hibernationPhase = .idle }
			if checkBeforeUnload, !(await session.probeBeforeUnloadForLifecycle()) {
				return false
			}
			guard sessions[tabID] === session, case .saving(reactivated: false) = session.hibernationPhase, !session.webView.isClosedPage else { return false }
			if shouldCaptureSnapshot {
				_ = await captureSnapshot(for: tabID, onlyIfMissing: true)
			}
			await persistState(of: session, for: tabID)
			guard sessions[tabID] === session, case .saving(reactivated: false) = session.hibernationPhase, !session.webView.isClosedPage else {
				if sessions[tabID] == nil {
					await persistence.remove(for: tabID)
				}
				return false
			}
			evictSession(for: tabID)
			store?.setSleepState(.hibernated, for: tabID)
			return true
		} fields: { ok in
			["host": Perf.host(url, private: session.isPrivate), "ok": ok]
		}
	}

	func closeTab(_ tabID: UUID, keepSnapshot: Bool = false) {
		if !keepSnapshot {
			snapshotGenerations[tabID, default: 0] &+= 1
			snapshotCache.removeObject(forKey: tabID as NSUUID)
		}
		evictSession(for: tabID)
		Task { await persistence.remove(for: tabID, keepSnapshot: keepSnapshot) }
	}

	func flushAllStates() async {
		let targets = sessions.filter { $0.value.persistsSessionState }
		guard !targets.isEmpty else { return }
		await withTaskGroup(of: Void.self) { group in
			group.addTask {
				await withTaskGroup(of: Void.self) { inner in
					for (tabID, session) in targets {
						inner.addTask { await self.persistState(of: session, for: tabID) }
					}
				}
			}
			group.addTask { try? await Task.sleep(for: .milliseconds(1500)) }
			_ = await group.next()
			group.cancelAll()
		}
	}

	private func persistState(of session: WebTabSession, for tabID: UUID) async {
		guard session.persistsSessionState else { return }
		let skipLiveFetch = !session.webView.isInteractivePage || session.runtimeState.sleepState == .suspended || !session.runtimeState.isProcessResponsive || session.hasPendingRevealReload
		let state: PersistedTabState = skipLiveFetch
			? PersistedTabState(interactionState: session.webView.interactionState as? Data, sessionStorage: session.suspendedSessionStorage)
			: await session.webView.captureHibernationData()
		await persistence.save(state, for: tabID)
	}
}
