import SwiftUI
import MailflareCore
import UniformTypeIdentifiers

struct ComposeView: View {
	@Environment(MailStore.self) private var store
	@State var draft: ComposeDraft
	private let originalDraft: ComposeDraft
	let window: ComposeWindow
	@State private var error: String?
	@State private var controller = ComposerController()
	@Environment(\.colorScheme) private var colorScheme
	@Environment(\.displayScale) private var displayScale
	@State private var showQuoted = false
	@State private var quotedHeight: CGFloat = 0
	@State private var saveTemplateOpen = false
	@State private var templateTitle = ""
	@State private var isDropTarget = false
	@State private var templatesOpen = false
	@State private var fromOpen = false
	@State private var editorReady = false
	@State private var pendingSignature: String?
	@State private var refreshingSignature: Bool
	@State private var signatureRevision = 0
	@State private var showCc: Bool
	@State private var height: CGFloat = 660
	@State private var showBcc: Bool
	@State private var promptOpen = false
	@State private var prompt = ""
	@State private var writing = false
	@State private var writeTask: Task<Void, Never>?
	@FocusState private var promptFocused: Bool
	@State private var checkingEditor = false
	@State private var confirmClose = false

	init(draft: ComposeDraft, window: ComposeWindow) {
		_draft = State(initialValue: draft)
		originalDraft = draft
		self.window = window
		_refreshingSignature = State(initialValue: draft.title == "New Message" && draft.automaticSignature != nil && draft.accountID != nil)
		_showCc = State(initialValue: !draft.cc.isEmpty)
		_showBcc = State(initialValue: !draft.bcc.isEmpty)
	}

	private var signatureAccount: String? { draft.senderAccountID ?? draft.accountID }

	private func updateSignature() {
		guard let sender = store.composeSender(for: draft) else { return }
		let next = store.profiles.signatureHTML(sender.accountID, identityID: sender.identity.id)
		guard draft.automaticSignature != next else { return }
		if let previous = draft.automaticSignature, draft.body == previous { draft.body = next }
		draft.automaticSignature = next
		pendingSignature = next
		if editorReady { applyPendingSignature() }
	}

	private func applyPendingSignature() {
		guard let next = pendingSignature else { return }
		signatureRevision += 1
		let revision = signatureRevision
		controller.replaceSignature(html: next) { body in
			guard revision == signatureRevision else { return }
			if let body {
				draft.body = body
				pendingSignature = nil
			} else { error = "Couldn’t update the signature. Reopen this draft to try again." }
		}
	}

	private var signatureReady: Bool { !refreshingSignature && pendingSignature == nil }
	private var canSend: Bool { store.composerWrite == nil && !checkingEditor && signatureReady && !Addresses.parse(draft.to).isEmpty && draft.invalidRecipient == nil && store.composeSender(for: draft) != nil }
	private var canSaveDraft: Bool { signatureReady && store.composeSender(for: draft) != nil }

	private static let attachmentLimit = 10 * 1024 * 1024

