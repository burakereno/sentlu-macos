import SwiftUI
import ImageIO
import MailflareCore

/// The reply field held at the bottom of the reader, styled as an input. Inactive it is one line (the
/// reply so far, or a prompt) with Send at its end; a click or focus opens it with the formatting tools
/// and an editor that grows with the text up to four lines, then scrolls. A click anywhere else, or
/// Escape, folds it again. What is written is kept per message (`QuickReplies`) until it is sent.
struct QuickReplyBox: View {
	@Environment(MailStore.self) private var store
	let message: MessageSummary
	/// Captured when the reader opens, including its account.
	let source: String
	@Binding var attachments: [OutgoingAttachment]
	@Binding var error: String?

	@State private var isActive = false
	@AppStorage(ReadingSettings.quickReplyAllKey) private var defaultReplyAll = false
	@State private var editedDraft: QuickReplies.Draft?
	@State private var preview: MailStore.QuickReplyAllPreview?
	@State private var previewError: String?
	@State private var previewRequest = 0
	/// The editor's text height, as it reports it.
	@State private var textHeight: CGFloat = Self.lineHeight
	/// The editor web view has loaded; until then the one-line text stands in for it.
	@State private var editorReady = false
	@State private var controller = ComposerController()
	/// The reply is on its way: Send shows a spinner and does nothing until it is sent or fails.
	@State private var sending = false
	/// The AI prompt editor is open, or a rewrite is running; the box stays open for both.
	@State private var promptEditorOpen = false
	@State private var aiRunning = false

	/// One line of the editor's 14 px text at its 1.45 line height.
	static let lineHeight: CGFloat = 21
	private static let minLines: CGFloat = 2
	private static let maxLines: CGFloat = 4
	private static let animation = Animation.snappy(duration: 0.22)
	private static let sendSize: CGFloat = 28
	/// The folded card: one line between its top and bottom padding. Send is centred in it.
	private static let inactiveHeight: CGFloat = lineHeight + 8 + 10

