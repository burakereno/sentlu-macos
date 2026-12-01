import AppKit
import MailflareCore
import SQLite3
@testable import Sentlu

private final class FixtureCredentials: CredentialStore, @unchecked Sendable {
	func load(accountId: String) -> String? { "local-fixture" }
	func save(accountId: String, secret: String) -> Bool { false }
	func delete(accountId: String) {}
}

@main
enum MailUndoTests {
	@MainActor static func main() throws {
		guard Bundle.main.bundleIdentifier?.hasPrefix("com.sentlu.tests.") == true,
			  let directory = ProcessInfo.processInfo.environment["SENTLU_DATA_DIR"] else { fatalError("Expected an isolated mail store") }
		_ = NSApplication.shared
		UserDefaults.standard.set(-1, forKey: ReadingSettings.markReadDelayKey)
		let store = MailStore(credentials: FixtureCredentials())
		let manager = UndoManager()
		manager.groupsByEvent = false
		func action(_ work: () -> Void) {
			manager.beginUndoGrouping()
			work()
			manager.endUndoGrouping()
		}
		store.mailUndoManager = manager
		let core = store.mailCore!
		var db: OpaquePointer?
		let path = URL(fileURLWithPath: directory).appendingPathComponent("mailflare.sqlite").path
		precondition(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
		defer { sqlite3_close(db) }
		func sql(_ text: String) {
			guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else { fatalError(String(cString: sqlite3_errmsg(db))) }
		}
		for id in ["personal", "work"] {
			sql("""
				INSERT INTO accounts(id,email,server_url,session_url,api_url,download_url,jmap_account_id,created_at)
				VALUES ('\(id)','\(id)@example.invalid','http://127.0.0.1:1','','','','\(id)',0);
				INSERT INTO mailboxes(account_id,id,name,parent_id,role,total_emails,unread_emails) VALUES
				 ('\(id)','root','\(id)',NULL,NULL,0,0),
				 ('\(id)','inbox-\(id)','Inbox','root','inbox',2,1),
				 ('\(id)','trash-\(id)','Trash','root','trash',0,0),
				 ('\(id)','archive-\(id)','Archive','root','archive',0,0),
				 ('\(id)','drafts','Drafts','root','drafts',0,0),
				 ('\(id)','receipts','Receipts','root',NULL,0,0);
				INSERT INTO messages(account_id,id,thread_id,mailbox_id,received_at,seen) VALUES
				 ('\(id)','shared','shared','inbox-\(id)',\(id == "personal" ? 104 : 103),\(id == "personal" ? 1 : 0)),
				 ('\(id)','later','later','inbox-\(id)',\(id == "personal" ? 102 : 101),1),
				 ('\(id)','draft','draft','drafts',100,1);
			""")
		}
		func message(_ account: String, _ raw: String = "shared") -> MessageSummary {
			try! core.messageSummary(accountId: account, messageId: raw)!
		}
		func key(_ account: String, _ raw: String = "shared") -> String { ViewMessageID.make(account: account, message: raw) }
		store.accountList = try core.accounts()
		store.account = store.accountList.first
		store.mailboxes = try core.mailboxes(accountId: store.account!.id)
		store.selectAllAccounts()
		let both = [key("personal"), key("work")]
		precondition(store.messages.count == 4)
		store.select(both[0])
		store.toggleSelection(of: both[1])
		action { store.moveToTrash(ids: both) }
		precondition(message("personal").mailboxId == "trash-personal" && message("work").mailboxId == "trash-work")
		precondition(store.selectedID == key("personal", "later") && store.multiSelection.isEmpty)
		// Undo remains account-qualified after the active account changes.
		store.account = store.accountList.last
		store.mailboxes = try core.mailboxes(accountId: store.account!.id)
		manager.undo()
		precondition(message("personal").mailboxId == "inbox-personal" && message("work").mailboxId == "inbox-work")
		manager.redo()
		precondition(message("personal").mailboxId == "trash-personal" && message("work").mailboxId == "trash-work")
		manager.undo()
		// Only the previously unread message should change; Undo must preserve the original mixed selection.
		action { store.toggleRead(ids: both) }
		precondition(message("work").seen && message("personal").seen)
		manager.undo()
		precondition(!message("work").seen && message("personal").seen)
		action { store.archive(ids: both) }
		manager.undo()
		let receipts = try core.mailboxes(accountId: "work").first { $0.id == "receipts" }!
		action { store.move(ids: both, to: receipts) }
		precondition(message("personal").mailboxId == "inbox-personal" && message("work").mailboxId == "receipts")
		manager.undo()
		precondition(message("work").mailboxId == "inbox-work")
		// A change from a different client to the same property wins over a stale inverse.
		action { store.archive(ids: [key("work")]) }
		_ = try core.moveMessages(accountId: "work", messageIds: ["shared"], target: .mailbox(id: "receipts"))
		manager.undo()
		precondition(message("work").mailboxId == "receipts")
		action { store.moveToTrash(ids: [key("work", "draft")]) }
		precondition(message("work", "draft").mailboxId == "trash-work")
		store.moveToTrash(ids: [key("work", "draft")])
		precondition(message("work", "draft").mailboxId == "trash-work")
		manager.undo()
		precondition(message("work", "draft").mailboxId == "drafts")
		print("Verified adjacent selection, account-scoped multi-message Trash, Undo/Redo, mixed flags, drafts and folder moves.")
	}
}
