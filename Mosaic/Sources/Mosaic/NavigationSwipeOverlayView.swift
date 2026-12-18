import AppKit
import WebKit
import SwiftUI
import Observation
import Foundation

// MARK: - Gesture State Machine

private enum SwipeTuning {
	static let deadzone: CGFloat = 6
	static let activationDistance: CGFloat = 68
	static let cancelHysteresis: CGFloat = 0.72
	static let maxConsumedHorizontal: CGFloat = 32
	static let rowStepDistance: CGFloat = 28
	static let expandedCancelDistance: CGFloat = 44
}

struct NavigationSwipeTracker: Sendable {
	enum Direction: Equatable, Sendable {
		case back, forward
		init(deltaX: CGFloat) { self = deltaX > 0 ? .back : .forward }
	}

	enum Intercept: Equatable, Sendable { case passThrough, passThroughHorizontalOnly, consume }
	enum Outcome: Equatable, Sendable { case none, commit(Direction, Int), cancel }
	enum TimerKind: Equatable, Sendable { case none, revealTitle, holdExpand, phaselessIdle }

	struct Presentation: Equatable, Sendable {
		enum Stage: Equatable, Sendable { case pulling, ready, readyWithTitle, expanded }
		enum Mode: Equatable, Sendable {
			case pulling(progress: CGFloat)
			case ready(overpull: CGFloat, showTitle: Bool)
			case expanded(selectedIndex: Int)
		}

		var direction: Direction
		var mode: Mode

		var stage: Stage {
			switch mode {
				case .pulling: .pulling
				case let .ready(_, showTitle): showTitle ? .readyWithTitle : .ready
				case .expanded: .expanded
			}
		}

		var pullProgress: CGFloat? { if case let .pulling(p) = mode { p } else { nil } }
		var selectedIndex: Int? { if case let .expanded(i) = mode { i } else { nil } }
	}

	struct ScrollSample: Equatable, Sendable {
		var dx: CGFloat
		var dy: CGFloat = 0
		var precise = true
		var inverted = true
		var phase: NSEvent.Phase = []
		var momentum: NSEvent.Phase = []
		var time: TimeInterval = 0

		var isPhased: Bool { !phase.isEmpty }
		var isMomentum: Bool { !momentum.isEmpty }
		var normX: CGFloat { precise ? dx : dx * 26 }
		var normY: CGFloat { precise ? dy : dy * 26 }
		var physicalDownY: CGFloat { inverted ? normY : -normY }
	}

	static let activationDistance = SwipeTuning.activationDistance

	private struct PreLock: Sendable {
		var startTime: TimeInterval
		var claimedByPage = false
		var total = CGPoint.zero
		var unhandled = CGPoint.zero
		var pendingX: [(time: TimeInterval, absX: CGFloat)] = []
		var consumedX: CGFloat = 0

		mutating func recordForwarded(_ s: ScrollSample) {
			guard !claimedByPage else { return }
			total.x += s.normX
			total.y += s.normY
			if abs(total.y) >= SwipeTuning.deadzone, abs(total.y) > abs(total.x) * 1.15 {
				claimedByPage = true
				return
			}
			guard abs(s.normX) > 0.01 else { return }
			if pendingX.count >= 40 {
				consumedX += pendingX.removeFirst().absX
				if consumedX >= SwipeTuning.maxConsumedHorizontal {
					claimedByPage = true
					return
				}
			}
			pendingX.append((s.time, abs(s.normX)))
		}

		mutating func recordUnhandled(_ s: ScrollSample) -> Bool {
			guard !claimedByPage, s.time >= startTime - 0.005 else { return false }
			while let first = pendingX.first, first.time < s.time - 0.0005 {
				consumedX += first.absX
				pendingX.removeFirst()
			}
			if let first = pendingX.first, first.time <= s.time + 0.0005 {
				consumedX += max(0, first.absX - abs(s.normX))
				pendingX.removeFirst()
			}
			if consumedX >= SwipeTuning.maxConsumedHorizontal {
				claimedByPage = true
				return false
			}
			unhandled.x += s.normX
			unhandled.y += s.normY
			return true
		}
	}

	private struct Active: Sendable {
		enum Phase: Sendable {
			case pulling
			case ready(showTitle: Bool)
			case expanded(selectedIndex: Int, itemCount: Int, verticalAccum: CGFloat, cancelAccum: CGFloat)
		}

