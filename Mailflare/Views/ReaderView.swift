import SwiftUI
import WebKit
import MailflareCore

struct ReaderView: View {
	@Environment(MailStore.self) private var store
	@State private var pages = ReaderPageCache()

	var body: some View {
		content.onChange(of: store.availableAccounts.map(\.id)) { _, accounts in
			pages.keep(accounts: Set(accounts))
		}
	}

	@ViewBuilder private var content: some View {
		if store.multiSelection.count > 1 {
			EmptyStateView(icon: .inbox, title: "\(store.multiSelection.count) Messages Selected", message: "Right-click to archive, flag or delete them together.")
				.background(AppTheme.mailBackground)
		} else if let message = store.selectedMessage {
			let source = store.qualifiedID(message.id)
			let thread = store.readerConversation(for: message)
			// Keep the scroll view and its rows mounted while selecting another member.
			let anchor = thread.first.map { store.qualifiedID($0.summary.id) } ?? source
			MessageDetail(message: message, source: source, thread: thread, pages: pages).id(anchor)
		} else {
			EmptyStateView(icon: .inbox, title: "No Message Selected")
				.background(AppTheme.mailBackground)
		}
	}
}

private struct MessageDetail: View {
	@Environment(MailStore.self) private var store
	@Environment(\.scenePhase) private var scenePhase
	let message: MessageSummary
	let source: String
	let thread: [ConversationMember]
	let pages: ReaderPageCache
	@Environment(\.colorScheme) private var colorScheme
	@AppStorage(MessageAppearance.adaptKey) private var adaptByDefault = MessageAppearance.defaultAdaptation
	@State private var foldedID: String?
	@State private var replyAttachments: [String: [OutgoingAttachment]] = [:]
	@State private var dropErrors: [String: String] = [:]
	@State private var isDropTarget = false

	private var imapBrandKey: IMAPSenderBrands.Key? {
		guard store.detail?.summary.id == message.id else { return nil }
		return store.imapBrandKey(for: message, role: store.role(of: message))
	}

	var body: some View {
		let html = colorScheme == .dark ? store.detail?.html : nil
		let brands = store.imapSenderBrands
		let displayedKey = scenePhase == .active ? imapBrandKey : nil
		let lookupKey = brands.online ? displayedKey : nil
		let deadline = displayedKey.flatMap { brands.nextDisplayDeadline(for: [$0]) }
		return VStack(spacing: 0) {
			if thread.count > 1 {
				HStack(spacing: 8) {
					Text(thread.conversationSubject.isEmpty ? "(No Subject)" : thread.conversationSubject)
						.font(Typography.bodySemibold).lineLimit(1)
					Spacer()
					Text("\(thread.count) messages").font(Typography.meta).foregroundStyle(.secondary)
				}
				.padding(.horizontal, 20).frame(height: PaneHeader.height)
			} else { ReaderMessageHeader(message: message, expanded: true) }
			Rectangle().fill(AppTheme.cardStroke).frame(height: 1)
			content
			if let attachments = store.detail?.attachments, !attachments.isEmpty {
				Divider().overlay(AppTheme.cardStroke)
				ReceivedAttachmentsView(attachments: attachments, source: source).id(source)
			}
			if store.role(of: message) != "drafts" {
				Rectangle().fill(AppTheme.cardStroke).frame(height: 1)
				QuickReplyBox(message: message, source: source, attachments: Binding(get: { replyAttachments[source] ?? [] }, set: { replyAttachments[source] = $0 }), error: $dropErrors[source])
					.id(source)
			}
		}
		.background(AppTheme.mailBackground)
		.overlay { if isDropTarget && store.role(of: message) != "drafts" { Rectangle().stroke(Color.accentColor, lineWidth: 2).allowsHitTesting(false) } }
		.attachmentDrop(enabled: store.role(of: message) != "drafts", isTargeted: $isDropTarget) { urls in
			let result = AttachmentFiles.make(from: urls, existing: replyAttachments[source] ?? [])
			replyAttachments[source, default: []] += result.attachments
			dropErrors[source] = result.error
		}
		.task(id: html) { await store.readerPalette.prepare(html) }
		.task(id: source) { store.loadSavedSummary(for: message.id) }
		.onChange(of: source) { foldedID = nil }
		.task(id: lookupKey, priority: .utility) {
			if let lookupKey { await store.verifyOpenedIMAPBrand(lookupKey) }
		}
		.task(id: deadline, priority: .utility) { if let deadline { await brands.maintainDisplay(deadline) } }
		.onChange(of: adaptByDefault) { _, _ in store.refreshAdaptColors() }
	}

