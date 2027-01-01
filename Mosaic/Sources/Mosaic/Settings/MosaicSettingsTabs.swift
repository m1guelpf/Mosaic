import AppKit
import Sharing
import SwiftUI

// MARK: - Profiles

private enum ProfileNamePrompt: Identifiable {
	case create, rename(Profile)
	var id: String {
		if case let .rename(p) = self {
			p.id.uuidString
		} else {
			"create"
		}
	}

	var existing: Profile? {
		if case let .rename(p) = self {
			p
		} else {
			nil
		}
	}
}

struct ProfilesSettingsTab: View {
	let store: BrowserStore

	@State private var selectedProfileID: UUID?
	@State private var namePrompt: ProfileNamePrompt?
	@State private var profilePendingDelete: Profile?

	private var activeProfile: Profile? {
		store.resolvedProfile(for: selectedProfileID)
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 16) {
			Text("Profiles help keep your data separate across Spaces — like history, logins, cookies, and extensions. You can use any Profile across one or more Spaces.")
				.font(.callout)
				.foregroundStyle(.secondary)
				.fixedSize(horizontal: false, vertical: true)

			HStack(alignment: .top, spacing: 14) {
				profileListPane.frame(width: 218)
				if let profile = activeProfile {
					profileDetailPane(for: profile)
				}
			}
			.frame(maxHeight: .infinity, alignment: .top)
		}
		.padding(20)
		.sheet(item: $namePrompt) { prompt in
			let existing = prompt.existing
			SettingsPromptSheet(
				title: existing == nil ? "New Profile" : "Rename Profile",
				message: existing == nil ? "Each Profile has isolated cookies, history, extensions, and search settings." : nil,
				placeholder: "Profile name (e.g. Work)",
				initialText: existing?.name ?? "",
				confirmTitle: existing == nil ? "Create" : "Save",
				width: 360
			) { name, _ in
				if let existing {
					store.updateProfile(existing.id, name: name)
				} else {
					selectedProfileID = store.createProfile(name: name).id
				}
				return nil
			}
		}
		.alert("Delete Profile?", item: $profilePendingDelete) { profile in
			Button("Cancel", role: .cancel) {}
			Button("Delete", role: .destructive) {
				store.guardUnload(of: store.tabs(for: profile.id).map(\.id)) { _ in
					if store.deleteProfile(profile.id), selectedProfileID == profile.id {
						selectedProfileID = store.profiles.first?.id
					}
				}
			}
		} message: { profile in
			Text("Delete \"\(profile.name)\"? This removes the profile along with its history, site settings, and extensions.")
		}
	}

	private var profileListPane: some View {
		VStack(spacing: 0) {
			Text("Your Profiles")
				.font(.subheadline.weight(.semibold))
				.foregroundStyle(.secondary)
				.frame(maxWidth: .infinity, alignment: .leading)
				.padding(.horizontal, 12)
				.padding(.vertical, 10)
			Divider()
			ScrollView {
				VStack(spacing: 4) {
					ForEach(store.profiles) { profile in
						let count = store.spaces.count(where: { $0.profileID == profile.id })
						Button { selectedProfileID = profile.id } label: {
							HStack {
								Text(profile.name).lineLimit(1).foregroundStyle(.primary)
								Spacer(minLength: 8)
								Text("^[\(count) Space](inflect: true)").font(.subheadline).foregroundStyle(.secondary)
							}
							.padding(.horizontal, 10)
							.padding(.vertical, 7)
							.frame(maxWidth: .infinity, alignment: .leading)
							.background(
								profile.id == activeProfile?.id ? Color.accentColor.opacity(0.22) : Color.clear,
								in: RoundedRectangle(cornerRadius: 7, style: .continuous)
							)
							.contentShape(Rectangle())
						}
						.buttonStyle(.plain)
						.contextMenu {
							Button("Rename…") { namePrompt = .rename(profile) }
							Divider()
							Button("Delete", role: .destructive) { profilePendingDelete = profile }
								.disabled(!store.canDeleteProfile(profile.id))
						}
					}
				}
				.padding(8)
			}
			Divider()
			HStack(spacing: 0) {
				footerButton("plus", help: "New Profile", disabled: false) { namePrompt = .create }
				Divider().frame(height: 16)
				footerButton("minus", help: "Delete Profile", disabled: activeProfile.map { !store.canDeleteProfile($0.id) } ?? true) {
					if let profile = activeProfile {
						profilePendingDelete = profile
					}
				}
				Divider().frame(height: 16)
				footerButton("rectangle.and.pencil.and.ellipsis", help: "Rename Profile", disabled: activeProfile == nil) {
					if let profile = activeProfile {
						namePrompt = .rename(profile)
					}
				}
				Spacer(minLength: 0)
			}
			.frame(height: 30)
		}
		.background(.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
		.overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.6), lineWidth: 1) }
	}

	private func footerButton(_ symbol: String, help: String, disabled: Bool, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			Image(systemName: symbol)
				.font(.system(size: 13, weight: .medium))
				.foregroundStyle(disabled ? .tertiary : .secondary)
				.frame(width: 34, height: 30)
				.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.disabled(disabled)
		.help(help)
	}

	private func profileDetailPane(for profile: Profile) -> some View {
		Form {
			Section {
				Picker("Search engine", selection: Binding(
					get: { profile.searchEngineID },
					set: { store.updateProfile(profile.id, searchEngineID: $0) }
				)) {
					ForEach(SearchEngine.builtIn) { Text($0.name).tag($0.id) }
				}
				Toggle("Include search engine suggestions", isOn: Binding(
					get: { profile.liveSearchSuggestions },
					set: { store.updateProfile(profile.id, liveSearchSuggestions: $0) }
				))
			}

			Section {
				LabeledContent {
					Picker("", selection: Binding(
						get: { profile.autoArchiveHours },
						set: { store.updateProfile(profile.id, autoArchiveHours: $0) }
					)) {
						Text("Never").tag(0)
						Text("12 hours (default)").tag(12)
						Text("24 hours").tag(24)
						Text("48 hours").tag(48)
						Text("7 days").tag(168)
					}
					.labelsHidden()
					.fixedSize()
				} label: {
					HStack(spacing: 5) {
						Text("Archive tabs after")
						SettingsInfoBadge(helpText: "Today tabs inactive longer than this are automatically archived.")
					}
				}
			}
		}
		.formStyle(.grouped)
		.scrollContentBackground(.hidden)
		.contentMargins(.all, 0, for: .scrollContent)
	}
}

