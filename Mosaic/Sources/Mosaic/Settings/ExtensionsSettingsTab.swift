import AppKit
import Sharing
import SwiftUI

struct ExtensionsSettingsTab: View {
	let store: BrowserStore
	let extensionManager: ExtensionManager

	@Shared(.extensionsDeveloperMode) private var developerMode
	@State private var selectedProfileID: UUID?
	@State private var inspectedExtension: InstalledExtension?
	@State private var statusMessage: String?
	@State private var isError = false

	private var activeProfileID: UUID? {
		store.resolvedProfile(for: selectedProfileID)?.id
	}

	var body: some View {
		VStack(spacing: 0) {
			HStack(spacing: 12) {
				ProfilePicker(store: store, selection: $selectedProfileID).labelsHidden().fixedSize()
				Spacer()
				Menu("Add") {
					Button("From Chrome Web Store…") {
						if let profileID = activeProfileID {
							store.openChromeWebStore(profileID: profileID)
						}
					}
					if developerMode {
						Divider()
						Button("Load Unpacked…", action: pickAndInstallUnpacked)
					}
				}
				.fixedSize()
				.disabled(extensionManager.isInstalling || activeProfileID == nil)
			}
			.padding(.horizontal, 20)
			.padding(.top, 14)
			.padding(.bottom, 6)

			Form {
				if let statusMessage {
					Section {
						HStack(spacing: 8) {
							if extensionManager.isInstalling {
								ProgressView().controlSize(.small)
							}
							Text(statusMessage).font(.subheadline).foregroundStyle(isError ? .red : .secondary).lineLimit(3)
							Spacer()
							if !extensionManager.isInstalling {
								SettingsDismissIconButton { self.statusMessage = nil }
							}
						}
					}
				}

				Section {
					let _ = extensionManager.metadataRevision
					let list = activeProfileID.map { extensionManager.extensions(for: $0) } ?? []
					if list.isEmpty {
						ContentUnavailableView(
							"No Extensions",
							systemImage: "puzzlepiece.extension",
							description: Text("Click Add to browse the Chrome Web Store.")
						)
						.frame(maxWidth: .infinity)
						.padding(.vertical, 24)
					} else {
						ForEach(list) { ext in
							HStack(spacing: 10) {
								Button { inspectedExtension = ext } label: {
									HStack(spacing: 12) {
										ExtensionIconView(image: extensionManager.icon(for: ext.id, size: CGSize(width: 48, height: 48)), size: 22, cornerRadius: 5)
											.opacity(ext.isEnabled ? 1 : 0.45)
										Text(ext.name).lineLimit(1).foregroundStyle(ext.isEnabled ? .primary : .secondary)
										Spacer(minLength: 8)
									}
									.contentShape(Rectangle())
								}
								.buttonStyle(.plain)

								Toggle("", isOn: Binding(
									get: { ext.isEnabled },
									set: { enabled in Task { await extensionManager.setEnabled(ext.id, isEnabled: enabled) } }
								)).labelsHidden()

								Button { inspectedExtension = ext } label: {
									Image(systemName: "chevron.right")
										.font(.system(size: 11, weight: .semibold))
										.foregroundStyle(.tertiary)
										.frame(width: 12, height: 22)
										.contentShape(Rectangle())
								}
								.buttonStyle(.plain)
							}
							.padding(.vertical, 1)
						}
					}
				}

				Section { Toggle("Developer Mode", isOn: Binding($developerMode)) }
			}
			.formStyle(.grouped)
		}
		.task(id: activeProfileID) {
			if let profileID = activeProfileID {
				await extensionManager.preloadMetadata(for: profileID)
			}
		}
		.sheet(item: $inspectedExtension) { ExtensionDetailSheet(extensionID: $0.id, extensionManager: extensionManager) }
	}