	private var content: some View {
		ScrollViewReader { scroller in
			ScrollView {
				LazyVStack(alignment: .leading, spacing: 0) {
					if thread.count > 1 {
						ForEach(thread, id: \.summary.id) { item in
							let row = item.summary
							let expanded = row.id == message.id && foldedID != row.id
							ConversationRow(message: row, expanded: expanded, parent: expanded ? replyParent : nil,
											pages: pages, showsDivider: row.id != thread.last?.summary.id) {
								setExpanded(!expanded, for: row, in: scroller)
							} openParent: { parent in
								setExpanded(true, for: parent, in: scroller, anchor: .top)
							}
							.id(row.id)
						}
					} else { ReaderMessageBody(message: message, source: source, pages: pages) }
					ForEach(thread.count > 1 ? [] : (store.sentReplies[store.quickReplyKey(source)] ?? [])) { reply in
						SentReplyView(reply: reply) {
							// Follow the reply to the bottom when WebKit measures its text.
							withAnimation(.snappy(duration: 0.3)) { scroller.scrollTo("end", anchor: .bottom) }
						}
						.transition(.move(edge: .bottom).combined(with: .opacity))
					}
					Color.clear.frame(height: 1).id("end")
				}
				.frame(maxWidth: .infinity, alignment: .leading)
			}
			.onAppear {
				if thread.count > 5 { scroller.scrollTo(message.id, anchor: .top) }
			}
			.onChange(of: store.sentReplies[store.quickReplyKey(source)]?.count ?? 0) { _, _ in
				guard thread.count < 2 else { return }
				DispatchQueue.main.async { withAnimation(.snappy(duration: 0.35)) { scroller.scrollTo("end", anchor: .bottom) } }
			}
		}
	}

	private func setExpanded(_ expanded: Bool, for row: MessageSummary, in scroller: ScrollViewProxy, anchor: UnitPoint? = nil) {
		var transaction = Transaction(animation: nil)
		transaction.disablesAnimations = true
		withTransaction(transaction) {
			foldedID = expanded ? nil : row.id
			if expanded {
				store.select(row.id, notification: row)
				scroller.scrollTo(ConversationRow.HeaderID(message: row.id), anchor: anchor)
			}
		}
	}

	private var replyParent: MessageSummary? {
		guard let reference = store.detail?.references.last else { return nil }
		let id = reference.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
		let matches = thread.filter { $0.rfcId == id && $0.summary.id != message.id }
		return matches.count == 1 ? matches[0].summary : nil
	}

}

private struct ConversationRow: View {
	struct HeaderID: Hashable { let message: String }

	@Environment(MailStore.self) private var store
	let message: MessageSummary
	let expanded: Bool
	let parent: MessageSummary?
	let pages: ReaderPageCache
	let showsDivider: Bool
	let toggle: () -> Void
	let openParent: (MessageSummary) -> Void

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			ReaderMessageHeader(message: message, expanded: expanded, toggle: toggle, replyParent: parent.map { parent in
				.init(message: parent, open: { openParent(parent) })
			})
				.id(HeaderID(message: message.id))
			if expanded {
				let showsActions = store.role(of: message) != "drafts"
				if showsActions {
					MessageActionBar(message: message)
						.frame(maxWidth: .infinity, alignment: .trailing)
						.padding(.horizontal, 20)
				}
				ReaderMessageBody(message: message, source: store.qualifiedID(message.id), pages: pages, belowActionBar: showsActions)
			}
			if showsDivider {
				Divider().overlay(AppTheme.cardStroke)
			}
		}
	}
}