		var direction: Direction
		var isPhaseless: Bool
		var lastAppliedTime: TimeInterval
		var drag: CGFloat
		var phase: Phase

		var presentation: Presentation {
			switch phase {
				case .pulling:
					Presentation(direction: direction, mode: .pulling(progress: min(1, max(0, drag / SwipeTuning.activationDistance))))
				case let .ready(showTitle):
					Presentation(direction: direction, mode: .ready(overpull: max(0, drag - SwipeTuning.activationDistance), showTitle: showTitle))
				case let .expanded(idx, _, _, _):
					Presentation(direction: direction, mode: .expanded(selectedIndex: idx))
			}
		}

		mutating func update(with s: ScrollSample) {
			lastAppliedTime = max(lastAppliedTime, s.time)
			let (dx, dy) = (s.normX, s.normY)
			let signedX = direction == .back ? dx : -dx
			let maxDrag = SwipeTuning.activationDistance + 120

			switch phase {
				case .pulling:
					drag = max(-12, min(maxDrag, drag + signedX))
					if drag >= SwipeTuning.activationDistance { phase = .ready(showTitle: false) }
				case .ready:
					drag = max(0, min(maxDrag, drag + signedX))
					if drag < SwipeTuning.activationDistance * SwipeTuning.cancelHysteresis { phase = .pulling }
				case .expanded(var selectedIndex, let itemCount, var verticalAccum, var cancelAccum):
					let backPull = -signedX
					if backPull > 0, abs(dx) > abs(dy) * 1.35 {
						cancelAccum += backPull
					} else if backPull < 0 {
						cancelAccum = max(0, cancelAccum + backPull)
					}
					if cancelAccum >= SwipeTuning.expandedCancelDistance {
						drag = SwipeTuning.activationDistance * 0.45
						phase = .pulling
						return
					}
					if itemCount > 1, s.physicalDownY != 0, abs(dy) >= abs(dx) * 0.55 || abs(dx) < 3 {
						verticalAccum += s.physicalDownY
						let steps = Int((verticalAccum / SwipeTuning.rowStepDistance).rounded(.towardZero))
						if steps != 0 {
							let rawNext = selectedIndex + steps
							let clamped = min(itemCount - 1, max(0, rawNext))
							verticalAccum = clamped == rawNext ? verticalAccum - CGFloat(steps) * SwipeTuning.rowStepDistance : 0
							selectedIndex = clamped
						}
					}
					phase = .expanded(selectedIndex: selectedIndex, itemCount: itemCount, verticalAccum: verticalAccum, cancelAccum: cancelAccum)
			}
		}
	}

	private enum State: Sendable {
		case idle
		case preLock(PreLock)
		case active(Active)
	}

	private var state: State = .idle
	private var suppressingMomentum = false

	var presentation: Presentation? { if case let .active(a) = state { a.presentation } else { nil } }
	var isActive: Bool { if case .active = state { true } else { false } }
	var isPhaseless: Bool { if case let .active(a) = state { a.isPhaseless } else { false } }

	func desiredTimer(entryCount: Int) -> TimerKind {
		guard case let .active(active) = state else { return .none }
		if active.isPhaseless { return .phaselessIdle }
		if case let .ready(showTitle) = active.phase {
			if !showTitle { return .revealTitle }
			if entryCount > 1 { return .holdExpand }
		}
		return .none
	}

	mutating func observeForwarded(_ s: ScrollSample, canBack: Bool, canForward: Bool) -> Intercept {
		guard !isActive else { return .consume }
		if suppressingMomentum {
			if s.isMomentum {
				if s.momentum.contains(.ended) || s.momentum.contains(.cancelled) { suppressingMomentum = false }
				return .consume
			}
			if s.phase.contains(.mayBegin) || s.phase.contains(.began) || !s.isPhased { suppressingMomentum = false }
		}
		guard !s.isMomentum else { return .passThrough }
		if s.phase.contains(.mayBegin) {
			state = .preLock(PreLock(startTime: s.time))
			return .passThrough
		}
		if s.phase.contains(.ended) || s.phase.contains(.cancelled) {
			if case .preLock = state { state = .idle }
			return .passThrough
		}
		if s.phase.contains(.began) || s.phase.contains(.changed) {
			var preLock: PreLock = if !s.phase.contains(.began), case let .preLock(existing) = state { existing } else { PreLock(startTime: s.time) }
			preLock.recordForwarded(s)
			state = .preLock(preLock)
			return shouldStripVertical(s, total: preLock.total, claimed: preLock.claimedByPage, canBack: canBack, canForward: canForward)
				? .passThroughHorizontalOnly : .passThrough
		}
		return shouldStripVertical(s, total: CGPoint(x: s.normX, y: s.normY), claimed: false, canBack: canBack, canForward: canForward)
			? .passThroughHorizontalOnly : .passThrough
	}

