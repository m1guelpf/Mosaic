import AppKit
import Sharing
import Testing
import Foundation
@testable import Mosaic
import Dependencies

extension CoreSuite {
	@Suite("Quit & Download Confirmation", .serialized)
	@MainActor
	struct QuitAndDownloadConfirmationTests {
		@Test func `downloadInterrupt formats singular, plural, quit, restart, and Incognito close copy with destructive first button`() {
			let singleQuit = NSAlert.downloadInterrupt(count: 1, action: .quit)
			#expect(singleQuit.messageText == "Are you sure you want to quit Mosaic?")
			#expect(singleQuit.informativeText == "1 download is in progress. Quitting Mosaic will cancel it.")
			#expect(singleQuit.alertStyle == .warning)
			#expect(singleQuit.buttons.map(\.title) == ["Quit", "Cancel"])
			#expect(singleQuit.buttons.first?.hasDestructiveAction == true)
			#expect(singleQuit.buttons.last?.keyEquivalent == "\u{1b}")

			let multiQuit = NSAlert.downloadInterrupt(count: 3, action: .quit)
			#expect(multiQuit.informativeText == "3 downloads are in progress. Quitting Mosaic will cancel them.")

			let restart = NSAlert.downloadInterrupt(count: 2, action: .restart)
			#expect(restart.messageText == "Are you sure you want to restart Mosaic?")
			#expect(restart.informativeText == "2 downloads are in progress. Restarting Mosaic will cancel them.")
			#expect(restart.buttons.map(\.title) == ["Restart", "Cancel"])
			#expect(restart.buttons.first?.hasDestructiveAction == true)

			let incognito = NSAlert.downloadInterrupt(count: 1, action: .closeIncognitoWindow)
			#expect(incognito.messageText == "Are you sure you want to close this Incognito window?")
			#expect(incognito.informativeText == "1 download is in progress. Closing this window will cancel it.")
			#expect(incognito.buttons.map(\.title) == ["Close Window", "Cancel"])
			#expect(incognito.buttons.first?.hasDestructiveAction == true)
		}

		@Test func `confirmTermination prompts for active downloads regardless of settings or window state and preserves warnBeforeQuitting`() throws {
			let suiteName = "build.miguel.Mosaic.tests.\(UUID().uuidString)"
			let defaults = try #require(UserDefaults(suiteName: suiteName))
			defer { defaults.removePersistentDomain(forName: suiteName) }

			withDependencies {
				$0.defaultAppStorage = defaults
			} operation: {
				@Shared(.warnBeforeQuitting) var warnBeforeQuitting
				let delegate = MosaicAppDelegate()

				// No active downloads: skips alert when warnBeforeQuitting is off, no windows are visible, or restarting for update.
				$warnBeforeQuitting.withLock { $0 = false }
				var shownAlert: NSAlert?
				#expect(delegate.confirmTermination(activeDownloadCount: 0, isRestartingForUpdate: false, hasVisibleWindows: true) { shownAlert = $0; return .alertSecondButtonReturn })
				#expect(shownAlert == nil)

				$warnBeforeQuitting.withLock { $0 = true }
				#expect(delegate.confirmTermination(activeDownloadCount: 0, isRestartingForUpdate: false, hasVisibleWindows: false) { shownAlert = $0; return .alertSecondButtonReturn })
				#expect(delegate.confirmTermination(activeDownloadCount: 0, isRestartingForUpdate: true, hasVisibleWindows: true) { shownAlert = $0; return .alertSecondButtonReturn })
				#expect(shownAlert == nil)

				// Active downloads always prompt even when warnBeforeQuitting is off and no windows are visible.
				$warnBeforeQuitting.withLock { $0 = false }
				let cancelledQuit = delegate.confirmTermination(activeDownloadCount: 1, isRestartingForUpdate: false, hasVisibleWindows: false) {
					shownAlert = $0; return .alertSecondButtonReturn
				}
				#expect(!cancelledQuit)
				#expect(shownAlert?.informativeText == "1 download is in progress. Quitting Mosaic will cancel it.")

				// Active downloads also prompt on update restart.
				shownAlert = nil
				let confirmedRestart = delegate.confirmTermination(activeDownloadCount: 2, isRestartingForUpdate: true, hasVisibleWindows: true) {
					shownAlert = $0; return .alertFirstButtonReturn
				}
				#expect(confirmedRestart)
				#expect(shownAlert?.messageText == "Are you sure you want to restart Mosaic?")

				// Canceling active-download alert (second button) must not toggle warnBeforeQuitting off.
				$warnBeforeQuitting.withLock { $0 = true }
				#expect(!delegate.confirmTermination(activeDownloadCount: 1, isRestartingForUpdate: false, hasVisibleWindows: true) { _ in .alertSecondButtonReturn })
				#expect(warnBeforeQuitting == true)

				// Standard quit alert's second button ("Quit, and don't ask again") disables warnBeforeQuitting.
				shownAlert = nil
				#expect(delegate.confirmTermination(activeDownloadCount: 0, isRestartingForUpdate: false, hasVisibleWindows: true) {
					shownAlert = $0; return .alertSecondButtonReturn
				})
				#expect(shownAlert?.buttons.map(\.title) == ["Quit", "Quit, and don't ask again", "Cancel"])
				#expect(warnBeforeQuitting == false)
			}
		}
	}
}