private struct MessageActionBar: View {
	@Environment(MailStore.self) private var store
	let message: MessageSummary
	private let controlHeight: CGFloat = 24

	var body: some View {
		HStack(spacing: 2) {
			action("Reply", icon: .reply) { store.reply(to: message.id, all: false) }
			action("Reply All", icon: .replyAll) { store.reply(to: message.id, all: true) }
			action("Forward", icon: .forward) { store.forward(message.id) }
			Divider().frame(height: 12)
			Menu {
				Button(message.flagged ? "Remove Flag" : "Flag") { store.toggleFlag(message.id) }
				Button(message.seen ? "Mark as Unread" : "Mark as Read") { store.toggleRead(ids: [message.id]) }
			} label: {
				Label("More", systemImage: "ellipsis").labelStyle(.iconOnly)
					.frame(width: 26, height: controlHeight).contentShape(Rectangle())
			}
			.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("More")
			.padding(.trailing, 5.5)
		}
		.font(Typography.meta).foregroundStyle(.secondary)
		.padding(.horizontal, 3)
		.background(AppTheme.composerContextFill, in: Capsule())
		.overlay { Capsule().strokeBorder(AppTheme.composerStroke).allowsHitTesting(false) }
	}

	private func action(_ title: LocalizedStringKey, icon: AppIcon, perform: @escaping () -> Void) -> some View {
		Button(action: perform) {
			HStack(spacing: 5) {
				HIcon(icon, size: 14).accessibilityHidden(true)
				Text(title).lineLimit(1)
			}
			.padding(.horizontal, 8).frame(height: controlHeight).contentShape(Rectangle())
		}
		.buttonStyle(.light)
	}
}

private struct ReaderMessageBody: View {
	@Environment(MailStore.self) private var store
	@Environment(\.colorScheme) private var colorScheme
	let message: MessageSummary
	let source: String
	let pages: ReaderPageCache
	var belowActionBar = false
	@AppStorage(ReadingSettings.loadRemoteContentKey) private var loadRemoteContent = false
	@State private var loadRemoteOnce = false
	private var summary: String? { store.summaries[store.quickReplyKey(source)] }
	private var isJunk: Bool { store.role(of: message) == "junk" }
	private var allowsRemote: Bool { (loadRemoteContent && !isJunk) || loadRemoteOnce }

	@ViewBuilder var body: some View {
		if summary != nil || store.summaryError != nil {
			VStack(alignment: .leading, spacing: 12) {
				if let summary { summaryCard(summary) }
				if let error = store.summaryError { Text(error).font(Typography.meta).foregroundStyle(.orange) }
			}
			.padding(.horizontal, 20).padding(.vertical, 8)
		}
		if let error = store.detailLoadError, store.selectedID == message.id {
			HStack(spacing: 10) {
				Text(error).font(Typography.notice).foregroundStyle(.secondary)
				Spacer()
				Button("Retry") { store.retrySelectedDetail() }.buttonStyle(.pill)
			}
			.noticeSurface(radius: 12)
			.padding(.horizontal, 20).padding(.vertical, 8)
		} else {
			messageContent
		}
	}

	@ViewBuilder private var messageContent: some View {
		let detail = store.detail.flatMap { $0.summary.id == message.id ? $0 : nil }
		if detail?.hasRemoteContent == true && !allowsRemote { remoteContentNotice }
		let page = detail.flatMap { detail -> ReaderPage? in
			guard let choice = colorScheme == .dark ? store.readerPalette.choice(for: detail.html) : false else { return nil }
			let document = MessageWebView.Document(mode: .reading(choice, in: colorScheme, adapt: store.adaptColors),
												  allowsRemote: allowsRemote, foldsQuotes: true, html: detail.html, belowActionBar: belowActionBar)
			return pages.page(for: source, document: document, scheme: colorScheme)
		}
		let height = page?.height ?? 0
		let previousHeight = pages.previousHeight(for: source)
		ZStack(alignment: .topLeading) {
			if let page {
				MessageWebView(page: page)
					.id(ObjectIdentifier(page))
			}
			if height == 0 && previousHeight == nil {
				DelayedReaderPlaceholder { bodySkeleton }
			}
		}
		.frame(height: height > 0 ? height : previousHeight ?? 113)
		.clipped()
	}

