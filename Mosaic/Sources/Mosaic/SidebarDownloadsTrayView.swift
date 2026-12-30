import AppKit
import SnapKit
import SwiftNavigation
import IdentifiedCollections
import QuickLookThumbnailing
import UniformTypeIdentifiers

@MainActor
final class SidebarDownloadsTrayView: NSView {
	private static let fadeHeight: CGFloat = 68
	private static let rowHeight: CGFloat = 50
	private static let enterMoveCurve = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
	private static let exitMoveCurve = CAMediaTimingFunction(controlPoints: 0.4, 0, 1, 1)

	let downloadManager: DownloadManager
	private let includePrivate: Bool
	let anchorView: NSView
	var onPreviewFile: ((URL, NSRect) -> Void)?
	var onVisibilityChanged: ((Bool) -> Void)?

	private let anchorContainer = ClickableView()
	private let anchorGlyph = NSImageView()
	private let scrimView = SidebarFadeScrimView(fadeHeight: fadeHeight)
	private let hoverContainer = ClickableView()
	let rowsStack = NSStackView.make(.vertical, spacing: 4, alignment: .leading)
	private let emptyLabel = NSTextField(labelWithString: "No recent downloads")
	private var palette: SpacePalette = .default

	private(set) var isVisible = false
	private var isMenuOpen = false
	private var isDragging = false
	private var animationToken = 0
	private var dismissTask: Task<Void, Never>?
	private var refreshTask: Task<Void, Never>?
	private var structureObservation: ObserveToken?
	private var progressObservation: ObserveToken?
	private var lastStructureRevision: Int?

	private var isHoverLocked: Bool {
		isMenuOpen || isDragging
	}

	private var shouldStayOpen: Bool {
		anchorContainer.isHovered || hoverContainer.isHovered || isHoverLocked
	}

	var isInteracting: Bool {
		isVisible && isHoverLocked
	}

	init(downloadManager: DownloadManager, includePrivate: Bool = false) {
		self.downloadManager = downloadManager
		self.includePrivate = includePrivate
		anchorView = anchorContainer
		super.init(frame: .zero)
		wantsLayer = true
		layer?.masksToBounds = true
		isHidden = true

		anchorContainer.styleRounded(radius: 8)
		anchorContainer.onHoverChanged = { [weak self] inside in
			guard let self else { return }
			if inside {
				self.dismissTask?.cancel(); self.loadAndPresent(revealIfHidden: true)
			} else {
				self.scheduleDismissIfNeeded()
			}
		}
		anchorGlyph.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "Downloads")?
			.withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
		anchorContainer.addSubview(anchorGlyph)
		anchorGlyph.snp.makeConstraints { $0.center.equalToSuperview() }
		anchorContainer.snp.makeConstraints { $0.size.equalTo(32) }

		scrimView.layer?.opacity = 0
		addSubview(scrimView)
		scrimView.pinEdges(to: self)

		hoverContainer.wantsLayer = true
		hoverContainer.onHoverChanged = { [weak self] inside in
			inside ? self?.dismissTask?.cancel() : self?.scheduleDismissIfNeeded()
		}
		addSubview(hoverContainer)
		hoverContainer.addSubview(rowsStack)
		hoverContainer.snp.makeConstraints { $0.leading.trailing.bottom.equalToSuperview(); $0.top.equalToSuperview().offset(Self.fadeHeight - 8) }
		rowsStack.snp.makeConstraints { $0.edges.equalToSuperview().inset(8) }

		emptyLabel.wantsLayer = true
		emptyLabel.alignment = .center
		emptyLabel.configureLabel(size: 12, color: palette.secondaryText)
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func hitTest(_ point: NSPoint) -> NSView? {
		guard isVisible, !isHidden, let superview, hoverContainer.frame.contains(convert(point, from: superview)) else { return nil }
		return super.hitTest(point)
	}

