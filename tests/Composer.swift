import AppKit
import Foundation
import SwiftUI
import WebKit
import MailflareCore
@testable import Sentlu

private final class TemporaryCredentials: CredentialStore, @unchecked Sendable {
	private let lock = NSLock()
	private var secrets: [String: String] = [:]
	func load(accountId: String) -> String? { lock.withLock { secrets[accountId] } }
	func save(accountId: String, secret: String) -> Bool { lock.withLock { secrets[accountId] = secret }; return true }
	func delete(accountId: String) { lock.withLock { secrets[accountId] = nil } }
}

@main
struct ComposerSmoke {
	@MainActor static func waitFor(_ description: String, _ predicate: () -> Bool) async throws {
		let deadline = ContinuousClock.now + .seconds(15)
		while !predicate() {
			if ContinuousClock.now >= deadline { throw NSError(domain: "ComposerSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: description]) }
			try await Task.sleep(for: .milliseconds(50))
		}
	}

	@MainActor static func verifySignatureSwitch(_ initial: String) async throws {
		let controller = ComposerController()
		var ready = false
		let host = NSHostingView(rootView: ComposerEditor(initialHTML: initial,
			controller: controller, onChange: { _ in }, onReady: { ready = true }))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
		window.contentView = host
		defer { window.contentView = nil }
		try await waitFor("Signature editor did not load") { ready }
		func webView(in view: NSView) -> WKWebView? {
			if let web = view as? WKWebView { return web }
			return view.subviews.lazy.compactMap { webView(in: $0) }.first
		}
		guard let web = webView(in: host) else { fatalError("Missing composer web view") }
		let hint = "getComputedStyle(document.getElementById('ed'), '::before').content"
		let opening = try await web.evaluateJavaScript("[\(hint), __mf.snapshot().edited]", in: nil, contentWorld: .defaultClient) as? [Any]
		precondition((opening?.first as? String)?.contains("Write your message") == true && opening?.last as? Bool == false)
		_ = try await web.evaluateJavaScript("""
			const editor = document.getElementById('ed');
			editor.focus();
			getSelection().collapse(editor.firstChild, 0);
			document.execCommand('insertText', false, 'Typed before switching');
			""", in: nil, contentWorld: .defaultClient)
		let afterTyping = try await web.evaluateJavaScript(hint, in: nil, contentWorld: .defaultClient) as? String
		precondition(afterTyping == "none" || afterTyping == "normal")
		for value in ["<div data-mailflare-signature=\"1\">Other sender</div>", ""] {
			let html: String? = await withCheckedContinuation { continuation in
				controller.replaceSignature(html: value) { continuation.resume(returning: $0) }
			}
			guard let html else { fatalError("Editor did not apply signature") }
			precondition(html.contains("Typed before switching") && !html.contains("Delegate Mac signature"))
			precondition(html.contains("Other sender") == !value.isEmpty)
			precondition(html.components(separatedBy: "data-mailflare-signature").count == (value.isEmpty ? 1 : 2))
			precondition(!html.contains("Write your message"))
		}
	}

	@MainActor static func main() async throws {
		let environment = ProcessInfo.processInfo.environment
		guard Bundle.main.bundleIdentifier?.hasPrefix("com.sentlu.tests.") == true,
			  let root = environment["SENTLU_DATA_DIR"], let server = environment["SENTLU_DEV_SERVER"],
			  URL(string: server)?.host == "127.0.0.1", let role = environment["SENTLU_TEST_ROLE"] else { fatalError("Local fixture required") }
		UserDefaults.standard.set(false, forKey: "notificationsEnabled")
		_ = NSApplication.shared
		NSApp.setActivationPolicy(.prohibited)
		let store = MailStore(credentials: TemporaryCredentials())
		await store.restore()
		try await waitFor("No sending identity") { store.phase == .ready && !store.identities.isEmpty }
		let subject = "Swift composer round trip"
		let replySubject = "Swift reply round trip"
		switch role {
		case "live":
			for (path, subjects) in [("live-delivery", ["Shared inbox live mail", "Second live message"]),
									 ("offline-delivery", ["Offline catch-up mail"])] {
				var control = URLRequest(url: URL(string: server + "/test/" + path)!)
				// The optional idle regression waits for the real one-minute poll timer to fire.
				control.timeoutInterval = 100
				let (data, response) = try await URLSession.shared.data(for: control)
				guard (response as? HTTPURLResponse)?.statusCode == 204 else {
					throw NSError(domain: "RealtimeFixture", code: 1,
								  userInfo: [NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self)])
				}
				try await waitFor("New messages did not appear automatically: " + subjects.joined(separator: ", ")) {
					Set(subjects).isSubset(of: store.messages.map(\.subject))
				}
			}
			precondition(!store.messages.contains { $0.subject == "Private admin inbox" })
		case "spam":
			store.selectAllAccounts(.allJunk)
			try await waitFor("Expected three unread Spam messages across both inboxes") { store.unreadCount(for: .allJunk) == 3 }
			let folders = store.cleanupFolders
			guard let personal = folders.first(where: { $0.name.contains("delegate@example.com") }),
				  let team = folders.first(where: { $0.name.contains("team@example.com") }) else { fatalError("Missing Spam folders") }
			let inbox = store.inboxAddresses.first { $0.id == "mb-delegate" }!
			precondition(store.unreadCount(accountID: personal.accountID, inbox: inbox, role: "junk") == 2)
			store.openAccountItem(.mailbox(personal.mailboxID), accountID: personal.accountID, inbox: inbox)
			precondition(store.cleanupFolders == [personal])
			store.sidebar = .mailbox(team.mailboxID)
			precondition(store.cleanupFolders.isEmpty, "Cannot empty another inbox’s Spam from this scope")
			store.selectAllAccounts(.allJunk)
			store.unreadOnly = true
			store.prepareFolderCleanup([personal])
			try await waitFor("No single-folder confirmation") { store.cleanupConfirmation != nil }
			precondition(store.cleanupConfirmation?.count == 2 && store.cleanupConfirmation?.batches.count == 1)
			store.cleanupConfirmation = nil // Cancel without moving anything.
			store.prepareFolderCleanup([personal, team])
			try await waitFor("No combined confirmation") { store.cleanupConfirmation != nil }
			let confirmation = store.cleanupConfirmation!
			precondition(confirmation.count == 4 && confirmation.movesToTrash && confirmation.confirmationLabel == "Move to Trash")
			let (_, reply) = try await URLSession.shared.data(from: URL(string: server + "/test/change-spam")!)
			precondition((reply as? HTTPURLResponse)?.statusCode == 204)
			store.confirmFolderCleanup(confirmation)
			try await waitFor("Spam move did not finish") { !store.cleanupBusy }
			precondition(store.banner?.contains("Moved 3 of 4") == true, "Expected a precise partial result: \(store.banner ?? "")")
			store.openTopItem(.allTrash)
			store.prepareFolderCleanup(store.cleanupFolders)
			try await waitFor("No Trash confirmation") { store.cleanupConfirmation != nil }
			let trash = store.cleanupConfirmation!
			precondition(trash.count == 3 && !trash.movesToTrash && trash.explanation.contains("permanently deleted"))
			// Verify the destination on the server before exercising the separate permanent action.
			let (_, checked) = try await URLSession.shared.data(from: URL(string: server + "/test/check-trash")!)
			precondition((checked as? HTTPURLResponse)?.statusCode == 204)
			store.confirmFolderCleanup(trash)
			try await waitFor("Trash did not empty") { !store.cleanupBusy }
		case "undo":
			let titles = ["Undo personal", "Undo shared"]
			try await waitFor("Both fixture inboxes must load") { Set(titles).isSubset(of: store.messages.map(\.subject)) }
			let ids = store.messages.filter { titles.contains($0.subject) }.map(\.id)
			let manager = UndoManager()
			manager.groupsByEvent = false
			store.mailUndoManager = manager
			for step in ["trash", "undo", "redo"] {
				switch step {
				case "trash":
					manager.beginUndoGrouping()
					store.moveToTrash(ids: ids)
					manager.endUndoGrouping()
				case "undo":
					precondition(manager.canUndo)
					manager.undo()
				default:
					precondition(manager.canRedo)
					manager.redo()
				}
				store.sync()
				let (data, response) = try await URLSession.shared.data(from: URL(string: server + "/test/" + step)!)
				guard (response as? HTTPURLResponse)?.statusCode == 204 else {
					throw NSError(domain: "MailUndoFixture", code: 1,
								  userInfo: [NSLocalizedDescriptionKey: step + ": " + String(decoding: data, as: UTF8.self)])
				}
			}
		case "send":
			let account = store.account!
			await store.profiles.refresh(account, force: true)
			precondition(store.profiles.workspaceManagesName(account))
			precondition(store.accountName(account) == "Delegate")
			await store.profiles.save(account, name: "Project alias", signature: store.profiles.signature(account.id))
			precondition(AccountProfiles().name(for: account) == "Delegate", "Retain the Workspace profile offline")
			guard let sender = store.profiles.senders[account.id]?.first(where: { $0.email == "delegate@example.com" }) else { fatalError("Missing Workspace sender") }
			precondition(sender.effective == "Delegate web signature")
			let saved = await store.profiles.saveSignature(account, sender: sender, value: "Delegate Mac signature")
			precondition(saved)
			store.newMessage()
			guard var draft = store.compose else { fatalError("Composer did not open") }
			draft.subject = subject
			precondition(draft.body.contains("Delegate Mac signature"))
			try await verifySignatureSwitch(draft.body)
			draft.body = "<p>Local test message</p>" + draft.body
			draft.to = "support@example.com"
			let file = URL(fileURLWithPath: root).appendingPathComponent("swift-note.txt")
			try Data("Swift composer attachment".utf8).write(to: file)
			draft.attachments = [OutgoingAttachment(filePath: file.path, blobId: nil, name: "swift-note.txt", mimeType: "text/plain", size: UInt64("Swift composer attachment".utf8.count))]
			try store.commit(draft, send: true)
			try await waitFor("No send acknowledgement") { store.toast?.title == "Message sent" && store.toast?.detail == subject }
		case "reply":
			store.sync()
			try await waitFor("No received message in the second account") { store.messages.contains { $0.subject == subject } }
			let received = store.messages.first { $0.subject == subject }!
			precondition(received.hasAttachment)
			let preview = try await store.prepareQuickReplyAll(to: received.id)
			precondition(preview.to.map(\.email) == ["delegate@example.com"] && preview.cc.isEmpty)
			store.reply(to: received.id, all: true)
			try await waitFor("Reply All composer did not open") { store.compose != nil }
			let all = store.compose!
			precondition(all.title == "Reply All" && Addresses.parse(all.to).map(\.email) == ["delegate@example.com"])
			precondition(all.cc.isEmpty && all.bcc.isEmpty && all.identityID?.hasSuffix("~support@example.com") == true)
			store.closeComposer(all.id)
			store.reply(to: received.id, all: false)
			try await waitFor("Reply composer did not open") { store.compose != nil }
			var reply = store.compose!
			precondition(reply.to.contains("delegate@example.com"))
			reply.subject = replySubject
			precondition(reply.identityID?.hasSuffix("~support@example.com") == true && reply.body.contains("Support signature"))
			reply.body = "<p>Reply from the Swift composer</p>" + reply.body
			try store.commit(reply, send: true)
			try await waitFor("No reply acknowledgement") { store.toast?.title == "Message sent" && store.toast?.detail == replySubject }
		case "receive":
			store.sync()
			try await waitFor("No received reply in the original Mac inbox") { store.messages.contains { $0.subject == replySubject } }
			let incoming = store.messages.first { $0.subject == replySubject }!
			let key = store.quickReplyKey(incoming.id)
			var queued = false
			store.sendQuickReply(to: incoming.id, content: .init(html: "<p>Quick acknowledgement</p>"), onQueued: { queued = true },
								 onFailure: { fatalError("Quick reply failed") })
			try await waitFor("Quick reply did not reach Outbox") { queued }
			precondition(store.sentReplies[key, default: []].isEmpty)
			let gate = URL(string: server + "/test/release-quick-receipt")!
			_ = try await URLSession.shared.data(from: gate)
			try await waitFor("Quick reply did not receive its own receipt") { store.sentReplies[key]?.count == 1 }
		case "quick-modes":
			store.sync()
			try await waitFor("No group message") { store.messages.contains { $0.subject == "Quick reply modes" } }
			let incoming = store.messages.first { $0.subject == "Quick reply modes" }!
			let source = store.qualifiedID(incoming.id)
			let key = store.quickReplyKey(source)
			let file = URL(fileURLWithPath: root).appendingPathComponent("quick.txt")
			let data = Data("quick attachment".utf8)
			try data.write(to: file)
			let attachment = OutgoingAttachment(filePath: file.path, blobId: nil, name: file.lastPathComponent, mimeType: "text/plain", size: UInt64(data.count))
			store.select(incoming.id)
			let preview = try await store.prepareQuickReplyAll(to: source)
			precondition(preview.to.map(\.email) == ["admin@example.com"])
			precondition(preview.cc.map(\.email) == ["team@example.com"])
			var rejected = false
			store.sendQuickReply(to: store.qualifiedID("another-message"), content: .init(html: "Mismatch", replyAll: true),
								 preview: preview, onQueued: { fatalError("Queued with another message's recipients") }, onFailure: { rejected = true })
			try await waitFor("Mismatched preview was not rejected") { rejected }
			for all in [false, true] {
				let draft = QuickReplies.Draft(html: all ? "<p>Whole group</p>" : "<p>Sender only</p>", replyAll: all)
				store.keepQuickReply(draft, source: source)
				store.sendQuickReply(to: source, content: draft, preview: preview, attachments: [attachment], onQueued: {}, onFailure: { fatalError("Quick reply failed") })
				try await waitFor("Group reply delivery receipt") { store.sentReplies[key]?.last?.html == draft.html }
				let sent = store.sentReplies[key]!.last!
				precondition(sent.to.contains("admin@example.com"))
				precondition(all ? sent.cc.contains("team@example.com") : sent.cc.isEmpty)
				if all {
					precondition(sent.to == preview.to.map(\.formatted).joined(separator: ", "))
					precondition(sent.cc == preview.cc.map(\.formatted).joined(separator: ", "))
				}
				precondition(store.quickReplies.draft(for: key) == nil)
			}
		default: fatalError("Unknown test role")
		}
		print("Swift composer verified " + role)
	}
}