	/// Stands in for the message while its body loads: four lines of text.
	private var bodySkeleton: some View {
		VStack(alignment: .leading, spacing: 9) {
			ForEach(Array([1.0, 0.96, 0.9, 0.55].enumerated()), id: \.offset) { _, fraction in
				GeometryReader { proxy in SkeletonBar(width: proxy.size.width * fraction, height: 13) }.frame(height: 13)
			}
		}
		.padding(.horizontal, 20).padding(.top, belowActionBar ? 6 : 14).padding(.bottom, 20)
		.accessibilityLabel("Loading message")
	}

	private var remoteContentNotice: some View {
		HStack(spacing: 10) {
			Text(isJunk ? "Remote content is blocked in Junk." : "Remote content is blocked.")
				.font(Typography.notice).foregroundStyle(.secondary)
			Spacer(minLength: 8)
			Button("Load Remote Content") { loadRemoteOnce = true }.buttonStyle(.pill)
		}
		.noticeSurface(radius: 12)
		.padding(.horizontal, 20).padding(.vertical, 4)
	}

	/// The saved AI summary, in a bordered container above the content.
	private func summaryCard(_ text: String) -> some View {
		VStack(alignment: .leading, spacing: 6) {
			HStack(spacing: 6) {
				HIcon(.aiContent, size: 13)
				Text("Summary").font(Typography.meta.weight(.medium))
			}
			.foregroundStyle(.secondary)
			Text(text).font(Typography.body).textSelection(.enabled)
				.frame(maxWidth: .infinity, alignment: .leading)
		}
		.padding(12)
		.background(AppTheme.composerContextFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppTheme.outline, lineWidth: 1))
	}

}

struct ReaderMessageHeader: View {
	struct ReplyParent {
		let message: MessageSummary
		let open: () -> Void
	}

	@Environment(MailStore.self) private var store
	let message: MessageSummary
	let expanded: Bool
	var toggle: (() -> Void)?
	var replyParent: ReplyParent?
	@State private var editingContact = false
	@State private var isHovering = false

	var body: some View {
		let role = store.role(of: message)
		let date = MailDate.full(message.date)
		HStack(spacing: 10) {
			Button { editingContact = true } label: {
				SenderAvatar(email: message.fromEmail, name: message.senderDisplay, size: 36, usesProjectLogo: true,
							 brandLookup: store.messageBrandLookup(for: message, role: role),
							 imapBrandImage: store.cachedIMAPBrand(for: message, role: role))
			}
			.buttonStyle(.plain).help("Edit contact")
			.popover(isPresented: $editingContact, arrowEdge: .bottom) { ContactEditor(contact: message.sender) }
			VStack(alignment: .leading, spacing: 3) {
				if toggle == nil {
					Button { editingContact = true } label: { senderLine }.buttonStyle(.plain)
				} else {
					senderLine.allowsHitTesting(false)
				}
				if expanded {
					ReaderRecipients(message: message, replyParent: replyParent)
				} else {
					Text(verbatim: PreviewText.forMessageList(message.preview, attachmentName: message.attachmentName))
						.font(Typography.notice).foregroundStyle(.secondary).lineLimit(1)
				}
			}
			.frame(maxWidth: .infinity, alignment: .leading)

			HStack(spacing: 6) {
				if expanded {
					if role == "drafts" {
						Button("Edit Draft") { store.editDraft(message.id) }.buttonStyle(.pill)
					}
					if message.hasAttachment { HIcon(.attachment, size: 13).foregroundStyle(.secondary) }
					if message.flagged { HIcon(.flagged, size: 13).foregroundStyle(.orange) }
				}
				Text(verbatim: date).font(Typography.meta).foregroundStyle(.secondary)
					.lineLimit(1).fixedSize().allowsHitTesting(false)
			}
		}
		.allowsHitTesting(expanded)
		.accessibilityHidden(!expanded)
		.padding(.horizontal, 20).frame(height: PaneHeader.height)
		.background {
			if let toggle {
				Button(action: toggle) {
					Rectangle().fill(isHovering && !expanded ? AppTheme.rowHighlight.opacity(0.5) : .clear)
						.contentShape(Rectangle())
				}
				.buttonStyle(.plain)
				.onHover { isHovering = $0 }
				.help(expanded ? "Collapse message" : "Expand message")
				.accessibilityLabel(expanded ? "Collapse message" : "Expand message")
				.accessibilityValue("\(message.senderDisplay), \(date), \(PreviewText.plain(message.preview))")
			}
		}
		.animation(nil, value: expanded)
	}

