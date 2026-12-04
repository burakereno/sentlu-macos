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
	@State private var quotePalette = MessagePalette()
	@State private var showQuoted = false
	@State private var quotedHeight: CGFloat = 0
	@State private var saveTemplateOpen = false
	@State private var templateTitle = ""
	@State private var isDropTarget = false
	@State private var editorReady = false
	@State private var pendingSignature: String?
	@State private var refreshingSignature: Bool
	@State private var signatureRevision = 0
	@State private var showCc: Bool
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
		.task(id: colorScheme == .dark ? draft.quotedHTML : "") {
			await quotePalette.prepare(colorScheme == .dark ? draft.quotedHTML : nil)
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

	private var quoteMode: MessageWebView.Mode {
		.reading(quotePalette.choice(for: draft.quotedHTML) == true, in: colorScheme, adapt: store.adaptColors)
	}

	private var formattingBar: some View {
		FormattingToolbar(controller: controller) {
			if quoteMode != .asIs {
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
			if showQuoted && (colorScheme != .dark || quotePalette.choice(for: draft.quotedHTML) != nil) {
				ScrollView {
					MessageWebView(html: draft.quotedHTML, mode: quoteMode, contentHeight: $quotedHeight)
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
					Label {
						Text("Set Up AI Writer")
					} icon: {
						HIcon(.sparkles, size: 14)
					}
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
					HIcon(.send, size: 15).accessibilityHidden(true)
				}
			}
			.buttonStyle(.pillProminent)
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
		Menu("Templates") {
			let items = store.templates.items
			if items.isEmpty {
				Text("No templates yet")
			} else {
				ForEach(items) { template in Button(template.title) { apply(template) } }
				Divider()
				Menu("Delete Template") {
					ForEach(items) { template in
						Button(template.title, role: .destructive) { store.templates.remove(template.id) }
					}
				}
			}
			Button("Save Message as Template…") {
				templateTitle = draft.subject
				saveTemplateOpen = true
			}
			.disabled(draft.body.isEmpty)
		}
		.fixedSize()
	}

	private func fromRow(_ senders: [MailStore.ComposeSender]) -> some View {
		let selected = store.composeSender(for: draft)
		let groups = Dictionary(grouping: senders) { $0.identity.senderDomain }
		var seen = Set<String>()
		let domains = senders.map(\.identity.senderDomain).filter { seen.insert($0).inserted }
		let selection = Binding<String?>(get: { selected?.id }, set: { id in
			guard let sender = senders.first(where: { $0.id == id }) else { return }
			let previousAccount = signatureAccount
			guard store.chooseSender(sender, for: &draft) else { return }
			if previousAccount != signatureAccount, draft.title == "New Message", draft.automaticSignature != nil {
				refreshingSignature = true
			}
			updateSignature()
		})
		return HStack(spacing: 8) {
			label("From")
			if senders.count > 1 || (selected == nil && !senders.isEmpty) {
				Picker("From", selection: selection) {
					if selected == nil { Text("Choose Sender").tag(nil as String?) }
					ForEach(domains, id: \.self) { domain in
						if domain != domains.first { Divider() }
						ForEach(groups[domain, default: []]) { sender in
							Text(sender.identity.composerLabel).tag(Optional(sender.id))
						}
					}
				}
				.pickerStyle(.menu)
				.labelsHidden()
			} else {
				Text(selected?.identity.composerLabel ?? "No sending address")
					.font(Typography.body).lineLimit(1)
			}
			Spacer(minLength: 0)
		}
		.composeHeaderRow()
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
			ComposeRecipientField(text: text, title: title, accountID: store.composeAccount(for: draft)) { await store.suggestions($0, for: draft) }
			if title == "To" { ccToggles }
		}
		.composeHeaderRow()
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