	mutating func observeUnhandled(_ s: ScrollSample, canBack: Bool, canForward: Bool) {
		guard !s.isMomentum, !s.phase.contains(.ended), !s.phase.contains(.cancelled), !s.phase.contains(.mayBegin) else { return }
		let (dx, dy) = (s.normX, s.normY)
		guard dx != 0 || dy != 0 else { return }

		switch state {
			case var .active(active):
				if s.time > active.lastAppliedTime {
					active.update(with: s)
					state = .active(active)
				}

			case var .preLock(preLock) where s.isPhased:
				guard preLock.recordUnhandled(s) else { state = .preLock(preLock); return }
				state = .preLock(preLock)
				let dominanceY = max(abs(preLock.total.y), abs(preLock.unhandled.y))
				guard abs(preLock.unhandled.x) >= SwipeTuning.deadzone, abs(preLock.unhandled.x) > dominanceY * 1.25 else { return }
				let dir = Direction(deltaX: preLock.unhandled.x)
				guard canNavigate(dir, canBack: canBack, canForward: canForward) else {
					preLock.claimedByPage = true
					state = .preLock(preLock)
					return
				}
				activate(dir, drag: max(0, abs(preLock.unhandled.x) - SwipeTuning.deadzone), phaseless: false, time: s.time)

			case .idle, .preLock:
				guard !s.isPhased, abs(dx) >= 1, abs(dx) > abs(dy) * 1.25 else { return }
				let dir = Direction(deltaX: dx)
				guard canNavigate(dir, canBack: canBack, canForward: canForward) else { return }
				activate(dir, drag: abs(dx), phaseless: true, time: s.time)
		}
	}

	mutating func trackActive(_ s: ScrollSample) -> (consume: Bool, outcome: Outcome) {
		guard case var .active(active) = state else { return (false, .none) }
		if s.isMomentum { return (true, .none) }
		if active.isPhaseless, !s.isPhased {
			if abs(s.normY) > abs(s.normX) * 1.15, abs(s.normY) > 0 {
				state = .idle
				return (false, .cancel)
			}
			active.update(with: s)
			state = .active(active)
			return (true, .none)
		}
		if s.phase.contains(.mayBegin) || s.phase.contains(.began) {
			state = .idle
			return (false, .cancel)
		}
		if s.phase.contains(.cancelled) || s.phase.contains(.ended) {
			let outcome: Outcome = switch (s.phase.contains(.ended), active.phase) {
				case (true, .ready): .commit(active.direction, 0)
				case let (true, .expanded(idx, _, _, _)): .commit(active.direction, idx)
				default: .cancel
			}
			state = .idle
			suppressingMomentum = true
			return (!(s.dx == 0 && s.dy == 0), outcome)
		}
		if s.phase.contains(.changed) || s.phase.contains(.stationary) {
			active.update(with: s)
			state = .active(active)
		}
		return (true, .none)
	}

	@discardableResult
	mutating func revealTitle() -> Bool {
		guard case var .active(active) = state, case .ready(false) = active.phase, !active.isPhaseless else { return false }
		active.phase = .ready(showTitle: true)
		state = .active(active)
		return true
	}

	@discardableResult
	mutating func expand(itemCount: Int) -> Bool {
		guard case var .active(active) = state, case .ready = active.phase, !active.isPhaseless, itemCount > 1 else { return false }
		active.phase = .expanded(selectedIndex: 0, itemCount: itemCount, verticalAccum: 0, cancelAccum: 0)
		state = .active(active)
		return true
	}

	mutating func phaselessTimeout() -> Outcome {
		guard case let .active(active) = state, active.isPhaseless else { return .none }
		let outcome: Outcome = if case .ready = active.phase { .commit(active.direction, 0) } else { .cancel }
		state = .idle
		return outcome
	}

	@discardableResult
	mutating func cancel() -> Bool {
		let wasActive = isActive
		state = .idle
		suppressingMomentum = false
		return wasActive
	}

	private func canNavigate(_ dir: Direction, canBack: Bool, canForward: Bool) -> Bool {
		dir == .back ? canBack : canForward
	}