	private var senderLine: some View {
		let name = store.contacts.name(for: message.fromEmail) ?? message.senderDisplay
		let address = message.fromEmail
		let named = !name.isEmpty && name.lowercased() != address.lowercased()
		return (Text(named ? name : address).font(Typography.bodySemibold)
			+ Text(expanded && named ? "  \(address)" : "").font(Typography.notice).foregroundStyle(.secondary))
			.lineLimit(1).truncationMode(.tail)
	}
}

/// Removing the pending placeholder cancels its timer, including when the reader switches messages.
struct DelayedReaderPlaceholder<Content: View>: View {
	@ViewBuilder let content: () -> Content
	@State private var visible = false

	var body: some View {
		Color.clear.overlay(alignment: .topLeading) {
			if visible { content() }
		}
		.allowsHitTesting(false)
		.task {
			do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
			visible = true
		}
	}
}

private struct ReaderRecipients: View {
	@Environment(MailStore.self) private var store
	let message: MessageSummary
	let replyParent: ReaderMessageHeader.ReplyParent?
	@State private var showDetails = false

	var body: some View {
		if let detail = store.detail, detail.summary.id == message.id {
			recipientSummary(to: detail.to, cc: detail.cc)
		} else {
			DelayedReaderPlaceholder { SkeletonBar(width: 180, height: 10) }
				.frame(width: 180, height: 10).padding(.vertical, 3)
		}
	}

	private func recipientSummary(to: [EmailAddress], cc: [EmailAddress]) -> some View {
		let lines = [to.isEmpty && !cc.isEmpty ? nil : recipientLine("To", to),
					 cc.isEmpty ? nil : recipientLine("Cc", cc)].compactMap { $0 }.joined(separator: "   ")
		return HStack(spacing: 6) {
			Text(verbatim: lines).font(Typography.notice).foregroundStyle(.secondary)
				.lineLimit(1).truncationMode(.tail).textSelection(.enabled)
			Button("Details") { showDetails = true }
				.buttonStyle(.light).font(Typography.notice).foregroundStyle(Color.accentColor).fixedSize()
				.popover(isPresented: $showDetails, arrowEdge: .bottom) { messageDetails(to: to, cc: cc) }
		}
	}

	private func messageDetails(to: [EmailAddress], cc: [EmailAddress]) -> some View {
		let fields = VStack(alignment: .leading, spacing: 6) {
			Text("From: \(message.sender.formatted)")
			Text(recipientLine("To", to))
			if !cc.isEmpty { Text(recipientLine("Cc", cc)) }
			Text("Date: \(message.date.formatted(date: .complete, time: .shortened))")
			if let replyParent {
				Button {
					showDetails = false
					replyParent.open()
				} label: {
					Label("In reply to \(replyParent.message.senderDisplay) · \(MailDate.list(replyParent.message.date))", systemImage: "arrowshape.turn.up.left")
				}
				.buttonStyle(.link)
			}
		}
		.font(Typography.notice)
		.textSelection(.enabled)
		.frame(maxWidth: .infinity, alignment: .leading)
		.fixedSize(horizontal: false, vertical: true)

		return ViewThatFits(in: .vertical) {
			fields
			ScrollView { fields }
		}
		.frame(width: 320)
		.frame(maxHeight: 260)
		.padding(14)
	}

	/// "To: Name <address>, …" or "Cc: …", every recipient with its address.
	private func recipientLine(_ label: String, _ people: [EmailAddress]) -> String {
		"\(label): " + people.map(\.formatted).joined(separator: ", ")
	}
}