	var body: some View {
		let senders = store.inAccountDisplayOrder(store.composeSenders(for: draft), by: \.accountID)
		VStack(spacing: 0) {
			VStack(spacing: 0) {
				fromRow(senders)
				rule
				recipientRow("To", text: $draft.to)
				rule
				if showCc {
					recipientRow("Cc", text: $draft.cc)
					rule
				}
				if showBcc {
					recipientRow("Bcc", text: $draft.bcc)
					rule
				}
				field("Subject", text: $draft.subject)
				rule
				formattingBar
			}
			.background(AppTheme.composeHeader)
			.zIndex(3) // Menus and formatting popovers extend over the editor.
			hairline
			ComposerEditor(initialHTML: draft.body, controller: controller, onChange: { draft.body = $0 }, onFiles: addFiles, onReady: {
				editorReady = true
				applyPendingSignature()
			})
				.frame(minHeight: 140, maxHeight: .infinity)
			if !draft.quotedHTML.isEmpty { quoted }
			if !draft.attachments.isEmpty {
				rule
				attachmentChips
			}

			if let error {
				Text(error).font(Typography.notice).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
					.padding(.horizontal, 16).padding(.bottom, 6)
			}

			if promptOpen { promptBar.zIndex(4) }

			// Its tooltips and the templates dropdown open upward over everything above.
			actionBar
				.padding(.horizontal, 16).padding(.vertical, 12)
				.zIndex(5)
		}
		.toolbar { sendToolbarItem }
		.onChange(of: draft) { _, updated in if store.compose?.id == updated.id { store.compose = updated } }
		.disabled(store.composerWrite != nil)
		.onChange(of: window.closeRequest, initial: true) { previous, current in
			if previous != current || window.waitingForExit { requestClose() }
		}
		.task(id: signatureAccount) {
			guard draft.title == "New Message", draft.automaticSignature != nil, let account = signatureAccount else { return }
			await store.refreshSignatures(account)
			guard !Task.isCancelled, signatureAccount == account else { return }
			updateSignature()
			refreshingSignature = false
		}
		.onDisappear { writeTask?.cancel() }
		.frame(minWidth: 540, minHeight: 440)
		.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
		.background(AppTheme.mailBackground)
		.overlay { if isDropTarget { Rectangle().stroke(Color.accentColor, lineWidth: 2) } }
		.attachmentDrop(isTargeted: $isDropTarget) { addFiles($0) }
		.alert("Save as Template", isPresented: $saveTemplateOpen) {
			TextField("Title", text: $templateTitle)
			Button("Save") { store.templates.add(title: templateTitle, html: draft.body) }
			Button("Cancel", role: .cancel) {}
		} message: {
			Text("Saves the message body so you can insert it in later messages.")
		}
		.alert("Save this message as a draft?", isPresented: $confirmClose) {
			Button("Save Draft") { saveDraft() }.disabled(!canSaveDraft)
			Button("Don’t Save", role: .destructive) { store.closeComposer(draft.id) }
			Button("Cancel", role: .cancel) { window.finishExit(false) }
		}
	}

	/// Cc and Bcc, at the end of the To row: each shows or hides its own field.
	private var ccToggles: some View {
		HStack(spacing: 4) {
			toggleButton("Cc", isOn: showCc) { showCc.toggle() }
				.disabled(showCc && Addresses.List(draft.cc).firstInvalid() != nil)
			toggleButton("Bcc", isOn: showBcc) { showBcc.toggle() }
				.disabled(showBcc && Addresses.List(draft.bcc).firstInvalid() != nil)
		}
	}