	private func shouldStripVertical(_ s: ScrollSample, total: CGPoint, claimed: Bool, canBack: Bool, canForward: Bool) -> Bool {
		!claimed && s.dy != 0
			&& abs(s.normX) > abs(s.normY) * 1.5
			&& abs(total.x) > abs(total.y) * 1.5
			&& canNavigate(Direction(deltaX: total.x), canBack: canBack, canForward: canForward)
	}

	private mutating func activate(_ dir: Direction, drag rawDrag: CGFloat, phaseless: Bool, time: TimeInterval) {
		let drag = min(SwipeTuning.activationDistance + 120, rawDrag)
		let phase: Active.Phase = drag >= SwipeTuning.activationDistance ? .ready(showTitle: false) : .pulling
		state = .active(Active(direction: dir, isPhaseless: phaseless, lastAppliedTime: time, drag: drag, phase: phase))
	}
}

private extension NavigationSwipeTracker.ScrollSample {
	@MainActor init(_ event: NSEvent) {
		self.init(
			dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
			precise: event.hasPreciseScrollingDeltas, inverted: event.isDirectionInvertedFromDevice,
			phase: event.phase, momentum: event.momentumPhase, time: event.timestamp
		)
	}
}

private extension NSEvent {
	func strippingVerticalScroll() -> NSEvent {
		guard scrollingDeltaY != 0, let copy = cgEvent?.copy() else { return self }
		copy.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 0)
		copy.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0)
		copy.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: 0)
		return NSEvent(cgEvent: copy) ?? self
	}
}

// MARK: - Overlay Host View

@MainActor
final class NavigationSwipeOverlayView: NSView {
	static let maxHistoryItems = 8

	struct Entry: Identifiable, Equatable {
		enum Target: Equatable {
			case history(MosaicWebView.BackForwardEntry)
			case searchHistory
		}

		let id = UUID()
		let title: String
		let faviconHost: String?
		let monogram: String?
		let target: Target
	}

	@MainActor @Observable
	final class DisplayState {
		var presentation: NavigationSwipeTracker.Presentation?
		var entries: [Entry] = []
	}

	var titleRevealDelay: Duration = .milliseconds(180)
	var holdExpandDelay: Duration = .milliseconds(320)
	var phaselessIdleTimeout: Duration = .milliseconds(220)

	let state = DisplayState()
	private(set) var tracker = NavigationSwipeTracker()

	private weak var targetWebView: MosaicWebView?
	private let hostingView: NSHostingView<NavigationSwipeHUD>
	private var timerTask: Task<Void, Never>?
	private var eventMonitor: Any?
	private var errorOverlayVisible = false
	private var windowObservers: [NotificationCenter.ObservationToken] = []

	override init(frame frameRect: NSRect) {
		hostingView = NSHostingView(rootView: NavigationSwipeHUD(state: state))
		super.init(frame: frameRect)
		isHidden = true
		wantsLayer = true
		hostingView.sizingOptions = []
		hostingView.safeAreaRegions = []
		mountAutoresizing(hostingView)
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) { fatalError("init(coder:) is unavailable") }

	override func hitTest(_: NSPoint) -> NSView? { nil }

	override func viewDidMoveToWindow() {
		super.viewDidMoveToWindow()
		windowObservers.forEach(NotificationCenter.default.removeObserver)
		windowObservers.removeAll()
		guard let window else { cancel(animated: false); return }
		windowObservers = [
			NotificationCenter.default.addObserver(of: window, for: .didResignKey) { [weak self] _ in self?.cancel(animated: false) },
			NotificationCenter.default.addObserver(of: window, for: .willClose) { [weak self] _ in self?.cancel(animated: false) },
		]
		syncEventMonitor()
	}

	func retarget(_ webView: MosaicWebView?) {
		guard targetWebView !== webView else { return }
		if targetWebView?.navigationSwipe === self { targetWebView?.navigationSwipe = nil }
		cancel(animated: false)
		targetWebView = webView
		webView?.navigationSwipe = self
	}

	func setErrorOverlayVisible(_ visible: Bool) {
		guard errorOverlayVisible != visible else { return }
		errorOverlayVisible = visible
		syncEventMonitor()
	}

	func cancel(animated: Bool = true) {
		clearTimer()
		let hadSession = tracker.cancel() || state.presentation != nil || !state.entries.isEmpty
		syncEventMonitor()
		if hadSession { dismissVisuals(animated: animated) }
	}