/// A reply sent from the reply box, shown after the message with the same parts: who it is from, who
/// it went to, when, and the text.
private struct SentReplyView: View {
	@Environment(MailStore.self) private var store
	let reply: MailStore.SentReply
	/// Called when the text's height is known or changes.
	var onSized: () -> Void = {}
	@State private var height: CGFloat = 0

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			Divider().overlay(AppTheme.cardStroke)
			HStack(alignment: .top, spacing: 10) {
				ProfileAvatar(
					key: AvatarCache.key(account: reply.accountID),
					name: store.accountList.first { $0.id == reply.accountID }.map(store.accountName) ?? "Me", size: 36)
				VStack(alignment: .leading, spacing: 3) {
					HStack(alignment: .firstTextBaseline, spacing: 6) {
						Text("You").font(Typography.bodySemibold)
						Spacer(minLength: 8)
						Text(MailDate.full(reply.date)).font(Typography.meta).foregroundStyle(.secondary).lineLimit(1).fixedSize()
					}
					Text("To: \(reply.to)").font(Typography.notice).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
					if !reply.cc.isEmpty {
						Text("Cc: \(reply.cc)").font(Typography.notice).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
					}
				}
			}
			.padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 8)
			MessageWebView(html: reply.html, mode: .asIs, contentHeight: $height)
				.frame(height: max(height, 40))
		}
		.onChange(of: height) { _, _ in onSized() }
	}
}

/// A web view that never scrolls on its own: scroll gestures go to the scroll view around it, and
/// it reports its content's height so it can be sized to show all of it.
private final class PassthroughWebView: WKWebView {
	override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }
	/// The reader takes no drops itself; leaving them to the page would swallow dropped files.
	override func registerForDraggedTypes(_ newTypes: [NSPasteboard.PasteboardType]) {}
}

/// Keep recently displayed documents with their actual WebKit layout, scoped to this reader window.
@MainActor private final class ReaderPageCache {
	private var recent: [ReaderPage] = []
	// Keep just a height after releasing a web view. Returning to older mail can start
	// drawing its local HTML immediately without going back to the first-open skeleton.
	private var releasedHeights: [String: CGFloat] = [:]

	func previousHeight(for source: String) -> CGFloat? {
		releasedHeights[source]
	}

	private func release(at index: Int) {
		let page = recent.remove(at: index)
		if page.height > 0 { releasedHeights[page.source] = page.height }
	}

	func page(for source: String, document: MessageWebView.Document, scheme: ColorScheme) -> ReaderPage {
		if let index = recent.firstIndex(where: { $0.source == source }) {
			let page = recent[index]
			if page.document == document && page.scheme == scheme {
				if index != recent.count - 1 { recent.append(recent.remove(at: index)) }
				return page
			}
			release(at: index)
		}
		let page = ReaderPage(source: source, document: document, scheme: scheme)
		if recent.count == 6 { release(at: 0) }
		recent.append(page)
		return page
	}

	func keep(accounts: Set<String>) {
		func isAvailable(_ source: String) -> Bool {
			ViewMessageID.split(source).account.map(accounts.contains) ?? false
		}
		recent.removeAll { !isAvailable($0.source) }
		releasedHeights = releasedHeights.filter { isAvailable($0.key) }
	}
}

@MainActor @Observable fileprivate final class ReaderPage {
	let source: String
	let document: MessageWebView.Document
	let scheme: ColorScheme
	let coordinator = MessageWebView.Coordinator()
	let webView: WKWebView
	private(set) var height: CGFloat = 0

	init(source: String, document: MessageWebView.Document, scheme: ColorScheme) {
		self.source = source
		self.document = document
		self.scheme = scheme
		webView = MessageWebView.makeWebView(coordinator)
		coordinator.onHeight = { [weak self] height in
			guard let self, abs(self.height - height) > 0.5 else { return }
			self.height = height
		}
	}
}