	private var key: String { store.quickReplyKey(source) }
	private var draft: QuickReplies.Draft {
		get { editedDraft ?? QuickReplies.Draft(replyAll: defaultReplyAll) }
		nonmutating set {
			editedDraft = newValue
			store.keepQuickReply(newValue, source: source)
		}
	}
	private var needsRecipientPreview: Bool {
		draft.replyAll && (isActive || !draft.html.isEmpty || !attachments.isEmpty)
	}
	private var isBlank: Bool { PreviewText.plain(draft.html).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
	/// A reply needs words or a file to go.
	private var canSend: Bool {
		(!isBlank || !attachments.isEmpty) && (!draft.replyAll || preview?.to.isEmpty == false)
	}
	private let placeholder = "Write a reply…"
	private var editorHeight: CGFloat {
		min(max(textHeight, Self.lineHeight * Self.minLines), Self.lineHeight * Self.maxLines)
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 4) {
			if isActive {
				HStack(spacing: 8) {
					ScrollView(.horizontal) {
						FormattingToolbar(controller: controller, iconSize: RailMetrics.iconSize - 2)
							.withLeading(AIPromptMenu(
								controller: controller, html: draft.html, message: message,
								isOpen: $promptEditorOpen, isRunning: $aiRunning))
							.fixedSize()
					}
					.scrollIndicators(.hidden)
					.scrollBounceBehavior(.basedOnSize, axes: .horizontal)
					.frame(maxWidth: .infinity, alignment: .leading)
					.frame(height: TitlebarIconButton.size)
					// Keep the tools inside their column while their hover labels extend below it.
					.scrollClipDisabled()
					.mask { Rectangle().padding(.vertical, -2 * TitlebarIconButton.size) }
					replyModePicker
				}
				.padding(.leading, -4)
				.zIndex(1)
				.transition(.opacity)
				if draft.replyAll { recipientPreview.frame(maxWidth: .infinity, alignment: .trailing) }
			}
			if !attachments.isEmpty { attachmentChips }
			if let error { Text(error).font(Typography.meta).foregroundStyle(.red) }
			ZStack(alignment: .topLeading) {
				if isActive {
					if !editorReady { summaryLine }
					editor
				} else {
					Button(action: activate) { summaryLine }
						.buttonStyle(.plain)
				}
			}
			// Clear of the Send button floating over the corner.
			.padding(.trailing, Self.sendSize + 6)
			.frame(maxWidth: .infinity, alignment: .leading)
		}
		// A little more below than above, so the line sits centred in the card.
		.padding(.leading, 14).padding(.trailing, 8).padding(.top, 8).padding(.bottom, 10)
		.background {
			RoundedRectangle(cornerRadius: 12, style: .continuous).fill(AppTheme.composerFill)
				.onTapGesture { if isActive { controller.focus() } else { activate() } }
		}
		.overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(isActive ? AppTheme.outline : AppTheme.composerStroke, lineWidth: 1).allowsHitTesting(false))
		.overlay(alignment: .bottomTrailing) { sendButton.padding(.trailing, 6).padding(.bottom, (Self.inactiveHeight - Self.sendSize) / 2) }
		.contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
		.background(OutsideClickMonitor(isActive: isActive && !promptEditorOpen && !aiRunning) { deactivate() })
		.padding(.horizontal, 16).padding(.vertical, 11)
		.onAppear { editedDraft = store.quickReplies.draft(for: key) }
		.onChange(of: needsRecipientPreview, initial: true) { _, needed in
			if needed && previewRequest == 0 { previewRequest = 1 }
		}
		.task(id: previewRequest) {
			guard previewRequest > 0 else { return }
			previewError = nil
			do {
				let result = try await store.prepareQuickReplyAll(to: source)
				if !Task.isCancelled { preview = result }
			} catch {
				if !Task.isCancelled { previewError = describe(error) }
			}
		}
		.onChange(of: attachments.count) { old, new in
			if new > old {
				if editedDraft == nil { editedDraft = draft }
				activate()
			}
		}
		.attachmentDrop { addFiles($0) }
	}

	private var replyModePicker: some View {
		Picker("Reply mode", selection: Binding(get: { draft.replyAll }, set: { draft.replyAll = $0 })) {
			Text("Reply").tag(false)
			Text("Reply All").tag(true)
		}
		.labelsHidden().pickerStyle(.menu).controlSize(.small).fixedSize()
		.disabled(sending)
	}

	@ViewBuilder private var recipientPreview: some View {
		if let preview {
			if preview.to.isEmpty {
				Text("No reply recipients").font(Typography.meta).foregroundStyle(.secondary)
			} else {
				QuickReplyRecipients(to: preview.to, cc: preview.cc)
			}
		} else if let previewError {
			HStack {
				Text(previewError).lineLimit(2).help(previewError)
				Button("Retry") { previewRequest += 1 }.buttonStyle(.link)
			}
			.font(Typography.meta)
		} else {
			Text("Loading recipients…").font(Typography.meta).foregroundStyle(.secondary)
		}
	}

	private func addFiles(_ urls: [URL]) {
		let result = AttachmentFiles.make(from: urls, existing: attachments)
		attachments += result.attachments
		error = result.error
	}

	private var attachmentChips: some View {
		ScrollView(.horizontal, showsIndicators: false) {
			HStack(spacing: 8) {
				ForEach(attachments) { a in
					let isImage = a.mimeType.hasPrefix("image/") && a.filePath != nil
					HStack(spacing: 6) {
						if a.mimeType.hasPrefix("image/"), let path = a.filePath {
							Button { edit(a, path) } label: {
								AttachmentThumb(path: path).overlay(alignment: .bottomTrailing) {
									HIcon(.editCircle, size: 10)
										.foregroundStyle(.black.opacity(0.85))
										.padding(2)
										.background(.white, in: Circle())
										.offset(x: 3, y: 3)
								}
							}
							.buttonStyle(.plain).help("Preview and edit")
						} else {
							HIcon(.attachment, size: 13)
						}
						Text(a.name).font(Typography.notice).lineLimit(1)
						Text(ByteCountFormatter.string(fromByteCount: Int64(a.size), countStyle: .file))
							.font(Typography.meta).foregroundStyle(.secondary)
						Button { attachments.removeAll { $0.id == a.id } } label: { HIcon(.close, size: 11) }
							.buttonStyle(.light).foregroundStyle(.secondary)
					}
					.padding(.leading, isImage ? 3 : 14).padding(.trailing, 14).padding(.vertical, isImage ? 3 : 10)
					.background(AppTheme.composerContextFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
				}
			}
		}
	}

	/// The reply so far on one line, or the prompt when there is none.
	private var summaryLine: some View {
		Text(isBlank ? placeholder : PreviewText.plain(draft.html))
			.font(.system(size: 14))
			.foregroundStyle(isBlank ? .tertiary : .primary)
			.lineLimit(1)
			.frame(maxWidth: .infinity, alignment: .leading)
			.frame(height: Self.lineHeight)
			.contentShape(Rectangle())
			.pointerStyle(!isActive && !sending ? .horizontalText : nil)
			.allowsHitTesting(!isActive)
	}

	private var editor: some View {
		ComposerEditor(
			initialHTML: draft.html, controller: controller, placeholder: placeholder, fitsContent: true, autofocus: true,
			onChange: { body in if body != draft.html { draft.html = body } },
			onFiles: { addFiles($0) },
			onHeight: { height in
				guard abs(height - textHeight) > 0.5 else { return }
				withAnimation(Self.animation) { textHeight = height }
			},
			onReady: { editorReady = true },
			onEscape: { deactivate() }
		)
		.frame(height: editorHeight)
		.opacity(editorReady ? 1 : 0)
		.allowsHitTesting(!sending && !aiRunning)
	}

	private var sendButton: some View {
		let readyToSend = canSend && !aiRunning
		let emphasized = readyToSend || sending
		let action = draft.replyAll ? "Send Reply All" : "Send Reply"
		return Button(action: send) {
			Group {
				if sending {
					SendSpinner()
				} else {
					HIcon(.arrowUp)
				}
			}
				.foregroundStyle(emphasized ? AppTheme.prominentPillText : Color.primary)
				.frame(width: Self.sendSize, height: Self.sendSize)
				.background(Circle().fill(emphasized ? AppTheme.prominentPillFill : AppTheme.railSelection))
				.contentShape(Circle())
		}
		.buttonStyle(.plain)
		.disabled(!readyToSend || sending)
		.keyboardShortcut(isActive ? KeyboardShortcut(.return, modifiers: .command) : nil)
		.help(isActive ? "\(action) (⌘↩)" : action)
		.accessibilityLabel(Text(action))
	}

	/// Opens an attached image in the full-window editor; the edited copy replaces it.
	private func edit(_ a: OutgoingAttachment, _ path: String) {
		store.imageEditor = ImageEditSession(url: URL(fileURLWithPath: path), name: a.name) { url in
			guard let i = attachments.firstIndex(where: { $0.id == a.id }) else { return }
			let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
			if size > AttachmentFiles.limit { error = "The edited image is over the 10 MB upload limit."; return }
			error = nil
			attachments[i] = OutgoingAttachment(filePath: url.path, blobId: nil, name: url.lastPathComponent, mimeType: "image/png", size: UInt64(size))
		}
	}

	private func activate() {
		guard !isActive else { return }
		withAnimation(Self.animation) { isActive = true }
	}

	private func deactivate() {
		guard isActive else { return }
		withAnimation(Self.animation) {
			isActive = false
			editorReady = false
		}
	}

	private func send() {
		let files = attachments
		guard canSend, !sending, !aiRunning else { return }
		sending = true
		// The text stays until the reply is sent; then it leaves the box and joins the message.
		store.sendQuickReply(to: source, content: draft, preview: preview, attachments: files, onQueued: {
			sending = false
			attachments = []
			error = nil
			editedDraft = nil
			textHeight = Self.lineHeight
			isActive = false
			editorReady = false
		}, onFailure: { sending = false })
	}
}