	func filterScrollWheel(_ event: NSEvent) -> NSEvent? {
		guard let webView = targetWebView else { return event }
		let sample = NavigationSwipeTracker.ScrollSample(event)
		if tracker.isActive {
			if routeActiveScroll(sample, on: webView) { return nil }
			guard sample.phase.contains(.mayBegin) || sample.phase.contains(.began) else { return event }
		}
		let intercept = tracker.observeForwarded(
			sample,
			canBack: webView.canGoBack && webView.isPinnedToLeftSide,
			canForward: webView.canGoForward && webView.isPinnedToRightSide
		)
		return intercept.apply(to: event)
	}

	func handleUnhandledWheelEvent(_ event: NSEvent) {
		guard let webView = targetWebView else { return }
		sync(for: webView) { tracker in
			tracker.observeUnhandled(
				.init(event),
				canBack: webView.canGoBack && webView.isPinnedToLeftSide,
				canForward: webView.canGoForward && webView.isPinnedToRightSide
			)
			return .none
		}
	}

	func handleDiscreteSwipe(_ event: NSEvent) -> Bool {
		guard let webView = targetWebView, event.deltaX != 0 else { return false }
		let dir = NavigationSwipeTracker.Direction(deltaX: event.deltaX)
		guard dir == .back ? webView.canGoBack : webView.canGoForward else { return false }

		cancel(animated: false)
		isHidden = false
		layoutSubtreeIfNeeded()
		withAnimation(canAnimateMotion ? .spring(duration: 0.30, bounce: 0.16) : nil) {
			state.presentation = .init(direction: dir, mode: .ready(overpull: 0, showTitle: false))
		}
		NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
		schedule(after: .milliseconds(260)) { [weak self] in self?.dismissVisuals(animated: true) }
		_ = dir == .back ? webView.goBack() : webView.goForward()
		return true
	}

	func filterErrorOverlayScrollWheel(_ event: NSEvent) -> NSEvent? {
		guard let webView = targetWebView else { return event }
		let sample = NavigationSwipeTracker.ScrollSample(event)
		if tracker.isActive {
			if routeActiveScroll(sample, on: webView) { return nil }
			guard sample.phase.contains(.mayBegin) || sample.phase.contains(.began) else { return event }
		}
		var intercept: NavigationSwipeTracker.Intercept = .passThrough
		sync(for: webView) { tracker in
			let decision = tracker.observeForwarded(sample, canBack: webView.canGoBack, canForward: webView.canGoForward)
			if decision != .consume {
				tracker.observeUnhandled(sample, canBack: webView.canGoBack, canForward: webView.canGoForward)
			}
			intercept = tracker.isActive ? .consume : decision
			return .none
		}
		return intercept.apply(to: event)
	}

	func handleMonitoredEvent(_ event: NSEvent) -> NSEvent? {
		switch event.type {
			case .scrollWheel:
				guard event.window === window, let webView = targetWebView else { return event }
				let sample = NavigationSwipeTracker.ScrollSample(event)
				if tracker.isActive {
					if routeActiveScroll(sample, on: webView) { return nil }
					guard errorOverlayVisible, sample.phase.contains(.began) || sample.phase.contains(.mayBegin),
					      bounds.contains(convert(event.locationInWindow, from: nil)) else { return event }
					return filterErrorOverlayScrollWheel(event)
				}
				guard errorOverlayVisible, bounds.contains(convert(event.locationInWindow, from: nil)) else { return event }
				return filterErrorOverlayScrollWheel(event)
			case .keyDown:
				guard tracker.isActive, event.keyCode == 53 else { return event }
				cancel(animated: true)
				return nil
			default:
				guard tracker.isActive else { return event }
				cancel(animated: true)
				return event
		}
	}

	// MARK: - State Sync & Navigation

	private func routeActiveScroll(_ sample: NavigationSwipeTracker.ScrollSample, on webView: MosaicWebView) -> Bool {
		var consumed = false
		sync(for: webView) { tracker in
			let result = tracker.trackActive(sample)
			consumed = result.consume
			return result.outcome
		}
		return consumed
	}