/// Renders mail HTML with JavaScript off. Remote images, styles and fonts load only when
/// `allowsRemote` is set; otherwise a CSP blocks every remote load. (The height is read
/// with a script the app runs itself; that is not the page's JavaScript, which stays off.)
struct MessageWebView: NSViewRepresentable {
	/// `asIs` follows the app theme (light mode, or mail with its own dark styles); `adapted` runs
	/// `MessageAppearance`'s re-coloring; `original` shows the sender's light design on a white page.
	enum Mode {
		case asIs, adapted, original

		static func reading(_ requiresChoice: Bool, in scheme: ColorScheme, adapt: Bool) -> Self {
			guard scheme == .dark, requiresChoice else { return .asIs }
			return adapt ? .adapted : .original
		}
	}

	@Environment(\.colorScheme) private var colorScheme

	private let document: Document
	private let page: ReaderPage?
	private let contentHeight: Binding<CGFloat>?

	init(html: String, mode: Mode, allowsRemote: Bool = false, foldsQuotes: Bool = false, contentHeight: Binding<CGFloat>) {
		document = Document(mode: mode, allowsRemote: allowsRemote, foldsQuotes: foldsQuotes, html: html)
		self.contentHeight = contentHeight
		page = nil
	}

	fileprivate init(page: ReaderPage) {
		document = page.document
		self.page = page
		contentHeight = nil
	}

	// Measure the initial text layout before the navigation finishes loading remote images.
	private static let bodyReadyScript = WKUserScript(
		source: "window.webkit.messageHandlers.bodyReady.postMessage(null);",
		injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient)

	func makeNSView(context: Context) -> WKWebView {
		page?.webView ?? Self.makeWebView(context.coordinator)
	}

	fileprivate static func makeWebView(_ coordinator: Coordinator) -> WKWebView {
		let config = WKWebViewConfiguration()
		config.defaultWebpagePreferences.allowsContentJavaScript = false
		config.userContentController.addUserScript(MessageAppearance.userScript)
		config.userContentController.addUserScript(ReaderQuotes.script)
		config.userContentController.addUserScript(Self.bodyReadyScript)
		config.userContentController.add(coordinator, contentWorld: .defaultClient, name: "bodyReady")
		let view = PassthroughWebView(frame: .zero, configuration: config)
		view.navigationDelegate = coordinator
		view.unregisterDraggedTypes()
		view.setValue(false, forKey: "drawsBackground")
		view.postsFrameChangedNotifications = true
		coordinator.observe(view)
		return view
	}

	func updateNSView(_ view: WKWebView, context: Context) {
		// Dark Glass uses a light reader inside a dark window.
		let appearance: NSAppearance.Name = colorScheme == .dark ? .darkAqua : .aqua
		if view.appearance?.name != appearance { view.appearance = NSAppearance(named: appearance) }
		if let height = contentHeight {
			context.coordinator.onHeight = { h in if abs(height.wrappedValue - h) > 0.5 { height.wrappedValue = h } }
		}
		guard context.coordinator.loaded != document else { return }
		context.coordinator.load(document, in: view)
	}

	func makeCoordinator() -> Coordinator { page?.coordinator ?? Coordinator() }

	struct Document: Equatable {
		let mode: Mode
		let allowsRemote: Bool
		let foldsQuotes: Bool
		let html: String
		var belowActionBar = false

		var markup: String {
			let csp = allowsRemote
				? "default-src 'none'; img-src data: cid: http: https:; style-src 'unsafe-inline' http: https:; font-src data: http: https:; media-src http: https:"
				: "default-src 'none'; img-src data:; style-src 'unsafe-inline'; font-src data:"
			// Adapted pages stay hidden until the script has re-colored them, so they never flash light.
			let adapt = mode == .adapted ? #" data-adapt="1" style="visibility:hidden""# : ""
			let htmlTag = "<html data-fold-quotes='\(foldsQuotes ? 1 : 0)'\(adapt)>"
			let scheme = mode == .original ? "light" : "light dark"
			let paper = mode == .original ? "html{background:#fff}" : ""
			return """
			<!doctype html>\(htmlTag)<head><meta charset="utf-8">
			<meta http-equiv="Content-Security-Policy" content="\(csp)">
			<meta name="color-scheme" content="\(scheme)">
			<style>html,body{margin:0;padding:0;overflow-x:hidden}\(paper)
			#c{font:14px -apple-system,system-ui;padding:\(belowActionBar ? 6 : 16)px 20px 16px;word-wrap:break-word;overflow-wrap:anywhere}
			img{max-width:100%;height:auto}pre{font-family:inherit;white-space:pre-wrap}
			details.sentlu-reader-quote>summary{cursor:pointer;width:fit-content;font:12px -apple-system,system-ui;color:inherit;opacity:.72;padding:4px 0}
			details.sentlu-reader-quote[open]>summary{margin-bottom:8px}</style></head><body><div id="c">\(html)</div></body></html>
			"""
		}
	}

