import AppKit
import SwiftUI
import Observation
import IdentifiedCollections

@MainActor
@Observable
final class NewSpaceDraft {
	let originSpaceID: UUID
	let insertIndex: Int
	var name = ""
	var pickedEmoji: String?
	var theme: SpaceTheme
	var selectedProfileID: UUID?
	var isCommitting = false
	var focusTick = 0

	@ObservationIgnored weak var nameRowAnchor: NSView?
	@ObservationIgnored weak var emojiAnchor: NSView?
	@ObservationIgnored weak var profileRowAnchor: NSView?
	@ObservationIgnored weak var profilePillAnchor: NSView?
	@ObservationIgnored var onSelectTheme: ((SpaceTheme) -> Void)?
	@ObservationIgnored var onCancel: (() -> Void)?
	@ObservationIgnored var onCreate: (() -> Void)?

	init(originSpaceID: UUID, insertIndex: Int, initialProfileID: UUID?, initialTheme: SpaceTheme) {
		self.originSpaceID = originSpaceID
		self.insertIndex = insertIndex
		selectedProfileID = initialProfileID
		theme = initialTheme
	}

	var trimmedName: String? { name.nonEmptyTrimmed }
	var palette: SpacePalette { SpacePalette(theme: theme) }

	func canStep(delta: Int, in spaces: IdentifiedArrayOf<Space>) -> Bool {
		delta < 0 || insertIndex < spaces.count
	}

	func targetSpaceID(stepping delta: Int, in spaces: IdentifiedArrayOf<Space>) -> UUID? {
		delta < 0 ? (spaces[id: originSpaceID]?.id ?? spaces.first?.id) : (spaces.indices.contains(insertIndex) ? spaces[insertIndex].id : nil)
	}

	func slideDirection(to targetSpaceID: UUID?, in spaces: IdentifiedArrayOf<Space>) -> CGFloat {
		(targetSpaceID.flatMap { spaces.index(id: $0) }.map { $0 >= insertIndex } ?? false) ? -1 : 1
	}

	func submitCreate() {
		if trimmedName != nil { onCreate?() }
	}
}

struct NewSpacePageView: View {
	let store: BrowserStore
	let draft: NewSpaceDraft
	let onPickEmoji: (NSView) -> Void

	@State private var isCancelHovered = false
	@Environment(\.accessibilityReduceMotion) private var reduceMotion

	var body: some View {
		let palette = draft.palette
		let primary = Color(nsColor: palette.primaryText)
		let canCreate = draft.trimmedName != nil

		VStack(spacing: 0) {
			Spacer(minLength: 24).frame(maxHeight: 108)

			Text("Create a Space")
				.font(.system(size: 17, weight: .bold))
				.foregroundStyle(primary)
				.padding(.horizontal, 8)

			Text("Separate your tabs for life,\nwork, projects, and more.")
				.font(.system(size: 12.5))
				.foregroundStyle(primary.opacity(0.74))
				.multilineTextAlignment(.center)
				.lineLimit(2)
				.padding(.top, 6)
				.padding(.horizontal, 14)

			NewSpaceNameRow(draft: draft, palette: palette, onPickEmoji: onPickEmoji)
				.opacity(draft.isCommitting ? 0 : 1)
				.padding(.top, 22)
				.padding(.horizontal, 8)

			NewSpaceProfileRow(store: store, draft: draft, palette: palette)
				.padding(.top, 8)
				.padding(.horizontal, 8)

			SpaceThemeSwatches(selection: draft.theme) { next in
				guard draft.theme != next else { return }
				draft.theme = next
				draft.onSelectTheme?(next)
			}
			.padding(.top, 12)
			.padding(.horizontal, 4)

			Spacer(minLength: 16)

			Button(action: draft.submitCreate) {
				Text("Create Space")
					.font(.system(size: 13, weight: .semibold))
					.foregroundStyle(primary.opacity(canCreate ? 0.96 : 0.55))
					.frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
					.contentShape(.rect(cornerRadius: 10))
			}
			.buttonStyle(.plain)
			.glassEffect(canCreate ? .regular.interactive() : .regular, in: .rect(cornerRadius: 10))
			.opacity(canCreate ? 1 : 0.48)
			.animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: canCreate)
			.disabled(!canCreate)
			.padding(.horizontal, 8)

			Button { draft.onCancel?() } label: {
				Text("Cancel")
					.font(.system(size: 12.5, weight: .medium))
					.foregroundStyle(Color(nsColor: isCancelHovered ? palette.primaryText : palette.secondaryText))
					.padding(.horizontal, 10)
					.padding(.vertical, 3)
					.contentShape(Rectangle())
			}
			.buttonStyle(.plain)
			.onHover { isCancelHovered = $0 }
			.padding(.top, 8)
			.padding(.bottom, 10)
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity)
		.environment(\.colorScheme, palette.isDark ? .dark : .light)
		.animation(reduceMotion ? nil : .mosaicEaseOut(duration: SpaceThemeSwatches.blendDuration), value: draft.theme)
	}
}