// MARK: - Links (Mosaic Lite & Peek)

struct LinksSettingsTab: View {
	@Shared(.mosaicLiteGlobalShortcut) private var globalShortcut
	@Shared(.mosaicLiteOptionCommandClick) private var optionCommandClick
	@Shared(.mosaicLiteExternalLinks) private var externalLinks
	@Shared(.mosaicLiteAutoArchiveHours) private var autoArchiveHours
	@Shared(.peekOnShiftClick) private var peekOnShiftClick
	@Shared(.peekOnExternalLinks) private var peekOnExternalLinks

	var body: some View {
		Form {
			Section {
				Toggle("Open Mosaic Lite when I press ⌥⌘N in any app", isOn: Binding($globalShortcut))
				Toggle("Open Mosaic Lite when clicking on links with ⌥⌘ held", isOn: Binding($optionCommandClick))
				Toggle("Links from other apps open in Mosaic Lite", isOn: Binding($externalLinks))
				Picker("Archive Mosaic Lites after", selection: Binding($autoArchiveHours)) {
					ForEach(MosaicLiteAutoArchiveHours.allCases) { Text($0.title).tag($0) }
				}
			} header: {
				Text("Mosaic Lite")
			} footer: {
				Text("Mosaic Lite is a smaller, simpler Mosaic window. It's perfect for quick lookups and reading funny posts your friends send you.")
			}

			Section {
				Toggle("Open a Peek window when clicking on links with Shift held", isOn: Binding($peekOnShiftClick))
				Toggle(isOn: Binding($peekOnExternalLinks)) {
					Text("Open a Peek window when clicking on links to other sites")
					Text("Note: This only affects Favorites and Pinned tabs")
				}
			} header: {
				Text("Peek")
			} footer: {
				Text("Peek is a way to preview a link without opening a new tab. It's perfect for quickly looking at a link from an email, news article, or post.")
			}
		}
		.formStyle(.grouped)
	}
}

// MARK: - AI (MCP)

struct AISettingsTab: View {
	let mcpController: MCPBridgeController
	@Shared(.mcpEnabled) private var mcpEnabled
	@State private var copiedNotice: String?