	final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
		var loaded: Document?
		private var measuring = false
		private var measureAgain = false
		var onHeight: (CGFloat) -> Void = { _ in }
		private var lastWidth: CGFloat = 0
		private var observer: NSObjectProtocol?

		func load(_ document: Document, in view: WKWebView) {
			loaded = document
			view.loadHTMLString(document.markup, baseURL: nil)
		}

		func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
			let document = loaded
			loaded = nil
			onHeight(0)
			if webView.window != nil, let document { load(document, in: webView) }
		}

		/// A new width reflows the text, so the height is read again.
		func observe(_ view: WKWebView) {
			observer = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) { [weak self, weak view] _ in
				guard let self, let view, abs(view.frame.width - self.lastWidth) > 0.5 else { return }
				self.lastWidth = view.frame.width
				self.measure(view)
			}
		}

		deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

		func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
			guard message.frameInfo.isMainFrame, let view = message.webView else { return }
			measure(view)
		}

		/// Re-coloring has run by now; the page is shown even if it failed, then measured.
		func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
			webView.evaluateJavaScript("document.documentElement.style.removeProperty('visibility')", in: nil, in: .defaultClient) { _ in }
			measure(webView)
		}

		/// Mail with fixed-width layouts (tables, wide images) is zoomed down to the view's width
		/// instead of scrolling sideways; narrower content stays full size. Returns the wrapper's
		/// own height, which does not stretch to the view's, so it can shrink again.
		private static let fitScript = """
		(function(){
		var c=document.getElementById('c'),w=document.documentElement.clientWidth;
		if(!c||w<=1)return 0;
		c.style.zoom='';
		var s=c.scrollWidth;
		if(s>w+1){c.style.zoom=String(w/s);}
		return c.getBoundingClientRect().height;
		})()
		"""

		func measure(_ view: WKWebView) {
			// Bound live-resize work to one WebKit request and one trailing measurement.
			if measuring { measureAgain = true; return }
			let width = view.bounds.width
			guard let document = loaded, width > 1 else { return }
			measuring = true
			view.evaluateJavaScript(Self.fitScript) { [weak self, weak view] result, _ in
				guard let self, let view else { return }
				self.measuring = false
				if self.loaded == document, view.window != nil, abs(view.bounds.width - width) < 0.5,
				   let height = (result as? NSNumber)?.doubleValue, height > 0 {
					self.onHeight(CGFloat(height.rounded(.up)))
				}
				if self.measureAgain {
					self.measureAgain = false
					self.measure(view)
				}
			}
		}

		func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
			if action.navigationType == .linkActivated, let url = action.request.url, ["http", "https", "mailto"].contains(url.scheme ?? "") {
				NSWorkspace.shared.open(url)
				return .cancel
			}
			return action.navigationType == .other ? .allow : .cancel
		}
	}
}


/// Starts WebKit's content process before the first message is opened, so that message does not pay
/// for it. A web view loads an empty page and is let go a few seconds later.
@MainActor
enum WebViewWarmup {
	private static var view: WKWebView?

	static func run() {
		guard view == nil else { return }
		let config = WKWebViewConfiguration()
		config.defaultWebpagePreferences.allowsContentJavaScript = false
		let warm = WKWebView(frame: .zero, configuration: config)
		warm.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: nil)
		view = warm
		Task {
			try? await Task.sleep(for: .seconds(5))
			view = nil
		}
	}
}