	private func sync(for webView: MosaicWebView, _ mutate: (inout NavigationSwipeTracker) -> NavigationSwipeTracker.Outcome) {
		let prev = tracker.presentation
		let outcome = mutate(&tracker)

		if outcome != .none {
			clearTimer()
			syncEventMonitor()
			let entries = state.entries
			dismissVisuals(animated: true)
			if case let .commit(dir, idx) = outcome {
				execute(direction: dir, selectedIndex: idx, entries: entries, on: webView)
			}
			return
		}

		guard let next = tracker.presentation else { return }

		if prev == nil {
			clearTimer()
			state.entries = []
			isHidden = false
			syncEventMonitor()
			if next.stage == .ready { layoutSubtreeIfNeeded() }
		}
		if state.entries.isEmpty, next.stage == .readyWithTitle || next.stage == .expanded {
			state.entries = buildEntries(for: webView, direction: next.direction)
		}

		if let pattern = haptic(from: prev, to: next) {
			NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .default)
		}
		withAnimation(transitionAnimation(from: prev, to: next)) {
			state.presentation = next
		}
		syncTimer(for: webView, prev: prev)
	}

	private func transitionAnimation(
		from prev: NavigationSwipeTracker.Presentation?,
		to next: NavigationSwipeTracker.Presentation
	) -> Animation? {
		guard canAnimateMotion else { return nil }
		if prev?.stage != next.stage {
			return prev == nil && next.stage == .pulling ? nil : .spring(duration: 0.30, bounce: 0.16)
		}
		if prev?.selectedIndex != next.selectedIndex { return .spring(duration: 0.22, bounce: 0.14) }
		return next.stage == .pulling && tracker.isPhaseless ? .easeOut(duration: 0.09) : nil
	}

	private func haptic(
		from prev: NavigationSwipeTracker.Presentation?,
		to next: NavigationSwipeTracker.Presentation
	) -> NSHapticFeedbackManager.FeedbackPattern? {
		if prev?.stage != next.stage {
			return switch next.stage {
				case .ready: .alignment
				case .readyWithTitle: nil
				case .expanded: .levelChange
				case .pulling: prev?.stage == .expanded ? .alignment : nil
			}
		}
		return prev?.selectedIndex != next.selectedIndex ? .alignment : nil
	}

	private func syncTimer(for webView: MosaicWebView, prev: NavigationSwipeTracker.Presentation?) {
		switch tracker.desiredTimer(entryCount: state.entries.count) {
			case .none:
				clearTimer()
			case .revealTitle:
				guard prev?.stage != .ready else { return }
				schedule(after: titleRevealDelay) { [weak self, weak webView] in
					guard let self, let webView else { return }
					self.sync(for: webView) { t in _ = t.revealTitle(); return .none }
				}
			case .holdExpand:
				guard prev?.stage != .readyWithTitle else { return }
				schedule(after: holdExpandDelay) { [weak self, weak webView] in
					guard let self, let webView else { return }
					self.sync(for: webView) { t in _ = t.expand(itemCount: self.state.entries.count); return .none }
				}
			case .phaselessIdle:
				schedule(after: phaselessIdleTimeout) { [weak self, weak webView] in
					guard let self, let webView else { return }
					self.sync(for: webView) { $0.phaselessTimeout() }
				}
		}
	}

	private func dismissVisuals(animated: Bool) {
		guard animated && canAnimateMotion else {
			state.presentation = nil
			state.entries = []
			isHidden = true
			return
		}
		withAnimation(.timingCurve(0.4, 0.0, 0.85, 1.0, duration: 0.16)) {
			state.presentation = nil
		} completion: { [weak self] in
			guard let self, self.state.presentation == nil else { return }
			self.state.entries = []
			self.isHidden = true
		}
	}

	private func execute(direction: NavigationSwipeTracker.Direction, selectedIndex: Int, entries: [Entry], on webView: MosaicWebView) {
		guard entries.indices.contains(selectedIndex) else {
			_ = direction == .back ? webView.goBack() : webView.goForward()
			return
		}
		switch entries[selectedIndex].target {
			case let .history(item): webView.navigate(to: item)
			case .searchHistory: AppAction.showHistory.send()
		}
	}

	private func buildEntries(for webView: MosaicWebView, direction: NavigationSwipeTracker.Direction) -> [Entry] {
		let isPersistent = webView.configuration.websiteDataStore.isPersistent
		var entries = webView.backForwardEntries(back: direction == .back, limit: Self.maxHistoryItems).map { entry in
			Entry(
				title: entry.title,
				faviconHost: isPersistent ? entry.url.host(percentEncoded: false) : nil,
				monogram: URLResolver.monogram(for: entry.url.absoluteString, title: entry.title),
				target: .history(entry)
			)
		}
		if direction == .back, !entries.isEmpty, isPersistent {
			entries.append(Entry(title: "Search History", faviconHost: nil, monogram: nil, target: .searchHistory))
		}
		return entries
	}

	private func clearTimer() {
		timerTask?.cancel()
		timerTask = nil
	}

	private func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) {
		clearTimer()
		timerTask = Task { @MainActor [weak self] in
			try? await Task.sleep(for: delay)
			guard self != nil, !Task.isCancelled else { return }
			action()
		}
	}

	private func syncEventMonitor() {
		let needed = window != nil && (tracker.isActive || errorOverlayVisible)
		guard needed else {
			if let eventMonitor { NSEvent.removeMonitor(eventMonitor); self.eventMonitor = nil }
			return
		}
		guard eventMonitor == nil else { return }
		eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
			self?.handleMonitoredEvent(event) ?? event
		}
	}
}