	var body: some View {
		Form {
			Section("MCP Server") {
				Toggle("Let your agents use Mosaic", isOn: Binding(
					get: { mcpController.isRunning },
					set: { enabled in
						enabled ? mcpController.start() : mcpController.stop()
						$mcpEnabled.withLock { $0 = mcpController.isRunning }
					}
				))
				if let err = mcpController.lastError {
					Text(err).font(.caption).foregroundStyle(.red)
				}
			}

			if mcpController.isRunning {
				let command = "\(mcpController.mcpExecutablePath) --mcp"
				Section("Client Setup") {
					LabeledContent("Command") {
						HStack(spacing: 6) {
							Text(command).font(.system(size: 10.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
							Button("Copy") { copy(command, notice: "Command copied") }.controlSize(.small)
						}
					}
					Button("Copy MCP Client JSON") { copy(mcpController.clientConfigSnippet(), notice: "Config snippet copied") }
					if let copiedNotice {
						Text(copiedNotice).font(.caption).foregroundStyle(.secondary)
					}
				}
			}

			if !mcpController.trustStore.grants.isEmpty {
				Section("Allowed Clients") {
					ForEach(mcpController.trustStore.grants) { grant in
						HStack {
							VStack(alignment: .leading, spacing: 2) {
								Text(grant.displayName)
								Text(grantSubtitle(grant)).font(.caption).foregroundStyle(.secondary)
							}
							Spacer()
							Button("Revoke") { mcpController.revokeClientGrant(key: grant.key) }.controlSize(.small)
						}
					}
					if mcpController.trustStore.grants.count > 1 {
						Button("Revoke All Clients", role: .destructive) { mcpController.revokeAllClientGrants() }
					}
				}
			}
		}
		.formStyle(.grouped)
	}

	private func grantSubtitle(_ grant: MCPClientGrant) -> String {
		let scope = grant.expiresAt.map { "Until \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Always allowed"
		return grant.key.allowsPermanentGrant ? scope : "\(scope) · Unsigned"
	}

	private func copy(_ value: String, notice: String) {
		NSPasteboard.copyString(value)
		copiedNotice = notice
	}
}

// MARK: - Advanced

struct AdvancedSettingsTab: View {
	@Shared(.autoPictureInPicture) private var autoPictureInPicture
	@Shared(.encryptedDNSProvider) private var dnsProvider
	@Shared(.customDoHURL) private var customDoHURL
	@Shared(.performanceLogging) private var performanceLogging
	@State private var dnsError: String?

	var body: some View {
		Form {
			Section("Picture-in-Picture") {
				Toggle("Enable Picture in Picture when you leave a video tab", isOn: Binding($autoPictureInPicture))
			}

			Section("Encrypted DNS (DoH)") {
				Picker("Resolver", selection: Binding($dnsProvider)) {
					ForEach(EncryptedDNSProvider.allCases) { Text($0.title).tag($0) }
				}
				.onChange(of: dnsProvider) { _, _ in applyDNS() }

				if dnsProvider == .custom {
					HStack {
						TextField("https://dns.example.com/dns-query", text: Binding($customDoHURL))
							.textFieldStyle(.roundedBorder)
							.onSubmit { applyDNS(showEmptyError: true) }
						Button("Apply") { applyDNS(showEmptyError: true) }
					}
					if let dnsError {
						Text(dnsError).font(.caption).foregroundStyle(.red)
					}
				}
			}

			Section {
				Toggle("Enable performance diagnostics logging", isOn: Binding($performanceLogging))
			} header: {
				Text("Diagnostics")
			} footer: {
				Text("Records main-thread stalls, page load timings, tab switches, slow database queries, and periodic memory and CPU snapshots to the macOS system log under subsystem build.miguel.Mosaic (category Performance).")
			}
		}
		.formStyle(.grouped)
	}

	private func applyDNS(showEmptyError: Bool = false) {
		let ok = PrivacyNetwork.configureDefaultEncryptedDNS(provider: dnsProvider, customURLString: customDoHURL)
		dnsError = (dnsProvider == .custom && !ok && (showEmptyError || !customDoHURL.trimmed.isEmpty))
			? "Enter a valid HTTPS DoH URL. Using system DNS until applied."
			: nil
	}
}
