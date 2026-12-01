import AppKit
import Foundation
import SQLite3
import MailflareCore
@testable import Sentlu

private final class NoCredentials: CredentialStore, @unchecked Sendable {
	func load(accountId: String) -> String? { nil }
	func save(accountId: String, secret: String) -> Bool { false }
	func delete(accountId: String) {}
}

@main
enum MailStateTests {
	@MainActor static func main() async throws {
		var requests = [(Int, Int)]()
		let result = MailPaging.scan(stored: 2413, retain: 2, read: { offset, size in
			requests.append((Int(offset), Int(size)))
			return Array(Int(offset)..<Int(offset + size))
		}, matches: { $0 >= 1300 && $0.isMultiple(of: 100) })
		precondition(result.rows == [1300, 1400] && result.count == 12)
		precondition(requests.map(\.0) == [0, 500, 1000, 1500, 2000] && requests.allSatisfy { $0.1 <= 500 })
		let continuation = MailPaging.scan(stored: 721, retain: 221, from: 500, read: { offset, size in
			Array(Int(offset)..<Int(offset + size))
		}, matches: { _ in true })
		precondition(continuation.rows == Array(500..<721))
		let empty = MailPaging.scan(stored: 1001, retain: 10, read: { _, _ in [Int]() }, matches: { _ in true })
		precondition(empty.count == 0)

		let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		defer { try? FileManager.default.removeItem(at: directory) }
		let shelf = DraftShelf(directory: directory)
		var first = ComposeDraft(), second = ComposeDraft(), other = ComposeDraft()
		first.subject = "Ticket"; first.accountID = "A"; first.body = "<p>Keep this.</p>"
		first.attachments = [OutgoingAttachment(filePath: nil, blobId: "existing", name: "x.txt", mimeType: "text/plain", size: 7)]
		second.subject = first.subject; second.accountID = "A"
		other.subject = first.subject; other.accountID = "B"
		try shelf.save(first, owner: "A"); try shelf.save(second, owner: "A"); try shelf.save(other, owner: "B")
		first.body = "<p>Edited.</p>"; try shelf.save(first, owner: "A")
		let reopened = DraftShelf(directory: directory)
		try reopened.load("A"); try reopened.load("B")
		precondition(reopened.list("A") == [first, second] && reopened.list("B") == [other])
		try reopened.remove(first.id, owner: "A")
		precondition(reopened.list("A") == [second])
		try reopened.forget("A")
		let afterRemoval = DraftShelf(directory: directory)
		try afterRemoval.load("A"); try afterRemoval.load("B")
		precondition(afterRemoval.list("A").isEmpty && afterRemoval.list("B") == [other])

		let replies = QuickReplies(file: directory.appendingPathComponent("quick.json"))
		let keyA = QuickReplies.key(account: "A", message: "42")
		let keyB = QuickReplies.key(account: "B", message: "42")
		replies.set("reply A", for: keyA); replies.set("reply B", for: keyB); replies.forget(account: "A")
		let reopenedReplies = QuickReplies(file: directory.appendingPathComponent("quick.json"))
		precondition(reopenedReplies.reply(for: keyA).isEmpty && reopenedReplies.reply(for: keyB) == "reply B")

		let origin = MailOrigin.server("mail.example.test")!
		precondition(MailOrigin.same(origin, URL(string: "https://MAIL.example.test:443/api")!))
		precondition(!MailOrigin.same(origin, URL(string: "https://mail.example.test:8443/api")!))
		precondition(!MailOrigin.same(origin, URL(string: "https://elsewhere.test")!))
		precondition(!MailOrigin.same(origin, URL(string: "https://name@mail.example.test")!))
		precondition(MailOrigin.server("http://mail.example.test") == nil)
		precondition(MailOrigin.server("http://localhost.example.test") == nil)
		precondition(MailOrigin.server("localhost:8080")?.scheme == "http")

		var active: TimeInterval? = nil, inactive: TimeInterval? = nil, failure: TimeInterval? = nil
		for _ in 0..<8 {
			active = MailPoll.delay(previous: active, active: true, failed: false)
			inactive = MailPoll.delay(previous: inactive, active: false, failed: false)
			failure = MailPoll.delay(previous: failure, active: true, failed: true)
		}
		precondition(active == 300 && inactive == 900 && failure == 900)
		precondition(MailPoll.delay(previous: nil, active: true, failed: false) == 60)
		try await nativeMailbox()
		print("Verified real Swift mailbox, local paging, account-isolated draft and reply recovery, credential origins and idle polling.")
	}

