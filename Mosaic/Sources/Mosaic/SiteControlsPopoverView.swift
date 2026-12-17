import AppKit
import SwiftUI

struct ExtensionsGridSection: View {
	let extensionManager: ExtensionManager
	let profileID: UUID
	let activeTabID: UUID?
	let dismissThen: (@escaping @MainActor () -> Void) -> Void
	let onTrigger: @MainActor (UUID) -> Void
	var onOpenSidebar: (@MainActor (UUID) -> Void)?
	var hideIfEmpty = false

	private static let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)

	private var orderedItems: [ExtensionToolbarItem] {
		_ = extensionManager.actionRevision
		let items = extensionManager.toolbarItems(for: profileID, activeTabID: activeTabID)
		return items.filter(\.isPinned) + items.filter { !$0.isPinned }
	}

	var body: some View {
		let items = orderedItems
		if !hideIfEmpty || !items.isEmpty {
			VStack(alignment: .leading, spacing: 8) {
				Text("Extensions").font(.system(size: 12.5, weight: .semibold))
				let grid = LazyVGrid(columns: Self.columns, spacing: 6) {
					ForEach(items) { extensionTile($0) }
					Button { dismissThen { AppAction.openChromeWebStore.send() } } label: {
						Image(systemName: "plus")
							.font(.system(size: 13.5, weight: .medium))
							.foregroundStyle(.primary.opacity(0.85))
							.frame(maxWidth: .infinity)
							.frame(height: 33)
							.hoverFill(in: RoundedRectangle(cornerRadius: 9, style: .continuous), base: 0.08, hover: 0.14)
							.contentShape(Rectangle())
					}
					.buttonStyle(.plain)
					.help("Add Extension")
				}
				.padding([.trailing, .bottom], 3)

				if items.count >= 24 {
					ScrollView { grid }.frame(maxHeight: 240)
				} else {
					grid
				}
			}
		}
	}

	private func extensionTile(_ item: ExtensionToolbarItem) -> some View {
		Button { dismissThen { onTrigger(item.id) } } label: {
			ZStack(alignment: .bottomTrailing) {
				ExtensionIconView(image: item.icon, size: 16, cornerRadius: 3.5, showFallbackBox: false)
					.frame(maxWidth: .infinity, maxHeight: .infinity)
				if !item.badgeText.isEmpty {
					Text(item.badgeText)
						.font(.system(size: 8, weight: .bold))
						.foregroundStyle(.white)
						.padding(.horizontal, 3)
						.padding(.vertical, 1)
						.background(Capsule().fill(Color.accentColor))
						.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: item.isPinned ? .topTrailing : .bottomTrailing)
						.padding(2.5)
				}
			}
			.frame(height: 33)
			.hoverFill(in: RoundedRectangle(cornerRadius: 9, style: .continuous), base: 0.08, hover: 0.14)
			.overlay(alignment: .bottomTrailing) {
				if item.isPinned {
					Circle()
						.fill(Color.primary)
						.frame(width: 14, height: 14)
						.overlay {
							Image(systemName: "pin.fill").font(.system(size: 7.5, weight: .semibold)).foregroundStyle(.background)
						}
						.shadow(color: .black.opacity(0.22), radius: 2, y: 1)
						.offset(x: 2.5, y: 2.5)
				}
			}
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.help(item.label)
		.contextMenu {
			Button(item.isPinned ? "Unpin from Address Bar" : "Pin to Address Bar") { extensionManager.setPinned(item.id, isPinned: !item.isPinned) }
			if item.hasOptionsPage {
				Button("Options…") { dismissThen { Task { await extensionManager.openOptionsPage(for: item.id) } } }
			}
			if item.hasSidebar, let onOpenSidebar {
				Button("Open Side Panel") { dismissThen { onOpenSidebar(item.id) } }
			}
			Divider()
			Button("Manage Extensions…") { dismissThen { AppAction.showExtensionsSettings.send() } }
		}
	}
}

struct SiteControlsPopoverView: View {
	let store: BrowserStore
	let adblockManager: AdblockManager
	let extensionManager: ExtensionManager?
	weak var host: MainWindowController?
	let dismissThen: (@escaping @MainActor () -> Void) -> Void

	static let popoverWidth: CGFloat = 244

	private func dismissSend(_ action: AppAction) {
		dismissThen { action.send() }
	}

	var body: some View {
		let site = host.map(\.activeTargetSite) ?? store.activeSite.map { (profileID: $0.tab.profileID, url: $0.url, host: $0.host) }
		let profileID = site?.profileID ?? store.activeProfile?.id

		VStack(alignment: .leading, spacing: 12) {
			if let extensionManager, let profileID {
				ExtensionsGridSection(
					extensionManager: extensionManager,
					profileID: profileID,
					activeTabID: store.activeTabID,
					dismissThen: dismissThen,
					onTrigger: { host?.sidebarController.triggerExtension($0) },
					onOpenSidebar: { host?.openExtensionSidebar(for: $0) },
					hideIfEmpty: store.isPrivate
				)
			}
			if let site {
				settingsSection(for: site)
			}
			Divider()
			footerBar(site: site)
		}
		.padding(12)
		.frame(width: Self.popoverWidth)
		.fixedSize(horizontal: false, vertical: true)
	}