private struct QuickReplyRecipients: View {
	let to: [EmailAddress]
	let cc: [EmailAddress]
	@State private var showingAddresses = false

	private func lines(_ key: KeyPath<EmailAddress, String>) -> [String] {
		var lines = ["To: " + to.map { $0[keyPath: key] }.joined(separator: ", ")]
		if !cc.isEmpty { lines.append("Cc: " + cc.map { $0[keyPath: key] }.joined(separator: ", ")) }
		return lines
	}

	var body: some View {
		Button { showingAddresses.toggle() } label: {
			HStack(spacing: 4) {
				Text(verbatim: lines(\.display).joined(separator: "  ·  ")).lineLimit(1)
				Image(systemName: "chevron.down").imageScale(.small)
			}
			.font(Typography.meta)
			.foregroundStyle(.secondary)
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.help("Show recipient addresses")
		.accessibilityLabel(Text(verbatim: lines(\.formatted).joined(separator: ". ")))
		.popover(isPresented: $showingAddresses) {
			let addresses = Text(verbatim: lines(\.formatted).joined(separator: "\n\n"))
				.font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
				.fixedSize(horizontal: false, vertical: true)
			ViewThatFits(in: .vertical) {
				addresses
				ScrollView { addresses }
			}
			.frame(width: 300).frame(maxHeight: 260).padding(12)
		}
	}
}

/// A spinning ring in the Send button's text color, so it reads on the button's fill in both themes.
private struct SendSpinner: View {
	@State private var spinning = false