	private func toggleButton(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			Text(title).font(Typography.notice)
				.foregroundStyle(isOn ? Color.primary : Color.secondary)
				.padding(.horizontal, 7).padding(.vertical, 3)
				.background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isOn ? AppTheme.railSelection : .clear))
				.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.help(isOn ? "Hide \(title)" : "Show \(title)")
	}

	// MARK: Body tools

	/// The quoted original is re-colored for the dark window when it has no dark styles of its own.
	private var quoteNeedsAdapting: Bool {
		colorScheme == .dark && !draft.quotedHTML.isEmpty && !MessageAppearance.supportsDark(draft.quotedHTML)
	}

	private var formattingBar: some View {
		FormattingToolbar(controller: controller) {
			// Same state as the reader's colors button: shown where the quoted mail has no dark styles.
			if quoteNeedsAdapting {
				TitlebarIconButton(
					icon: .colors,
					help: store.adaptColors ? "Show Original Colors" : "Adapt Colors to Dark Mode",
					isActive: !store.adaptColors
				) { store.toggleAdaptColors() }
			}
			TitlebarIconButton(icon: .attachment, help: "Attach files (up to 10 MB each)", tooltipTrailing: true) { attach() }
		}
		.padding(.horizontal, 12).padding(.vertical, 4)
	}

	/// The quoted original, folded behind a toggle as in the web composer.
	private var quoted: some View {
		VStack(alignment: .leading, spacing: 0) {
			Button { withAnimation(.snappy(duration: 0.2)) { showQuoted.toggle() } } label: {
				HStack(spacing: 6) {
					HIcon(.chevronRight, size: 10).rotationEffect(.degrees(showQuoted ? 90 : 0))
					Text(showQuoted ? "Hide quoted text" : "Show quoted text").font(Typography.notice)
				}
				.foregroundStyle(.secondary)
				.padding(.horizontal, 16).padding(.vertical, 6)
				.frame(maxWidth: .infinity, alignment: .leading)
				.contentShape(Rectangle())
			}
			.buttonStyle(.plain)
			if showQuoted {
				ScrollView {
					MessageWebView(html: draft.quotedHTML, mode: quoteNeedsAdapting ? (store.adaptColors ? .adapted : .original) : .asIs, contentHeight: $quotedHeight)
						.frame(height: max(quotedHeight, 40))
				}
				.frame(height: min(max(quotedHeight, 40), 200))
			}
		}
	}

	private var attachmentChips: some View {
		ScrollView(.horizontal) {
			HStack(spacing: 8) {
				ForEach(draft.attachments) { a in
					let isImage = a.mimeType.hasPrefix("image/") && a.filePath != nil
					HStack(spacing: 6) {
						if isImage, let path = a.filePath { AttachmentThumb(path: path) } else { HIcon(.attachment, size: 13) }
						Text(a.name).font(Typography.notice).lineLimit(1)
						Text(ByteCountFormatter.string(fromByteCount: Int64(a.size), countStyle: .file))
							.font(Typography.meta).foregroundStyle(.secondary)
						Button { draft.attachments.removeAll { $0.id == a.id } } label: { HIcon(.close, size: 11) }
							.buttonStyle(.light).foregroundStyle(.secondary)
					}
					.padding(.leading, isImage ? 3 : 14).padding(.trailing, 14).padding(.vertical, isImage ? 3 : 10)
					.background(AppTheme.composerContextFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
				}
			}
			.padding(10)
		}
	}

	// MARK: Actions

	private var actionBar: some View {
		HStack(spacing: 8) {
			Button("Save Draft") { withEditorSnapshot { _ in saveDraft() } }
				.buttonStyle(.pill).disabled(!canSaveDraft || checkingEditor)
			if aiReady {
				TitlebarIconButton(icon: .sparkles, help: "AI Writer", isActive: promptOpen, tooltipAbove: true) { togglePrompt() }
			} else {
				Button {
					store.settingsPage = .ai
					store.presentMailWindow()
				} label: {
					Label("Set Up AI Writer", systemImage: "sparkles")
				}
				.labelStyle(.titleAndIcon)
				.buttonStyle(.borderless)
				.help("Open AI Providers in Settings")
			}
			Spacer()
			templatesButton
		}
	}

	// MARK: AI Writer

	private var aiReady: Bool { store.ai.writerClient != nil }

	private func togglePrompt() {
		withAnimation(.snappy(duration: 0.2)) { promptOpen.toggle() }
		if promptOpen { promptFocused = true } else { writeTask?.cancel(); controller.focus() }
	}

	/// The prompt field, right above the footer buttons: Enter or the arrow writes into the body.
	private var promptBar: some View {
		HStack(spacing: 8) {
			HIcon(.sparkles, size: 14).foregroundStyle(.secondary)
			TextField(draft.body.isEmpty ? "Describe the message to write…" : "Tell AI how to change this message…", text: $prompt)
				.textFieldStyle(.plain).font(Typography.body)
				.focused($promptFocused)
				.disabled(writing)
				.onSubmit(writeWithAI)
				.onExitCommand { togglePrompt() }
			if writing {
				ProgressView().controlSize(.small)
				TitlebarIconButton(icon: .close, help: "Stop") { writeTask?.cancel() }
			} else {
				TitlebarIconButton(icon: .send, help: "Write (↩)", isEnabled: !prompt.trimmingCharacters(in: .whitespaces).isEmpty) { writeWithAI() }
			}
		}
		.padding(.horizontal, 12).padding(.vertical, 6)
		.background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(AppTheme.railSelection.opacity(0.7)))
		.padding(.horizontal, 16).padding(.top, 4)
		.transition(.opacity)
	}

	private func writeWithAI() {
		let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !writing, !text.isEmpty, let client = store.ai.writerClient else { return }
		error = nil
		writing = true
		let snapshot = draft
		let instructions = store.ai.writerInstructions
		writeTask = Task {
			defer { writing = false }
			do {
				let html = try await AIWriter.write(client: client, prompt: text, draft: snapshot, instructions: instructions)
				guard !Task.isCancelled else { return }
				controller.replaceAll(html: html)
				prompt = ""
			} catch is CancellationError {
			} catch {
				self.error = describe(error)
			}
		}
	}

	@ToolbarContentBuilder
	private var sendToolbarItem: some ToolbarContent {
		let item = ToolbarItem(placement: .primaryAction) {
			Button(action: submit) {
				HStack(spacing: 7) {
					Text("Send")
					Text(verbatim: "⌘↩").opacity(0.65)
						.accessibilityHidden(true)
				}
			}
			.buttonStyle(.pillProminent)
			.keyboardShortcut(.return, modifiers: .command)
			.disabled(!canSend)
			.fixedSize()
			.padding(.horizontal, 7)
		}
		if #available(macOS 26.0, *) {
			item.sharedBackgroundVisibility(.hidden)
		} else {
			item
		}
	}

	private var templatesButton: some View {
		Button {
			withAnimation(.snappy(duration: 0.2)) { templatesOpen.toggle() }
		} label: {
			HStack(spacing: 6) {
				Text("Templates")
				HIcon(.chevronDown, size: 11).rotationEffect(.degrees(templatesOpen ? 0 : 180))
			}
		}
		.buttonStyle(.pill)
		.overlay(alignment: .bottomTrailing) {
			if templatesOpen { templatesDropdown.offset(y: -38) }
		}
		.clickAway(isActive: templatesOpen) { closeTemplates() }
	}

	private func closeTemplates() { withAnimation(.snappy(duration: 0.2)) { templatesOpen = false } }

	private var templatesDropdown: some View {
		DropdownCard(width: 270, anchor: .bottomTrailing) {
			DropdownLabel(title: "Templates")
			let items = store.templates.items
			if items.isEmpty {
				DropdownRow(label: "No templates yet", isEnabled: false) {}
			} else {
				ScrollView {
					VStack(spacing: 2) {
						ForEach(items) { template in
							DropdownRow(label: template.title, onDelete: { store.templates.remove(template.id) }) {
								apply(template)
								closeTemplates()
							}
						}
					}
				}
				.frame(height: min(CGFloat(items.count) * 34, 204))
			}
			DropdownDivider()
			DropdownRow(label: "Save Message as Template…", icon: .add, isEnabled: !draft.body.isEmpty) {
				templateTitle = draft.subject
				closeTemplates()
				saveTemplateOpen = true
			}
		}
	}

	// MARK: From

	/// Like a Settings dropdown: the label on the left, then the choice across the rest of the row
	/// with its chevron at the far right, opening the same card below it.
	private func fromRow(_ senders: [MailStore.ComposeSender]) -> some View {
		let selected = store.composeSender(for: draft)
		return HStack(spacing: 0) {
			label("From")
			if senders.count > 1 || (selected == nil && !senders.isEmpty) {
				FromPickerButton(text: selected?.identity.composerLabel ?? "Choose Sender", isOpen: fromOpen) {
					withAnimation(.snappy(duration: 0.2)) { fromOpen.toggle() }
				}
				.overlay(alignment: .topLeading) {
					if fromOpen {
						fromDropdown(senders, selectedID: selected?.id)
							.offset(y: 32)
					}
				}
				.clickAway(isActive: fromOpen) { withAnimation(.snappy(duration: 0.2)) { fromOpen = false } }
			} else {
				Text(selected?.identity.composerLabel ?? "No sending address")
					.font(Typography.body).lineLimit(1)
					.padding(.leading, 8)
					.frame(maxWidth: .infinity, alignment: .leading)
			}
		}
		.composeHeaderRow()
		.zIndex(fromOpen ? 10 : 0)
	}

	private func fromDropdown(_ senders: [MailStore.ComposeSender], selectedID: String?) -> some View {
		let groups = Dictionary(grouping: senders) { $0.identity.senderDomain }
		var seen = Set<String>()
		let domains = senders.map(\.identity.senderDomain).filter { seen.insert($0).inserted }
		let rows = VStack(spacing: 2) {
			ForEach(domains, id: \.self) { domain in
				if domain != domains.first { DropdownDivider().accessibilityHidden(true) }
				ForEach(groups[domain, default: []]) { sender in
					DropdownRow(label: sender.identity.composerLabel, isSelected: sender.id == selectedID) {
						let previousAccount = signatureAccount
						if store.chooseSender(sender, for: &draft) {
							if previousAccount != signatureAccount, draft.title == "New Message", draft.automaticSignature != nil {
								refreshingSignature = true
							}
							updateSignature()
						}
						withAnimation(.snappy(duration: 0.2)) { fromOpen = false }
					}
				}
			}
		}
		return DropdownCard(width: nil, anchor: .topLeading) {
			ViewThatFits(in: .vertical) {
				rows
				ScrollView { rows }
			}
		}
		.frame(height: height - 84, alignment: .top)
	}

	private func apply(_ template: ComposeTemplates.Template) {
		if draft.subject.trimmingCharacters(in: .whitespaces).isEmpty { draft.subject = template.title }
		controller.insert(html: template.html)
	}

	private func submit() {
		guard canSend else { return }
		withEditorSnapshot { _ in commit(send: true) }
	}

	private func saveDraft() {
		commit(send: false)
	}

	private func commit(send: Bool) {
		guard signatureReady else { window.finishExit(false); return }
		error = nil
		do {
			try store.commit(draft, send: send) { queued in
				if !queued {
					error = store.banner
					window.finishExit(false)
				}
			}
		} catch {
			self.error = describe(error)
			window.finishExit(false)
		}
	}

	private func requestClose() {
		if saveTemplateOpen || checkingEditor { window.finishExit(false); return }
		guard !confirmClose, store.composerWrite == nil else { return }
		withEditorSnapshot { edited in
			if edited || draft.hasEditedHeaders(since: originalDraft) || store.failedComposerID == draft.id {
				confirmClose = true
			} else {
				store.closeComposer(draft.id)
			}
		}
	}

	private func withEditorSnapshot(_ completion: @escaping (Bool) -> Void) {
		guard !checkingEditor else { return }
		checkingEditor = true
		let apply: (ComposerController.Snapshot?) -> Void = { snapshot in
			checkingEditor = false
			guard store.compose?.id == draft.id else { return }
			if let snapshot { draft.body = snapshot.html }
			let edited = snapshot?.edited ?? (draft.body != originalDraft.body && draft.body != draft.automaticSignature)
			completion(edited)
		}
		if editorReady { controller.snapshot(apply) } else { apply(nil) }
	}

	// MARK: Fields

	private var hairline: some View { Rectangle().fill(AppTheme.cardStroke).frame(height: 1 / displayScale) }
	private var rule: some View { hairline.padding(.horizontal, 16) }

	private func label(_ text: String) -> some View {
		Text(text).font(Typography.notice).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
	}

	private func field(_ title: String, text: Binding<String>) -> some View {
		HStack(spacing: 8) {
			label(title)
			TextField("", text: text).textFieldStyle(.plain).font(Typography.body)
				.accessibilityLabel(title)
		}
		.composeHeaderRow()
	}

	private func recipientRow(_ title: String, text: Binding<String>) -> some View {
		HStack(alignment: .firstTextBaseline, spacing: 8) {
			label(title)
			ComposeRecipientField(text: text, title: title, suppressed: fromOpen) { store.suggestions($0, for: draft) }
			if title == "To" { ccToggles }
		}
		.composeHeaderRow()
		.raisedWhileDropdownOpen()
	}

	// MARK: Attachments

	private func attach() {
		let panel = NSOpenPanel()
		panel.allowsMultipleSelection = true
		guard panel.runModal() == .OK else { return }
		addFiles(panel.urls)
	}

	/// Adds files as attachments, skipping folders, repeats and anything over the upload limit.
	private func addFiles(_ urls: [URL]) {
		for url in urls {
			let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
			if values?.isDirectory == true { error = "\(url.lastPathComponent) is a folder. Compress it first."; continue }
			if draft.attachments.contains(where: { $0.filePath == url.path }) { continue }
			let size = values?.fileSize ?? 0
			if size > Self.attachmentLimit { error = "\(url.lastPathComponent) is over the 10 MB upload limit."; continue }
			let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
			draft.attachments.append(OutgoingAttachment(filePath: url.path, blobId: nil, name: url.lastPathComponent, mimeType: type, size: UInt64(size)))
		}
	}
}

private extension View {
	func composeHeaderRow() -> some View {
		padding(.horizontal, 16).padding(.vertical, 5).frame(minHeight: 40)
	}
}

private extension Identity {
	var composerLabel: String { name.isEmpty ? email : "\(name) <\(email)>" }

	var senderDomain: String {
		guard let separator = email.lastIndex(of: "@") else { return "" }
		return email[email.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
	}
}

/// The From choice: its text, and a chevron at the far end, on a soft fill when hovered or open.
private struct FromPickerButton: View {
	var text: String
	var isOpen: Bool
	var action: () -> Void
	@State private var isHovering = false

	var body: some View {
		Button(action: action) {
			HStack(spacing: 6) {
				Text(text).font(Typography.body).lineLimit(1)
				Spacer(minLength: 8)
				HIcon(.chevronDown, size: 12).foregroundStyle(.secondary).rotationEffect(.degrees(isOpen ? 180 : 0))
			}
			.padding(.horizontal, 8).padding(.vertical, 4)
			.frame(maxWidth: .infinity)
			.background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(isHovering || isOpen ? AppTheme.rowHighlight : .clear))
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.onHover { isHovering = $0 }
	}
}