	private func pickAndInstallUnpacked() {
		guard let profileID = activeProfileID else { return }
		let panel = NSOpenPanel()
		panel.canChooseFiles = false
		panel.canChooseDirectories = true
		panel.allowsMultipleSelection = false
		Task {
			guard await panel.presentModal(in: NSApp.keyWindow) == .OK, let url = panel.url else { return }
			statusMessage = "Loading unpacked extension…"
			isError = false
			do {
				let installed = try await extensionManager.installUnpacked(from: url, profileID: profileID)
				statusMessage = "Installed \(installed.name)\(installed.version.isEmpty ? "" : " v\(installed.version)")"
				isError = false
			} catch {
				statusMessage = error.localizedDescription
				isError = true
			}
		}
	}
}

private struct ExtensionDetailSheet: View {
	let extensionID: UUID
	let extensionManager: ExtensionManager

	@Environment(\.dismiss) private var dismiss
	@State private var confirmRemove = false
	@State private var isShowingAddSite = false

	var body: some View {
		let _ = extensionManager.metadataRevision
		SettingsSheetContainer(width: 480, height: 520) {
			if let ext = extensionManager.installed[id: extensionID] {
				let details = extensionManager.details(for: ext.id, iconSize: CGSize(width: 128, height: 128))
				let unsupported = ext.manifestMeta.unsupportedPermissions
				let runtimeError = extensionManager.runtimeErrors[ext.id]

				Form {
					Section {
						VStack(spacing: 8) {
							ExtensionIconView(image: details.icon, size: 60, cornerRadius: 13)
								.opacity(ext.isEnabled ? 1 : 0.55)
								.padding(.bottom, 4)
							Text(ext.name).font(.title2.bold()).multilineTextAlignment(.center)
							if let description = details.description {
								Text(description)
									.font(.subheadline)
									.foregroundStyle(.secondary)
									.multilineTextAlignment(.center)
									.fixedSize(horizontal: false, vertical: true)
							}
							if !ext.version.isEmpty {
								Text("Version \(ext.version)").font(.footnote).foregroundStyle(.tertiary)
							}
						}
						.frame(maxWidth: .infinity)
						.padding(.vertical, 12)

						Toggle("On", isOn: Binding(
							get: { ext.isEnabled },
							set: { v in Task { await extensionManager.setEnabled(ext.id, isEnabled: v) } }
						))
						Toggle("Pinned in the address bar", isOn: Binding(
							get: { ext.isPinned },
							set: { extensionManager.setPinned(ext.id, isPinned: $0) }
						))
						Toggle("Allow in Incognito windows", isOn: Binding(
							get: { ext.allowInPrivate },
							set: { extensionManager.setAllowInPrivate(ext.id, allow: $0) }
						))

						if details.hasOptionsPage {
							LabeledContent("Options") {
								Button("Open") { Task { await extensionManager.openOptionsPage(for: ext.id) } }
									.disabled(!ext.isEnabled)
							}
						}

						LabeledContent {
							Button("Remove…") { confirmRemove = true }
						} label: {
							Text("Remove")
							Text("Remove the extension and its saved data from Mosaic.")
						}
					}

					if !details.permissions.isEmpty {
						Section("Permissions") {
							VStack(alignment: .leading, spacing: 6) {
								ForEach(details.permissions, id: \.self) { ExtensionPermissionBulletRow(text: $0) }
							}
							.padding(.vertical, 2)
						}
					}

					websiteAccessSection(ext: ext, details: details)

					if runtimeError != nil || !unsupported.isEmpty {
						Section("Details") {
							if let runtimeError {
								Text(runtimeError).font(.caption).foregroundStyle(.red)
							}
							if !unsupported.isEmpty {
								Text("Unsupported permissions ignored: \(unsupported.formatted(.list(type: .and)))")
									.font(.caption)
									.foregroundStyle(.secondary)
							}
						}
					}
				}
				.formStyle(.grouped)
				.alert("Remove \"\(ext.name)\"?", isPresented: $confirmRemove) {
					Button("Cancel", role: .cancel) {}
					Button("Remove", role: .destructive) {
						Task {
							await extensionManager.uninstall(ext.id)
							dismiss()
						}
					}
				} message: {
					Text("This removes the extension and its saved data from Mosaic.")
				}
				.sheet(isPresented: $isShowingAddSite) {
					SettingsPromptSheet(
						title: "Add a Site",
						message: "Allow this extension to run automatically on a specific domain or match pattern.",
						placeholder: "e.g. github.com or https://example.com/*",
						confirmTitle: "Add"
					) { input, _ in
						extensionManager.updateSiteAccess(for: ext.id) { $0.addAllowedSite(input) }
							? nil
							: "Enter a website like github.com or https://example.com/*"
					}
				}
			}
		}
		.onChange(of: extensionManager.installed[id: extensionID] == nil) { _, removed in
			if removed {
				dismiss()
			}
		}
	}