	@ViewBuilder
	private func settingsSection(for site: (profileID: UUID, url: URL, host: String)) -> some View {
		let _ = adblockManager.ruleGeneration
		let pid = site.profileID
		let globalAdblockOn = adblockManager.hasEnabledFilters
		let siteAdblockOn = globalAdblockOn && store.isAdblockEnabled(for: site.host, profileID: pid)
		let adblockSub = adblockManager.isRefreshing ? "Updating…" : (globalAdblockOn ? (siteAdblockOn ? "On" : "Off") : "Disabled globally")
		let globalPiPOn = store.autoPictureInPicture
		let sitePiPOn = globalPiPOn && store.isAutoPictureInPictureEnabled(for: site.host, profileID: pid)
		let translationSuppressed = store.isTranslationSuppressed(for: site.host, profileID: pid)

		VStack(alignment: .leading, spacing: 4) {
			Text("Settings").font(.system(size: 12.5, weight: .semibold)).padding(.bottom, 2)
			ForEach(store.requestedSitePermissions(for: site.host, profileID: pid), id: \.kind) { entry in
				settingRow(entry.kind.symbol, active: entry.permission == .granted, title: entry.kind.title, subtitle: entry.permission.displayLabel) {
					host?.toggleSitePermission(entry.kind)
				}
			}
			settingRow("shield.fill", active: siteAdblockOn, title: "Block Ads & Trackers", subtitle: adblockSub, enabled: globalAdblockOn) {
				host?.handleMainAction(.toggleAdblock)
			}
			settingRow("pip.enter", active: sitePiPOn, title: "Automatic Picture-in-Picture", subtitle: globalPiPOn ? (sitePiPOn ? "Allowed" : "Blocked") : "Disabled in Settings", enabled: globalPiPOn) {
				host?.toggleAutoPiPForSite()
			}
			if translationSuppressed {
				settingRow("translate", active: false, title: "Translation", subtitle: "Off for this site") {
					if let wv = host?.activeTargetWebView {
						wv.translation.setNeverTranslateCurrentSite(false)
					} else {
						store.setTranslationSuppressed(false, for: site.host, profileID: pid)
					}
				}
			}
		}
	}

	private func settingRow(_ symbol: String, active: Bool, title: String, subtitle: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			HStack(spacing: 10) {
				Circle()
					.fill(active ? Color.primary : Color.primary.opacity(0.14))
					.frame(width: 30, height: 30)
					.overlay {
						Image(systemName: symbol)
							.font(.system(size: 12.5, weight: .medium))
							.foregroundStyle(active ? AnyShapeStyle(.background) : AnyShapeStyle(.primary.opacity(0.65)))
					}
				VStack(alignment: .leading, spacing: 1) {
					Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
					Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
				}
				Spacer(minLength: 4)
			}
			.padding(.horizontal, 6)
			.padding(.vertical, 4)
			.hoverFill(in: RoundedRectangle(cornerRadius: 8.5, style: .continuous), hover: 0.08)
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.disabled(!enabled)
		.opacity(enabled ? 1 : 0.6)
	}

	@ViewBuilder
	private func footerBar(site: (profileID: UUID, url: URL, host: String)?) -> some View {
		let isSecure = site.map { $0.url.isHTTPS && host?.activeTargetWebView?.hasOnlySecureContent != false } ?? false
		HStack {
			if site != nil {
				Button { dismissThen { host?.showConnectionDetails() } } label: {
					HStack(spacing: 5) {
						Image(systemName: isSecure ? "lock.fill" : "lock.slash.fill").font(.system(size: 11.5, weight: .semibold))
						Text(isSecure ? "Secure" : "Insecure").font(.system(size: 12.5, weight: .semibold))
					}
					.foregroundStyle(isSecure ? Color.primary : Color(red: 1.0, green: 0.28, blue: 0.08))
					.padding(.horizontal, 10)
					.frame(height: 30)
					.hoverFill(in: RoundedRectangle(cornerRadius: 8.5, style: .continuous), base: 0.10, hover: 0.16)
				}
				.buttonStyle(.plain)
				.help("View Certificate")
			}

			Spacer()

			Menu {
				Button("Clear Cache") { dismissThen { host?.clearSiteData(.cache, in: host?.activeTargetWebView) } }.disabled(site == nil)
				Button("Clear Cookies") { dismissThen { host?.clearSiteData(.cookies, in: host?.activeTargetWebView) } }.disabled(site == nil)
				Divider()
				Button("Manage Extensions") { dismissSend(.showExtensionsSettings) }
				Button("Add Extension") { dismissSend(.openChromeWebStore) }
			} label: {
				Image(systemName: "ellipsis")
					.font(.system(size: 12.5, weight: .semibold))
					.foregroundStyle(.primary)
					.frame(width: 30, height: 30)
					.hoverFill(in: Circle(), base: 0.10, hover: 0.16)
			}
			.menuStyle(.borderlessButton)
			.menuIndicator(.hidden)
			.fixedSize()
		}
	}
}