private struct NewSpaceNameRow: View {
	@Bindable var draft: NewSpaceDraft
	let palette: SpacePalette
	let onPickEmoji: (NSView) -> Void

	@State private var isEmojiHovered = false
	@FocusState private var isNameFocused: Bool

	var body: some View {
		let primary = Color(nsColor: palette.primaryText)

		// Mirrors SpacePageView.spaceHeaderRow horizontal geometry: icon center x=18, text x≈37.
		HStack(spacing: 5) {
			Button {
				if let anchor = draft.emojiAnchor { onPickEmoji(anchor) }
			} label: {
				ZStack {
					if let emoji = draft.pickedEmoji {
						Text(emoji).font(.system(size: 13.5))
					} else {
						RoundedRectangle(cornerRadius: 5.5, style: .continuous)
							.strokeBorder(primary.opacity(isEmojiHovered ? 0.58 : 0.34), style: StrokeStyle(lineWidth: 1, dash: [2.5, 2.5]))
							.padding(0.75)
						Image(systemName: "plus")
							.font(.system(size: 10.5, weight: .medium))
							.foregroundStyle(primary.opacity(isEmojiHovered ? 0.88 : 0.56))
					}
				}
				.frame(width: 24, height: 24)
				.background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(draft.pickedEmoji != nil && isEmojiHovered ? Color(nsColor: palette.hoverFill) : .clear))
				.contentShape(.rect(cornerRadius: 6))
			}
			.buttonStyle(.plain)
			.onHover { isEmojiHovered = $0 }
			.help("Choose Icon")
			.background(NSViewAnchor { draft.emojiAnchor = $0 })

			TextField(
				"",
				text: $draft.name,
				prompt: Text("Space Name...").font(.system(size: 13, weight: .medium)).foregroundStyle(Color(nsColor: palette.secondaryText))
			)
			.textFieldStyle(.plain)
			.font(.system(size: 13, weight: .semibold))
			.foregroundStyle(primary)
			.focused($isNameFocused)
			.onSubmit(draft.submitCreate)
			.onExitCommand { draft.onCancel?() }
			.task { isNameFocused = true }
			.onChange(of: draft.focusTick) { isNameFocused = true }
		}
		.padding(.leading, 6)
		.padding(.trailing, 10)
		.frame(height: 36)
		.background(Color(nsColor: palette.pillFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
		.background(NSViewAnchor { draft.nameRowAnchor = $0 })
	}
}

private struct NewSpaceProfileRow: View {
	let store: BrowserStore
	let draft: NewSpaceDraft
	let palette: SpacePalette

	@State private var isHovered = false

	var body: some View {
		let primary = Color(nsColor: palette.primaryText)
		let resolved = store.resolvedProfile(for: draft.selectedProfileID)
		let rowFill = Color(nsColor: isHovered ? palette.overlay(dark: 0.08, light: 0.07) : palette.pillFill)
		let pillFill = Color(nsColor: palette.overlay(dark: isHovered ? 0.14 : 0.09, light: isHovered ? 0.12 : 0.08))

		Button {
			guard let anchor = draft.profilePillAnchor ?? draft.profileRowAnchor else { return }
			let menu = NSMenu.makeProfileMenu(profiles: store.profiles.elements, selectedID: resolved?.id) {
				draft.selectedProfileID = $0
			}
			let y = anchor.isFlipped ? anchor.bounds.height + 4 : -4
			menu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: anchor)
			isHovered = draft.profileRowAnchor?.isMouseInside ?? false
		} label: {
			HStack(spacing: 10) {
				Text("Profile")
					.font(.system(size: 13, weight: .medium))
					.foregroundStyle(primary)
					.fixedSize()
				HStack(spacing: 4) {
					Text(resolved?.name ?? "Default")
						.font(.system(size: 12.5, weight: .medium))
						.foregroundStyle(primary)
						.lineLimit(1)
						.truncationMode(.tail)
					Image(systemName: "chevron.down")
						.font(.system(size: 9, weight: .semibold))
						.foregroundStyle(primary.opacity(0.72))
				}
				.padding(.horizontal, 8)
				.frame(height: 24)
				.background(pillFill, in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
				.background(NSViewAnchor { draft.profilePillAnchor = $0 })
				Spacer(minLength: 0)
			}
			.padding(.leading, 12)
			.padding(.trailing, 8)
			.frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36, alignment: .leading)
			.background(rowFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
			.background(NSViewAnchor { draft.profileRowAnchor = $0 })
			.contentShape(.rect(cornerRadius: 9))
		}
		.buttonStyle(.plain)
		.onHover { isHovered = $0 }
		.accessibilityLabel("Profile")
		.accessibilityValue(resolved?.name ?? "Default")
	}
}