	@ViewBuilder
	private func websiteAccessSection(ext: InstalledExtension, details: ExtensionDetails) -> some View {
		let policy = details.siteAccessPolicy
		Section("Websites") {
			if details.accessesAllSites {
				Text("Allow this extension to read and change all your data on websites you visit:")
					.font(.subheadline)
					.foregroundStyle(.secondary)
				Picker("Allow access", selection: Binding(
					get: { policy.mode },
					set: { mode in extensionManager.updateSiteAccess(for: ext.id) { $0.mode = mode } }
				)) {
					Text("On click").tag(ExtensionSiteAccessPolicy.Mode.onClick)
					Text("On specific sites").tag(ExtensionSiteAccessPolicy.Mode.specificSites)
					Text("On all sites").tag(ExtensionSiteAccessPolicy.Mode.allAllowed)
				}
				if policy.mode == .specificSites {
					ForEach(policy.allowedPatterns, id: \.self) { pattern in
						HStack {
							Text(pattern).lineLimit(1).truncationMode(.middle)
							Spacer()
							SettingsDismissIconButton(help: "Remove site") {
								extensionManager.updateSiteAccess(for: ext.id) { $0.removeAllowedSite(pattern) }
							}
						}
					}
					SettingsAddRowButton(title: "Add Site") { isShowingAddSite = true }
				}
			} else if !details.requestedPatterns.isEmpty {
				Text("This extension can read and change your data on sites. You can control which sites the extension can access.")
					.font(.subheadline)
					.foregroundStyle(.secondary)
				Toggle("Automatically allow access on the following sites", isOn: Binding(
					get: { policy.mode == .allAllowed },
					set: { allowAll in
						extensionManager.updateSiteAccess(for: ext.id) {
							$0 = ExtensionSiteAccessPolicy(mode: allowAll ? .allAllowed : .specificSites)
						}
					}
				))
				ForEach(details.requestedPatterns, id: \.self) { pattern in
					Toggle(pattern, isOn: Binding(
						get: { policy.isAllowed(pattern) },
						set: { allowed in
							extensionManager.updateSiteAccess(for: ext.id) {
								$0.setPattern(pattern, allowed: allowed, among: details.requestedPatterns)
							}
						}
					))
					.padding(.leading, 16)
				}
			} else if details.hasActiveTabOnly {
				LabeledContent {
					Text("When clicked").foregroundStyle(.secondary)
				} label: {
					Text("Reads and changes pages")
					Text("Only on the active tab when you click the extension.")
				}
			} else {
				LabeledContent("Website access") { Text("None").foregroundStyle(.secondary) }
			}
		}
	}
}

struct ExtensionIconView: View {
	let image: NSImage?
	let size: CGFloat
	let cornerRadius: CGFloat
	var showFallbackBox = true

	var body: some View {
		if let image {
			Image(nsImage: image)
				.resizable()
				.interpolation(.high)
				.aspectRatio(contentMode: .fit)
				.frame(width: size, height: size)
				.clipShape(.rect(cornerRadius: cornerRadius))
		} else {
			Image(systemName: "puzzlepiece.extension")
				.font(.system(size: size * (showFallbackBox ? 0.5 : 0.8)))
				.foregroundStyle(.secondary)
				.frame(width: size, height: size)
				.background {
					if showFallbackBox {
						RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(.primary.opacity(0.08))
					}
				}
		}
	}
}