	func applyPalette(_ palette: SpacePalette) {
		self.palette = palette
		anchorGlyph.contentTintColor = palette.secondaryText
		anchorContainer.layer?.backgroundColor = (isVisible ? palette.hoverFill : .clear).cgColor
		scrimView.applyPalette(palette)
		emptyLabel.textColor = palette.secondaryText
		for case let row as DownloadTrayRowView in rowsStack.arrangedSubviews {
			row.applyPalette(palette)
		}
	}

	func bounceAnchor() {
		guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = anchorContainer.layer else { return }
		let down = layer.verticalDirection
		layer.animateKeyframes(
			"transform.translation.y", values: [0, 5.0 * down, -1.5 * down, 0.5 * down, 0],
			keyTimes: [0, 0.28, 0.62, 0.84, 1.0], duration: 0.34,
			timingFunctions: [.mosaicEaseOut, .init(name: .easeInEaseOut), .init(name: .easeInEaseOut), .init(name: .easeOut)],
			key: "downloadCatchBounce"
		)
	}

	static func animateDrop(
		in container: NSView, fromScreenPoint screenPoint: NSPoint, toAnchor anchor: NSView?,
		accentColor: NSColor, onLand: @escaping @MainActor () -> Void
	) {
		guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
		      let window = container.window, let hostLayer = container.layer,
		      container.bounds.width > 40, container.bounds.height > 40 else { return }

		let bounds = container.bounds
		let rawStart = container.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
		let start = CGPoint(x: min(max(rawStart.x, 18), bounds.width - 18), y: min(max(rawStart.y, 18), bounds.height - 18))
		let end = anchor.map { container.convert(NSPoint(x: $0.bounds.midX, y: $0.bounds.midY), from: $0) } ?? CGPoint(x: 24, y: 22)

		let distance = hypot(end.x - start.x, end.y - start.y)
		let highY = max(start.y, end.y)
		let desiredPeak = min(max(24, bounds.height - 20 - highY), min(130, max(55, distance * 0.18)))
		let lift = desiredPeak + sqrt(desiredPeak * desiredPeak + desiredPeak * abs(start.y - end.y))
		let control = CGPoint(x: start.x + (end.x - start.x) * 0.45, y: highY + lift)

		let scale = window.backingScaleFactor
		let badge = CALayer()
		badge.bounds = CGRect(x: 0, y: 0, width: 26, height: 26)
		badge.position = end; badge.zPosition = 1000; badge.opacity = 0; badge.cornerRadius = 13
		badge.backgroundColor = accentColor.cgColor; badge.borderWidth = 0.75
		badge.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
		badge.shadowColor = NSColor.black.cgColor; badge.shadowOpacity = 0.32
		badge.shadowRadius = 6; badge.shadowOffset = CGSize(width: 0, height: -2)
		badge.contentsScale = scale

		let iconLayer = CALayer()
		iconLayer.frame = CGRect(x: 6, y: 6, width: 14, height: 14)
		iconLayer.contentsGravity = .resizeAspect
		iconLayer.setSymbol("arrow.down", pointSize: 12, weight: .bold, color: .white, scale: scale)
		badge.addSublayer(iconLayer)
		hostLayer.addSublayer(badge)

		let path = CGMutablePath()
		path.move(to: start)
		path.addQuadCurve(to: end, control: control)

		let flight = CAKeyframeAnimation(keyPath: "position")
		flight.path = path; flight.calculationMode = .paced
		flight.timingFunction = CAMediaTimingFunction(controlPoints: 0.30, 0.0, 0.75, 0.22)
		let popScale = CAKeyframeAnimation(keyPath: "transform.scale")
		popScale.values = [0.45, 1.08, 1.0, 0.65]; popScale.keyTimes = [0, 0.16, 0.72, 1.0]
		let fade = CAKeyframeAnimation(keyPath: "opacity")
		fade.values = [0.0, 1.0, 1.0, 0.0]; fade.keyTimes = [0, 0.10, 0.86, 1.0]

		let group = CAAnimationGroup()
		group.animations = [flight, popScale, fade]
		group.duration = min(0.56, max(0.40, 0.38 + Double(distance) / 4200.0))
		group.fillMode = .forwards; group.isRemovedOnCompletion = false

		CATransaction.animate({
			badge.add(group, forKey: "downloadDropArc")
		}) { [weak badge] in
			badge?.removeFromSuperlayer(); onLand()
		}
	}