private extension NavigationSwipeTracker.Intercept {
	@MainActor func apply(to event: NSEvent) -> NSEvent? {
		switch self {
			case .consume: nil
			case .passThroughHorizontalOnly: event.strippingVerticalScroll()
			case .passThrough: event
		}
	}
}

// MARK: - Liquid Glass HUD

private struct NavigationSwipeHUD: View {
	let state: NavigationSwipeOverlayView.DisplayState

	@Environment(\.accessibilityReduceMotion) private var reduceMotion
	@Environment(\.colorScheme) private var colorScheme
	@Namespace private var selectionNS

	var body: some View {
		ZStack {
			Color.clear
			if let presentation = state.presentation {
				let isBack = presentation.direction == .back
				SwipeHUDLayout(isBack: isBack, isExpanded: presentation.stage == .expanded, edgeInset: edgeInset(for: presentation)) {
					morphingControl(presentation)
						.scaleEffect(presentation.pullProgress.map { 0.84 + 0.16 * sqrt($0) } ?? 1, anchor: isBack ? .leading : .trailing)
						.opacity(presentation.pullProgress.map { Double(min(1, max(0.08, $0 * 2.8))) } ?? 1)
				}
				.transition(.opacity.combined(with: .offset(x: isBack ? -20 : 20)))
			}
		}
		.allowsHitTesting(false)
	}

	private func edgeInset(for p: NavigationSwipeTracker.Presentation) -> CGFloat {
		switch p.mode {
			case let .pulling(progress): -24 + (1 - pow(1 - progress, 2.2)) * 42
			case let .ready(overpull, _): 18 + 8 * (1 - exp(-overpull / 55))
			case .expanded: 18
		}
	}

	private func morphingControl(_ presentation: NavigationSwipeTracker.Presentation) -> some View {
		let isBack = presentation.direction == .back
		let showsTitle = presentation.stage == .readyWithTitle
		let isExpanded = presentation.stage == .expanded
		let pullProgress = presentation.pullProgress
		let cornerRadius: CGFloat = isExpanded ? 18 : 22
		let nudge = (pullProgress ?? 0) * (reduceMotion ? 0 : 2) * (isBack ? 1 : -1)
		let primaryTitle = state.entries.first?.title ?? (isBack ? "Back" : "Forward")

		let arrow = Image(systemName: isBack ? "arrow.left" : "arrow.right")
			.font(.system(size: 15.5, weight: .semibold))
			.foregroundStyle(.primary.opacity(pullProgress.map { 0.74 + 0.26 * Double($0) } ?? 1))
			.offset(x: nudge)
			.frame(width: 20, height: 20)

		let title = Text(primaryTitle)
			.font(.system(size: 13.5, weight: .semibold))
			.foregroundStyle(.primary)
			.lineLimit(1).truncationMode(.tail)
			.transition(.opacity.combined(with: .scale(scale: 0.94, anchor: isBack ? .leading : .trailing)))

		return ZStack(alignment: isBack ? .topLeading : .topTrailing) {
			if let selectedIndex = presentation.selectedIndex {
				VStack(alignment: .leading, spacing: 2) {
					ForEach(state.entries.enumerated(), id: \.element.id) { idx, entry in
						VStack(spacing: 0) {
							if entry.target == .searchHistory, idx > 0 {
								Rectangle().fill(.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
									.frame(height: 0.5).padding(.horizontal, 10).padding(.vertical, 3)
							}
							SwipeHistoryRow(entry: entry, isSelected: idx == selectedIndex, ns: selectionNS)
						}
					}
				}
				.padding(6)
				.frame(width: 276, alignment: .leading)
				.transition(.opacity)
			} else {
				HStack(spacing: showsTitle ? 8 : 0) {
					if isBack { arrow; if showsTitle { title } } else { if showsTitle { title }; arrow }
				}
				.padding(.leading, showsTitle && !isBack ? 16 : 12)
				.padding(.trailing, showsTitle && isBack ? 16 : 12)
				.frame(height: 44)
			}
		}
		.clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
		.glassEffect(.regular.interactive(), in: .rect(cornerRadius: cornerRadius))
		.shadow(
			color: .black.opacity(colorScheme == .dark ? 0.42 : 0.20),
			radius: isExpanded ? 22 : 14,
			y: isExpanded ? 10 : 5
		)
		.overlay(alignment: isBack ? .topLeading : .topTrailing) {
			let showRing = pullProgress != nil
			SwipeProgressArc(progress: pullProgress ?? 1, mirrored: !isBack)
				.frame(width: 54, height: 54)
				.offset(x: isBack ? -5 : 5, y: -5)
				.scaleEffect(showRing ? 1 : 1.14)
				.opacity(pullProgress.map { Double(min(1, $0 * 3.5)) } ?? 0)
				.animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showRing)
		}
	}
}

