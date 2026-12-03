import AppKit
import SwiftUI
import MailflareCore
import SQLite3
import UserNotifications
@testable import Sentlu

private final class FixtureCredentials: CredentialStore, @unchecked Sendable {
	func load(accountId: String) -> String? { "fixture" }
	func save(accountId: String, secret: String) -> Bool { true }
	func delete(accountId: String) {}
}

private struct DisplayedInbox: Equatable {
	var rows: [String]
	var inbox: Int
	var today: Int
}

@MainActor
private struct InboxWindow: View {
	var store: MailStore
	var updated: (DisplayedInbox) -> Void

	var body: some View {
		let current = DisplayedInbox(rows: store.messages.map(\.id), inbox: store.unreadCount(for: .allInboxes), today: store.unreadCount(for: .smartToday))
		MessageListView().environment(store)
			.onChange(of: current, initial: true) { _, value in updated(value) }
	}
}

@main
enum MailArrivalTests {
	@MainActor static func main() {
		let app = NSApplication.shared
		app.setActivationPolicy(.accessory)
		Task { @MainActor in
			do { try await run() } catch { fatalError("Arrival test failed: \(error)") }
			app.terminate(nil)
		}
		app.run()
	}

	@MainActor static func run() async throws {
		guard Bundle.main.bundleIdentifier?.hasPrefix("com.sentlu.tests.") == true,
			  let directory = ProcessInfo.processInfo.environment["SENTLU_DATA_DIR"] else { fatalError("Temporary test directory required") }
		UserDefaults.standard.set(true, forKey: NotificationSettings.enabledKey)
		var delivered: [String] = []
		var frame = DisplayedInbox(rows: [], inbox: 0, today: 0)
		var window: NSWindow?
		weak var observed: MailStore?
		var expectedInbox = 0, expectedToday = 0
		let notifier = MailNotifier(readAuthorization: { .authorized }) { request in
			guard let store = observed, let id = request.content.userInfo["message"] as? String,
				  let owner = request.content.userInfo["account"] as? String else { preconditionFailure() }
			let row = store.activeViewID == nil ? id : ViewMessageID.make(account: owner, message: id)
			precondition(store.messages.contains { $0.id == row }, "Notification submitted before its row")
			precondition(store.unreadCount(for: .allInboxes) == expectedInbox, "Notification submitted before the inbox badge")
			precondition(store.unreadCount(for: .smartToday) == expectedToday, "Notification submitted before the Today badge")
			if window?.isVisible == true {
				precondition(frame.rows.contains(row) && frame.inbox == expectedInbox && frame.today == expectedToday,
					"Frame mismatch for \(row): rows=\(frame.rows), badges=\(frame.inbox)/\(frame.today), expected=\(expectedInbox)/\(expectedToday), visible=\(window?.occlusionState.rawValue ?? 0)")
			}
			delivered.append(owner + "/" + id)
		}
		await notifier.refreshAuthorization()
		let store = MailStore(credentials: FixtureCredentials(), notifier: notifier)
		observed = store
		var db: OpaquePointer?
		let path = URL(fileURLWithPath: directory).appendingPathComponent("mailflare.sqlite").path
		precondition(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
		defer { sqlite3_close(db) }
		sqlite3_busy_timeout(db, 5000)
		func sql(_ statement: String) {
			precondition(sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(db)))
		}
		sql("""
			INSERT INTO accounts (id,email,server_url,session_url,api_url,download_url,jmap_account_id,created_at,protocol)
				VALUES ('workspace','team@example.invalid','http://127.0.0.1:1','','','','workspace',0,'jmap'),
				('icloud','person@example.invalid','imap://imap.mail.me.com','','','','icloud',0,'imap');
			INSERT INTO mailboxes (account_id,id,name,role,total_emails,unread_emails)
				SELECT id,'inbox','Inbox','inbox',1,1 FROM accounts;
			INSERT INTO messages (account_id,id,thread_id,mailbox_id,received_at,seen)
				SELECT id,'history','history','inbox',0,0 FROM accounts;
			""")
		let accounts = try store.mailCore!.accounts()
		store.accountList = accounts
		store.account = accounts.first { $0.id == "workspace" }!
		store.refreshMailboxes()
		store.selectAllAccounts()
		if ProcessInfo.processInfo.environment["SENTLU_TEST_VISIBLE_INBOX"] == "1" {
			let visible = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 410, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
			visible.isReleasedWhenClosed = false
			visible.title = "Sentlu — All Accounts"
			visible.contentView = NSHostingView(rootView: InboxWindow(store: store, updated: { frame = $0 }))
			window = visible
			visible.center()
			visible.makeKeyAndOrderFront(nil)
			NSApp.activate(ignoringOtherApps: true)
			let deadline = ContinuousClock.now + .seconds(5)
			while !visible.occlusionState.contains(.visible) || frame.rows.isEmpty {
				precondition(ContinuousClock.now < deadline, "Window readiness: visible=\(visible.isVisible), occlusion=\(visible.occlusionState.rawValue), displayed rows=\(frame.rows.count)")
				try await Task.sleep(for: .milliseconds(10))
			}
		}
		defer { window?.orderOut(nil) }
		for account in accounts {
			notifier.seed(accountID: account.id, inbox: try store.mailCore!.messages(accountId: account.id, folder: .role(role: "inbox"), offset: 0, limit: 50))
		}
		func arrive(_ account: String, _ id: String) {
			sql("""
				BEGIN;
				INSERT INTO messages (account_id,id,thread_id,mailbox_id,subject,received_at,seen)
					VALUES ('\(account)','\(id)','\(id)','inbox','Arrival',unixepoch(),0);
				UPDATE mailboxes SET total_emails=total_emails+1, unread_emails=unread_emails+1 WHERE account_id='\(account)' AND id='inbox';
				COMMIT;
				""")
			store.handle(.messagesChanged(accountId: account))
		}
		func waitForDelivery(_ count: Int) async throws {
			let deadline = ContinuousClock.now + .seconds(4)
			while delivered.count < count {
				precondition(ContinuousClock.now < deadline, "Timed out waiting for delivery \(count); received \(delivered.count), revision \(store.arrivalPresentation), rows \(frame.rows.count), badge \(frame.inbox), authorized \(notifier.isAllowed)")
				try await Task.sleep(for: .milliseconds(5))
			}
		}
		precondition(store.messages.count == 2 && store.unreadCount(for: .allInboxes) == 2)
		precondition(store.unreadCount(for: .smartToday) == 0)
		expectedInbox = 4; expectedToday = 2
		// Same raw id in two providers, in one coalesced refresh.
		arrive("icloud", "one"); arrive("workspace", "one")
		precondition(store.messages.count == 2 && store.unreadCount(for: .allInboxes) == 2)
		precondition(store.unreadCount(for: .smartToday) == 0 && delivered.isEmpty)
		try await waitForDelivery(2)
		precondition(Set(delivered) == ["icloud/one", "workspace/one"] && store.messages.count == 4)

		store.selectAllAccounts(.smartToday)
		while store.filtering { try await Task.sleep(for: .milliseconds(5)) }
		expectedInbox = 5; expectedToday = 3
		arrive("icloud", "two")
		try await waitForDelivery(3)
		precondition(delivered.last == "icloud/two" && store.messages.count == 3)

		// Folder hints, repeated message hints and an idle period must not duplicate the banner.
		for _ in 0..<10 {
			store.handle(.mailboxesChanged(accountId: "icloud"))
			store.handle(.messagesChanged(accountId: "icloud"))
		}
		try await Task.sleep(for: .milliseconds(200))
		precondition(delivered.count == 3 && store.messages.count == 3)
		store.activeViewID = nil
		store.sidebar = .allInboxes
		store.reload()
		expectedInbox = 3; expectedToday = 2
		arrive("workspace", "two")
		try await waitForDelivery(4)
		precondition(store.messages.first?.id == "two" || store.messages.first?.id == "one")
		// This background account was outside the view when its event was queued.
		// Navigate before the batch runs; the newly visible list must refresh too.
		expectedInbox = 7; expectedToday = 5
		arrive("icloud", "switch")
		store.selectAllAccounts()
		try await waitForDelivery(5)
		precondition(delivered.last == "icloud/switch")
		window?.orderOut(nil)
		expectedInbox = 8; expectedToday = 6
		arrive("icloud", "background")
		try await waitForDelivery(6)

		// A temporarily unreadable row in the other account must not strand the batch.
		store.banner = nil
		sql("UPDATE messages SET subject=x'ff' WHERE account_id='workspace' AND id='history'")
		expectedInbox = 9; expectedToday = 7
		arrive("icloud", "retry-list")
		let failureDeadline = ContinuousClock.now + .seconds(2)
		while store.banner == nil && ContinuousClock.now < failureDeadline {
			try await Task.sleep(for: .milliseconds(5))
		}
		precondition(store.banner != nil && delivered.count == 6)
		sql("UPDATE messages SET subject='Repaired' WHERE account_id='workspace' AND id='history'")
		try await waitForDelivery(7)
		precondition(delivered.last == "icloud/retry-list")

		print("Verified All Accounts, Today and single-inbox arrivals. Each notification saw its row and both unread counts; repeated hints produced no extra notifications.")
	}
}