	func refreshIfVisible() {
		if isVisible {
			loadAndPresent(revealIfHidden: false)
		}
	}

	func dismiss(animated: Bool = true) {
		dismissTask?.cancel(); dismissTask = nil
		refreshTask?.cancel(); refreshTask = nil
		if isVisible || !isHidden {
			transition(visible: false, animated: animated)
		}
	}

	private func loadAndPresent(revealIfHidden: Bool) {
		refreshTask?.cancel()
		let includePrivate = self.includePrivate
		refreshTask = Task { @MainActor [weak self] in
			guard let self else { return }
			let entries = await self.downloadManager.loadRecentEntries(limit: 4, includePrivate: includePrivate)
			guard !Task.isCancelled else { return }
			if revealIfHidden {
				guard self.isVisible || self.shouldStayOpen else { return }
				self.updateContent(entries)
				if !self.isVisible {
					self.transition(visible: true, animated: true)
				}
			} else if self.isVisible {
				self.updateContent(entries)
			}
		}
	}

	private func transition(visible: Bool, animated: Bool) {
		let wasVisible = isVisible
		let midAnimation = !isHidden && wasVisible != visible
		isVisible = visible
		if !visible {
			structureObservation?.cancel(); structureObservation = nil
			progressObservation?.cancel(); progressObservation = nil
			lastStructureRevision = nil
			anchorContainer.setHovered(false); hoverContainer.setHovered(false)
		} else if structureObservation == nil {
			startObservingDownloads()
		}
		animationToken &+= 1
		let token = animationToken

		if visible {
			isHidden = false
			superview?.layoutSubtreeIfNeeded()
			layoutSubtreeIfNeeded()
		}
		anchorContainer.layer?.backgroundColor = (isVisible ? palette.hoverFill : .clear).cgColor
		if wasVisible != visible {
			onVisibilityChanged?(visible)
		}

		let views = rowsStack.arrangedSubviews
		let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
		guard animated else {
			CATransaction.withoutAnimation {
				scrimView.layer?.removeAllAnimations(); scrimView.layer?.opacity = visible ? 1 : 0
				resetRowLayers(views)
			}
			isHidden = !visible
			return
		}

		let fadeCurve = CAMediaTimingFunction(name: visible ? .easeOut : .easeIn)
		let onComplete: (@MainActor () -> Void)? = visible ? nil : { @MainActor [weak self] in
			guard let self, self.animationToken == token else { return }
			self.isHidden = true
			CATransaction.withoutAnimation { self.resetRowLayers(self.rowsStack.arrangedSubviews) }
		}
		CATransaction.animate({
			scrimView.layer?.animate(
				"opacity", from: midAnimation ? nil : Float(visible ? 0 : 1), to: Float(visible ? 1 : 0),
				duration: visible ? (reduceMotion ? 0.14 : 0.22) : 0.12,
				timing: visible ? .mosaicEaseOut : fadeCurve, key: "tray.opacity"
			)
			for (index, row) in views.enumerated() {
				guard let layer = row.layer else { continue }
				let step = views.count - index
				layer.animate(
					"opacity", from: midAnimation ? nil : Float(visible ? 0 : 1), to: Float(visible ? 1 : 0),
					duration: visible ? (reduceMotion ? 0.14 : 0.18 + Double(step) * 0.015) : 0.11,
					timing: fadeCurve, key: "tray.opacity"
				)
				if !reduceMotion {
					layer.animate(
						"transform.translation.y", from: midAnimation ? nil : (visible ? -CGFloat(step) * 20 : 0),
						to: visible ? 0 : -CGFloat(step) * 16,
						duration: visible ? 0.20 + Double(step) * 0.028 : 0.12,
						timing: visible ? Self.enterMoveCurve : Self.exitMoveCurve, key: "tray.y"
					)
				}
			}
		}, onComplete: onComplete)
	}