	@MainActor static func nativeMailbox() async throws {
		guard Bundle.main.bundleIdentifier?.hasPrefix("com.sentlu.tests.") == true,
			  let directory = ProcessInfo.processInfo.environment["SENTLU_DATA_DIR"] else { fatalError("Temporary test directory required") }
		UserDefaults.standard.set(false, forKey: "notificationsEnabled")
		precondition(!ReadingSettings.useGravatar && !UserDefaults.standard.bool(forKey: ReadingSettings.loadRemoteContentKey))
		_ = NSApplication.shared
		let store = MailStore(credentials: NoCredentials())
		let url = URL(fileURLWithPath: directory).appendingPathComponent("mailflare.sqlite")
		var database: OpaquePointer?
		precondition(sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
		defer { sqlite3_close(database) }
		let sql = """
			INSERT INTO accounts (id,email,server_url,session_url,api_url,download_url,jmap_account_id,created_at)
			VALUES ('test','test@example.invalid','http://127.0.0.1:1','','','','test',0);
			INSERT INTO mailboxes (account_id,id,name,role,total_emails,unread_emails)
			VALUES ('test','inbox','Inbox','inbox',1501,2);
			WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<1501)
			INSERT INTO messages (account_id,id,thread_id,mailbox_id,subject,received_at,seen)
			SELECT 'test', CAST(i AS TEXT), CAST(i AS TEXT), 'inbox',
				CASE WHEN i IN (1,2) THEN 'Archived invoice' ELSE 'Newer read message' END,
				i, CASE WHEN i IN (1,2) THEN 0 ELSE 1 END FROM n;
			"""
		guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { fatalError(String(cString: sqlite3_errmsg(database))) }
		let account = Account(id: "test", email: "test@example.invalid", displayName: "Test", serverUrl: "http://127.0.0.1:1")
		store.accountList = [account]; store.account = account
		let pinnedReply = store.qualifiedID("1")
		let secondary = Account(id: "second", email: "other@example.invalid", displayName: "Other", serverUrl: "http://127.0.0.1:1")
		store.account = secondary; store.accountList = [account, secondary]
		store.keepQuickReply("Late edit", source: pinnedReply)
		precondition(store.quickReplies.reply(for: store.quickReplyKey("1")).isEmpty)
		precondition(store.quickReplies.reply(for: store.quickReplyKey(pinnedReply)) == "Late edit")
		store.accountList = [secondary]
		store.keepQuickReply("After sign-out", source: pinnedReply)
		precondition(store.quickReplies.reply(for: store.quickReplyKey(pinnedReply)) == "Late edit")
		store.accountList = [account]; store.account = account
		store.mailboxes = [Mailbox(id: "inbox", accountId: "test", name: "Inbox", parentId: nil,
			role: "inbox", sortOrder: 0, totalEmails: 1501, unreadEmails: 2)]
		store.reload()
		precondition(store.messages.count == 50 && store.total == 1501)
		for _ in 0..<12 where store.messages.count < store.total { store.loadMore(rowsBelow: 0, screenRows: 20) }
		precondition(store.messages.count == 1501 && store.messages.last?.id == "1")
		store.unreadOnly = true
		store.sidebarChanged()
		try await finish(store)
		precondition(store.messages.map(\.id) == ["2", "1"] && store.total == 2)
		var tab = CustomTab()
		tab.name = "Invoices"
		tab.rules = [.init(kind: .subject, text: "invoice")]
		store.customTabs = [tab]
		store.sidebar = .customTab(tab.id); store.unreadOnly = false; store.sidebarChanged()
		try await finish(store)
		precondition(store.messages.map(\.id) == ["2", "1"] && store.total == 2)
		let preview = await store.preview(of: tab)
		precondition(preview.total == 2 && preview.unread == 2)
		try await verifyComposeSender(store, primary: account, secondary: secondary, database: database)
	}

	@MainActor static func verifyComposeSender(_ store: MailStore, primary: Account, secondary: Account, database: OpaquePointer?) async throws {
		let sql = """
			INSERT INTO accounts (id,email,server_url,session_url,api_url,download_url,jmap_account_id,created_at)
			VALUES ('second','other@example.invalid','http://127.0.0.1:1','','','','second',0);
			INSERT INTO identities (account_id,id,name,email) VALUES
				('test','imap','Primary','test@example.invalid'),
				('second','imap','Secondary','other@example.invalid');
			"""
		precondition(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
		store.accountList = [primary, secondary]
		store.refreshMailboxes()
		store.activeViewID = nil
		store.newMessage()
		let single = store.compose!
		precondition(store.composeSenders(for: single).count == 1)
		precondition(store.composeSender(for: single)?.identity.email == primary.email)
		store.discardComposer(single)

		store.unifiedExcluded = []
		store.selectAllAccounts()
		store.newMessage()
		var draft = store.compose!
		let choices = store.composeSenders(for: draft)
		precondition(choices.count == 2 && Set(choices.map(\.id)).count == 2)
		precondition(store.composeSender(for: draft)?.accountID == primary.id)
		precondition(store.chooseSender(choices[1], for: &draft))
		precondition(store.composeSender(for: draft)?.identity.email == secondary.email)
		var reply = ComposeDraft()
		reply.accountID = primary.id
		reply.identityID = "imap"
		precondition(!store.chooseSender(choices[1], for: &reply))

		draft.to = "recipient@example.invalid"
		draft.subject = "Selected sending account"
		store.minimize(draft)
		store.newMessage()
		precondition(store.compose == draft)
		try store.commit(draft, send: true)
		let deadline = ContinuousClock.now + .seconds(5)
		while store.outboxes[secondary.id]?.contains(where: { $0.subject == draft.subject }) != true || store.minimizedDraft != nil {
			precondition(ContinuousClock.now < deadline, "The send did not queue under the selected account")
			try await Task.sleep(for: .milliseconds(20))
		}
		precondition(store.outboxes[primary.id]?.contains(where: { $0.subject == draft.subject }) != true)
		print("Verified single and combined composer senders, account-qualified identity IDs, draft recovery and outbox ownership.")
	}

	@MainActor static func finish(_ store: MailStore) async throws {
		let deadline = ContinuousClock.now + .seconds(5)
		while store.filtering {
			precondition(ContinuousClock.now < deadline, "Timed out reading local mail")
			try await Task.sleep(for: .milliseconds(10))
		}
	}
}
