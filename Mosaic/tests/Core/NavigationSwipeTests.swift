import AppKit
import Testing
import Foundation
@testable import Mosaic

extension CoreSuite {
	@Suite("Navigation Swipe Gesture Tracker")
	struct NavigationSwipeTests {
		private typealias Sample = NavigationSwipeTracker.ScrollSample

		@discardableResult
		private func feed(
			_ tracker: inout NavigationSwipeTracker,
			dx: CGFloat, dy: CGFloat = 0,
			precise: Bool = true, inverted: Bool = true,
			phase: NSEvent.Phase = [], momentum: NSEvent.Phase = [],
			time: TimeInterval, canBack: Bool = true, canForward: Bool = true
		) -> (NavigationSwipeTracker.Intercept, NavigationSwipeTracker.Outcome) {
			let s = Sample(dx: dx, dy: dy, precise: precise, inverted: inverted, phase: phase, momentum: momentum, time: time)
			if tracker.isActive {
				let (consume, outcome) = tracker.trackActive(s)
				return (consume ? .consume : .passThrough, outcome)
			}
			let intercept = tracker.observeForwarded(s, canBack: canBack, canForward: canForward)
			if intercept != .consume { tracker.observeUnhandled(s, canBack: canBack, canForward: canForward) }
			return (intercept, .none)
		}

		@Test func `Trackpad back and forward swipes pull, cross threshold, commit, and suppress trailing momentum`() {
			var t = NavigationSwipeTracker()
			#expect(feed(&t, dx: 0, phase: .mayBegin, time: 1.00).0 == .passThrough)
			#expect(feed(&t, dx: 0, phase: .began, time: 1.01).0 == .passThrough)
			feed(&t, dx: 4, phase: .changed, time: 1.02)
			#expect(t.presentation == nil) // inside deadzone

			feed(&t, dx: 16, phase: .changed, time: 1.03)
			if case let .pulling(progress) = t.presentation?.mode {
				#expect(t.presentation?.direction == .back && progress > 0 && progress < 1)
			} else {
				Issue.record("Expected pulling presentation")
			}

			#expect(feed(&t, dx: 65, phase: .changed, time: 1.04).0 == .consume)
			#expect(t.presentation?.mode == .ready(overpull: 11, showTitle: false))
			#expect(t.desiredTimer(entryCount: 3) == .revealTitle)

			let end = feed(&t, dx: 0, phase: .ended, time: 1.05)
			#expect(end == (.passThrough, .commit(.back, 0)) && t.presentation == nil)

			// Trailing momentum is swallowed so the newly revealed page doesn't jump-scroll
			#expect(t.observeForwarded(Sample(dx: 25, momentum: .began, time: 1.06), canBack: true, canForward: true) == .consume)
			#expect(t.observeForwarded(Sample(dx: 0, momentum: .ended, time: 1.07), canBack: true, canForward: true) == .consume)

			// Forward unavailable rejects; available commits forward
			feed(&t, dx: -40, phase: .began, time: 2.00, canBack: true, canForward: false)
			#expect(t.presentation == nil)
			feed(&t, dx: 0, phase: .ended, time: 2.01, canBack: true, canForward: false)

			feed(&t, dx: -20, phase: .began, time: 2.10)
			#expect(t.presentation?.direction == .forward)
			feed(&t, dx: -60, phase: .changed, time: 2.11)
			#expect(feed(&t, dx: 0, phase: .ended, time: 2.12).1 == .commit(.forward, 0))
		}

		@Test func `Magic Mouse hold-to-expand selects vertically for both natural and classic scrolling, and drag-back cancels`() {
			for inverted in [true, false] {
				var t = NavigationSwipeTracker()
				feed(&t, dx: 80, inverted: inverted, phase: .began, time: 3.00)
				#expect(t.presentation?.mode == .ready(overpull: 6, showTitle: false))

				// Holding briefly reveals the title pill before scheduling hold-to-expand
				let didReveal = t.revealTitle()
				#expect(didReveal && t.presentation?.mode == .ready(overpull: 6, showTitle: true))
				#expect(t.desiredTimer(entryCount: 4) == .holdExpand)

				// Drag back below hysteresis drops ready -> pulling (resetting showTitle), then push back to ready and expand
				feed(&t, dx: -35, inverted: inverted, phase: .changed, time: 3.02)
				#expect(t.presentation?.stage == .pulling)
				feed(&t, dx: 40, inverted: inverted, phase: .changed, time: 3.04)
				#expect(t.presentation?.stage == .ready)
				let didExpand = t.expand(itemCount: 4)
				#expect(didExpand && t.presentation?.mode == .expanded(selectedIndex: 0))

				// Physical finger down moves selection down regardless of natural scrolling; clamping resets accumulator
				let down: CGFloat = inverted ? 1 : -1
				feed(&t, dx: -5, dy: 30 * down, inverted: inverted, phase: .changed, time: 3.50)
				#expect(t.presentation?.mode == .expanded(selectedIndex: 1))
				feed(&t, dx: 0, dy: 120 * down, inverted: inverted, phase: .changed, time: 3.55)
				#expect(t.presentation?.mode == .expanded(selectedIndex: 3))
				feed(&t, dx: 0, dy: -30 * down, inverted: inverted, phase: .changed, time: 3.60)
				#expect(t.presentation?.mode == .expanded(selectedIndex: 2))
				#expect(feed(&t, dx: 0, inverted: inverted, phase: .ended, time: 3.65).1 == .commit(.back, 2))
			}

			// Deliberate horizontal drag-back collapses expanded menu -> pulling -> cancel on release
			var t = NavigationSwipeTracker()
			feed(&t, dx: 80, phase: .began, time: 4.00)
			let expanded = t.expand(itemCount: 3)
			#expect(expanded)
			feed(&t, dx: -48, phase: .changed, time: 4.50)
			#expect(t.presentation?.stage == .pulling)
			#expect(feed(&t, dx: 0, phase: .ended, time: 4.55).1 == .cancel)
		}