	fileprivate func setInteractionState(menuOpen: Bool? = nil, dragging: Bool? = nil) {
		if let menuOpen {
			isMenuOpen = menuOpen
		}
		if let dragging {
			isDragging = dragging
			if !dragging {
				refreshIfVisible()
			}
		}
		isHoverLocked ? dismissTask?.cancel() : scheduleDismissIfNeeded()
	}

	fileprivate func activate(_ entry: DownloadManager.RecentDownloadEntry, iconScreenRect: NSRect) {
		guard let url = entry.readyFileURL else { return }
		if DownloadManager.isPreviewable(url) {
			onPreviewFile?(url, iconScreenRect)
		} else {
			NSWorkspace.shared.open(url)
		}
		dismiss()
	}

	fileprivate func trash(_ url: URL) {
		if downloadManager.trashFile(at: url) {
			refreshIfVisible()
		}
	}

	private func startObservingDownloads() {
		structureObservation = observe { [weak self] in
			guard let self else { return }
			let rev = self.downloadManager.structureRevision
			let hadPrevious = self.lastStructureRevision != nil
			guard self.lastStructureRevision != rev else { return }
			self.lastStructureRevision = rev
			if hadPrevious {
				self.refreshIfVisible()
			}
		}
		progressObservation = observe { [weak self] in
			guard let self else { return }
			let items = self.downloadManager.items
			for case let row as DownloadTrayRowView in self.rowsStack.arrangedSubviews {
				if let id = row.entry?.activeItem?.id, let item = items[id: id], item.status == .inProgress {
					row.updateProgress(item)
				}
			}
		}
	}

	private func scheduleDismissIfNeeded() {
		dismissTask?.cancel()
		guard isVisible, !shouldStayOpen else { return }
		dismissTask = Task { @MainActor [weak self] in
			try? await Task.sleep(for: .milliseconds(90))
			guard !Task.isCancelled, let self,
			      !self.shouldStayOpen, !self.anchorContainer.isMouseInside, !self.hoverContainer.isMouseInside else { return }
			self.dismiss()
		}
	}

	private func resetRowLayers(_ views: [NSView]) {
		for view in views {
			view.layer?.removeAllAnimations()
			view.layer?.opacity = 1
			view.layer?.transform = CATransform3DIdentity
		}
	}

	private func addFullWidthRow(_ view: NSView) {
		rowsStack.addArrangedSubview(view)
		view.snp.remakeConstraints {
			$0.height.equalTo(Self.rowHeight)
			$0.leading.trailing.equalToSuperview()
		}
	}

	func updateContent(_ entries: [DownloadManager.RecentDownloadEntry]) {
		let entries = entries.reversed()
		let existing = rowsStack.arrangedSubviews.compactMap { $0 as? DownloadTrayRowView }
		if !entries.isEmpty, existing.map(\.entry?.id) == entries.map(\.id) {
			zip(existing, entries).forEach { $0.configure(with: $1, palette: palette) }
			return
		}
		var byID = Dictionary(uniqueKeysWithValues: existing.compactMap { row in row.entry.map { ($0.id, row) } })
		rowsStack.clearArrangedSubviews()
		guard !entries.isEmpty else {
			emptyLabel.textColor = palette.secondaryText
			addFullWidthRow(emptyLabel)
			return
		}
		for entry in entries {
			let row = byID.removeValue(forKey: entry.id) ?? DownloadTrayRowView(tray: self)
			row.configure(with: entry, palette: palette)
			addFullWidthRow(row)
		}
	}
}

@MainActor
private final class DownloadTrayRowView: ClickableView, NSDraggingSource {
	private static let thumbnailCache = NSCache<NSString, NSImage>()