private struct SwipeHUDLayout: Layout {
	let isBack: Bool
	let isExpanded: Bool
	let edgeInset: CGFloat

	func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize {
		proposal.replacingUnspecifiedDimensions()
	}

	func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
		guard let child = subviews.first else { return }
		let maxWidth = min(isExpanded ? 276 : 268, max(0, bounds.width - 32))
		let measured = child.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
		let size = CGSize(width: min(maxWidth, measured.width), height: measured.height)
		let x = isBack ? bounds.minX + edgeInset : bounds.maxX - edgeInset - size.width
		let centeredTop = max(bounds.minY + 16, bounds.midY - 22)
		let y = isExpanded
			? max(bounds.minY + 16, min(centeredTop - 2, bounds.maxY - size.height - 16))
			: centeredTop
		child.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
	}
}

private struct SwipeProgressArc: View {
	let progress: CGFloat
	let mirrored: Bool
	@Environment(\.colorScheme) private var colorScheme

	var body: some View {
		ZStack {
			Circle().stroke(.primary.opacity(0.08), lineWidth: 2.4)
			if progress > 0.01 {
				Circle().trim(from: 0, to: progress)
					.stroke(Color.black.opacity(colorScheme == .dark ? 0.44 : 0.30), style: StrokeStyle(lineWidth: 4, lineCap: .round))
				Circle().trim(from: 0, to: progress)
					.stroke(Color.white.opacity(0.95), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
			}
		}
		.rotationEffect(.degrees(-90))
		.scaleEffect(x: mirrored ? -1 : 1, y: 1)
	}
}

private struct SwipeHistoryRow: View {
	let entry: NavigationSwipeOverlayView.Entry
	let isSelected: Bool
	let ns: Namespace.ID
	@Environment(\.colorScheme) private var colorScheme

	var body: some View {
		let _ = FaviconCache.shared.revision
		HStack(spacing: 8) {
			Group {
				if entry.target == .searchHistory {
					Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .medium)).foregroundStyle(isSelected ? .primary : .secondary)
				} else if let host = entry.faviconHost, let icon = FaviconCache.shared.cachedImage(for: host) {
					Image(nsImage: icon).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
						.frame(width: 16, height: 16).clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
				} else if let monogram = entry.monogram {
					Text(monogram).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(isSelected ? .primary : .secondary)
						.frame(width: 18, height: 18).background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(.primary.opacity(isSelected ? 0.13 : 0.09)))
				} else {
					Image(systemName: "globe").font(.system(size: 13, weight: .medium)).foregroundStyle(isSelected ? .primary : .secondary)
				}
			}
			.frame(width: 20, height: 20)

			Text(entry.title)
				.font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
				.foregroundStyle(.primary.opacity(isSelected ? 1 : 0.74))
				.lineLimit(1).truncationMode(.tail)

			Spacer(minLength: 0)
		}
		.padding(.horizontal, 6)
		.frame(height: 36)
		.background {
			if isSelected {
				RoundedRectangle(cornerRadius: 12, style: .continuous)
					.fill(colorScheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.085))
					.overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.5))
					.matchedGeometryEffect(id: "navSwipeSelection", in: ns)
			}
		}
	}
}