		@Test func `Fast and slow carousels reject edge hits, timestamp bursts and in-flight frames stay accurate, and active began cancels cleanly`() {
			// 120Hz fast carousel: 3 frames x 30px consumed over 24ms, hitting left edge at 32ms -> must NOT hijack
			var fastCarousel = NavigationSwipeTracker()
			_ = fastCarousel.observeForwarded(Sample(dx: 0, phase: .began, time: 5.000), canBack: true, canForward: false)
			for i in 1...3 {
				_ = fastCarousel.observeForwarded(Sample(dx: 30, phase: .changed, time: 5.000 + Double(i) * 0.008), canBack: true, canForward: false)
			}
			let edgeHit = Sample(dx: 30, phase: .changed, time: 5.032)
			_ = fastCarousel.observeForwarded(edgeHit, canBack: true, canForward: false)
			fastCarousel.observeUnhandled(edgeHit, canBack: true, canForward: false)
			#expect(fastCarousel.presentation == nil)

			// Slow carousel >40 frames: evicted deltas count toward consumedX, stop dy-stripping, and reject edge hit
			var slowCarousel = NavigationSwipeTracker()
			_ = slowCarousel.observeForwarded(Sample(dx: 0, phase: .began, time: 5.100), canBack: true, canForward: false)
			for i in 1...75 {
				_ = slowCarousel.observeForwarded(Sample(dx: 1, phase: .changed, time: 5.100 + Double(i) * 0.008), canBack: true, canForward: false)
			}
			let lateDiag = Sample(dx: 24, dy: -2, phase: .changed, time: 5.750)
			#expect(slowCarousel.observeForwarded(lateDiag, canBack: true, canForward: false) == .passThrough)
			slowCarousel.observeUnhandled(lateDiag, canBack: true, canForward: false)
			#expect(slowCarousel.presentation == nil)

			// Timestamp-burst events within 0.3ms do not falsely add sibling frames to consumedX
			var burst = NavigationSwipeTracker()
			let b1 = Sample(dx: 18, phase: .changed, time: 6.0000)
			let b2 = Sample(dx: 20, phase: .changed, time: 6.0003)
			_ = burst.observeForwarded(Sample(dx: 0, phase: .began, time: 5.9900), canBack: true, canForward: false)
			_ = burst.observeForwarded(b1, canBack: true, canForward: false)
			_ = burst.observeForwarded(b2, canBack: true, canForward: false)
			burst.observeUnhandled(b1, canBack: true, canForward: false)
			burst.observeUnhandled(b2, canBack: true, canForward: false)
			#expect(burst.presentation?.mode == .pulling(progress: 32 / NavigationSwipeTracker.activationDistance))

			// In-flight events forwarded before first observeUnhandled returns must not double-count
			var inFlight = NavigationSwipeTracker()
			let ev1 = Sample(dx: 16, phase: .changed, time: 6.51)
			let ev2 = Sample(dx: 18, phase: .changed, time: 6.52)
			_ = inFlight.observeForwarded(Sample(dx: 0, phase: .began, time: 6.50), canBack: true, canForward: false)
			_ = inFlight.observeForwarded(ev1, canBack: true, canForward: false)
			_ = inFlight.observeForwarded(ev2, canBack: true, canForward: false)
			inFlight.observeUnhandled(ev1, canBack: true, canForward: false)
			inFlight.observeUnhandled(ev2, canBack: true, canForward: false)
			#expect(inFlight.presentation?.mode == .pulling(progress: 28 / NavigationSwipeTracker.activationDistance))

			// New .began while active cancels cleanly (consume: false) so pre-lock records the fresh gesture once
			var restart = NavigationSwipeTracker()
			feed(&restart, dx: 24, phase: .began, time: 6.80)
			#expect(restart.isActive)
			let freshBegan = Sample(dx: -20, phase: .began, time: 6.90)
			let cancelResult = restart.trackActive(freshBegan)
			#expect(!cancelResult.consume && cancelResult.outcome == .cancel && !restart.isActive)
			_ = restart.observeForwarded(freshBegan, canBack: true, canForward: true)
			restart.observeUnhandled(freshBegan, canBack: true, canForward: true)
			#expect(restart.presentation?.direction == .forward)

			// Phaseless horizontal mouse wheel commits on idle timeout without expanding
			var wheel = NavigationSwipeTracker()
			for i in 0..<3 {
				feed(&wheel, dx: 1, precise: false, time: 7.0 + Double(i) * 0.04)
			}
			let wheelExpanded = wheel.expand(itemCount: 4)
			let wheelOutcome = wheel.phaselessTimeout()
			#expect(!wheelExpanded && wheelOutcome == .commit(.back, 0) && wheel.presentation == nil)
		}
	}
}