	private weak var tray: SidebarDownloadsTrayView?
	private let iconView = NSImageView()
	private let titleLabel = NSTextField(labelWithString: "")
	private let subtitleLabel = NSTextField(labelWithString: "")
	fileprivate private(set) var entry: DownloadManager.RecentDownloadEntry?
	private var palette: SpacePalette = .default
	private var isMenuOpen = false
	private var loadedIconKey: String?
	private var thumbnailTask: Task<Void, Never>?

	init(tray: SidebarDownloadsTrayView) {
		self.tray = tray
		super.init(frame: .zero)
		styleRounded(radius: 9)
		iconView.imageScaling = .scaleProportionallyUpOrDown
		iconView.styleRounded(radius: 0, border: .white.withAlphaComponent(0.14), clips: true)
		titleLabel.configureLabel(size: 13.5, weight: .medium, lineBreak: .byTruncatingTail, compressible: true)
		titleLabel.maximumNumberOfLines = 1
		subtitleLabel.configureLabel(size: 12, lineBreak: .byTruncatingTail, compressible: true)
		subtitleLabel.maximumNumberOfLines = 1

		let textStack = NSStackView.make(.vertical, spacing: 2, alignment: .leading, views: [titleLabel, subtitleLabel])
		addSubviews(iconView, textStack)
		iconView.snp.makeConstraints { $0.leading.equalToSuperview().offset(6); $0.centerY.equalToSuperview(); $0.size.equalTo(36) }
		textStack.snp.makeConstraints { $0.leading.equalTo(iconView.snp.trailing).offset(10); $0.trailing.equalToSuperview().inset(8); $0.centerY.equalToSuperview() }

		onClick = { [weak self] in
			guard let self, let entry = self.entry else { return }
			let rect = self.window.map { $0.convertToScreen(self.iconView.convert(self.iconView.bounds, to: nil)) } ?? .zero
			self.tray?.activate(entry, iconScreenRect: rect)
		}
		onBeginDrag = { [weak self] event in
			guard let self, let url = self.entry?.readyFileURL else { return false }
			let dragItem = NSDraggingItem(pasteboardWriter: url as NSURL)
			dragItem.setDraggingFrame(self.iconView.frame, contents: self.iconView.image ?? NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false)))
			self.tray?.setInteractionState(dragging: true)
			self.beginDraggingSession(with: [dragItem], event: event, source: self)
			return true
		}
		contextMenuProvider = { [weak self] in self?.buildContextMenu() }
	}

	override func viewWillMove(toSuperview newSuperview: NSView?) {
		super.viewWillMove(toSuperview: newSuperview)
		if newSuperview == nil {
			thumbnailTask?.cancel(); thumbnailTask = nil
		}
	}

	func configure(with entry: DownloadManager.RecentDownloadEntry, palette: SpacePalette) {
		self.entry = entry
		titleLabel.stringValue = entry.filename
		subtitleLabel.stringValue = Self.subtitle(for: entry)
		toolTip = entry.filename
		applyPalette(palette)
		updateIcon(for: entry)
	}

	func updateProgress(_ item: DownloadItem) {
		subtitleLabel.stringValue = Self.progressSubtitle(for: item)
	}

	func applyPalette(_ palette: SpacePalette) {
		self.palette = palette
		iconView.layer?.borderColor = palette.overlay(dark: 0.14, light: 0.10).cgColor
		titleLabel.textColor = palette.primaryText
		subtitleLabel.textColor = palette.secondaryText
		updateHighlight()
	}

	override func hoverDidChange() {
		updateHighlight()
	}

	private func updateHighlight() {
		layer?.backgroundColor = (isHovered || isMenuOpen ? palette.hoverFill : .clear).cgColor
	}

	private func setIcon(_ image: NSImage, thumbnail: Bool) {
		iconView.image = image
		iconView.layer?.cornerRadius = thumbnail ? 5 : 0
		iconView.layer?.borderWidth = thumbnail ? 0.5 : 0
	}

	private func updateIcon(for entry: DownloadManager.RecentDownloadEntry) {
		let filePath = entry.fileURL?.path(percentEncoded: false)
		let key = "\(filePath ?? entry.filename)|\(entry.date.timeIntervalSinceReferenceDate)|\(entry.activeItem == nil)"
		guard loadedIconKey != key else { return }
		loadedIconKey = key
		thumbnailTask?.cancel(); thumbnailTask = nil

		guard entry.isFilePresent, let url = entry.fileURL, let path = filePath else {
			let type = UTType(filenameExtension: URL(filePath: entry.filename, directoryHint: .notDirectory).pathExtension) ?? .data
			setIcon(NSWorkspace.shared.icon(for: type), thumbnail: false)
			return
		}
		let previewable = entry.activeItem == nil && DownloadManager.isPreviewable(url)
		if previewable, let cached = Self.thumbnailCache.object(forKey: key as NSString) {
			setIcon(cached, thumbnail: true)
			return
		}
		setIcon(NSWorkspace.shared.icon(forFile: path), thumbnail: false)
		guard previewable else { return }

		let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 36, height: 36), scale: window?.backingScaleFactor ?? 2, representationTypes: .thumbnail)
		thumbnailTask = Task { @MainActor [weak self] in
			guard let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request),
			      !Task.isCancelled, let self, self.loadedIconKey == key else { return }
			Self.thumbnailCache.setObject(rep.nsImage, forKey: key as NSString)
			self.setIcon(rep.nsImage, thumbnail: true)
		}
	}

	private static func progressSubtitle(for item: DownloadItem) -> String {
		if item.totalBytes > 0 {
			return "\(item.bytesWritten.formatted(.byteCount(style: .file))) of \(item.totalBytes.formatted(.byteCount(style: .file)))"
		}
		return item.bytesWritten > 0 ? item.bytesWritten.formatted(.byteCount(style: .file)) : "Downloading…"
	}

	private static func subtitle(for entry: DownloadManager.RecentDownloadEntry) -> String {
		if let item = entry.activeItem, item.status == .inProgress {
			return progressSubtitle(for: item)
		}
		return abs(entry.date.timeIntervalSinceNow) < 45 ? "Just now" : entry.date.formatted(.relative(presentation: .numeric, unitsStyle: .wide))
	}

	override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
		super.willOpenMenu(menu, with: event)
		isMenuOpen = true; updateHighlight(); tray?.setInteractionState(menuOpen: true)
	}

	override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
		super.didCloseMenu(menu, with: event)
		isMenuOpen = false; syncHover(); updateHighlight(); tray?.setInteractionState(menuOpen: false)
	}

	func draggingSession(_: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
		context == .outsideApplication ? [.copy, .move, .link, .generic] : [.copy, .generic]
	}

	func draggingSession(_: NSDraggingSession, endedAt _: NSPoint, operation _: NSDragOperation) {
		tray?.setInteractionState(dragging: false)
	}

	private func buildContextMenu() -> NSMenu {
		let url = entry?.fileURL
		let exists = entry?.isFilePresent == true && url != nil
		let ready = entry?.readyFileURL != nil
		let menu = NSMenu()
		menu.autoenablesItems = false
		menu.addAction("Open") {
			[weak self] in if let url {
				NSWorkspace.shared.open(url); self?.tray?.dismiss()
			}
		}.isEnabled = ready
		menu.addAction("Show in Finder") {
			[weak self] in if let url {
				NSWorkspace.shared.activateFileViewerSelecting([url]); self?.tray?.dismiss()
			}
		}.isEnabled = exists
		menu.addItem(.separator())
		menu.addAction("Copy File") {
			if let url {
				NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([url as NSURL])
			}
		}.isEnabled = ready
		menu.addShareMenuItem(for: url.map { [$0] } ?? [], enabled: ready)
		menu.addItem(.separator())
		menu.addAction("Move to Trash") {
			[weak self] in if let url {
				self?.tray?.trash(url)
			}
		}.isEnabled = ready
		return menu
	}
}