	var body: some View {
		Circle()
			.trim(from: 0, to: 0.75)
			.stroke(AppTheme.prominentPillText, style: StrokeStyle(lineWidth: 2, lineCap: .round))
			.frame(width: 14, height: 14)
			.rotationEffect(.degrees(spinning ? 360 : 0))
			.onAppear { withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) { spinning = true } }
	}
}

/// Reports a click in the same window outside the view it backs, without taking the click: what was
/// clicked (a link in the message, another row) still gets it. Clicks in other windows, such as the
/// toolbar's link popover, are not outside.
private struct OutsideClickMonitor: NSViewRepresentable {
	var isActive: Bool
	var onOutside: () -> Void

	func makeNSView(context: Context) -> MonitorView { MonitorView() }

	func updateNSView(_ view: MonitorView, context: Context) {
		view.isActive = isActive
		view.onOutside = onOutside
	}

	final class MonitorView: NSView {
		var isActive = false
		var onOutside: () -> Void = {}
		private var monitor: Any?

		/// Never the target of a click itself.
		override func hitTest(_ point: NSPoint) -> NSView? { nil }

		override func viewDidMoveToWindow() {
			super.viewDidMoveToWindow()
			if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
			guard window != nil else { return }
			monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
				guard let self, self.isActive, event.window === self.window else { return event }
				if !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
					DispatchQueue.main.async { self.onOutside() }
				}
				return event
			}
		}
	}
}

/// A small preview of an image file, decoded at thumbnail size off the main thread.
struct AttachmentThumb: View {
	let path: String
	@State private var image: NSImage?

	var body: some View {
		Group {
			if let image { Image(nsImage: image).resizable().scaledToFill() } else { Color.secondary.opacity(0.15) }
		}
		.frame(width: 34, height: 34)
		.clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
		.task(id: path) {
			let path = path
			image = await Task.detached {
				guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
					  let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
						kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
						kCGImageSourceThumbnailMaxPixelSize: 80] as CFDictionary)
				else { return nil as NSImage? }
				return NSImage(cgImage: cg, size: .zero)
			}.value
		}
	}
}
