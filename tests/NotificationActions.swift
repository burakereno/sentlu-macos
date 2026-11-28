import AppKit
import MailflareCore
import SQLite3
import UserNotifications
@testable import Sentlu

private final class FixtureCredentials: CredentialStore, @unchecked Sendable {
	func load(accountId: String) -> String? { "local-fixture" }
	func save(accountId: String, secret: String) -> Bool { true }
	func delete(accountId: String) {}
}

@main
enum NotificationActionsTest {
	static func action(_ id: String, _ account: String, _ message: String) -> MailNotificationAction {
		MailNotificationAction(identifier: id, userInfo: ["account": account, "message": message])!
	}

	@MainActor static func main() async throws {
		guard Bundle.main.bundleIdentifier?.hasPrefix("com.sentlu.tests.") == true,
			  let directory = ProcessInfo.processInfo.environment["SENTLU_DATA_DIR"] else { fatalError("Temporary test directory required") }
		let category = MailNotificationAction.category
		precondition(category.actions.map(\.identifier) == [MailNotificationAction.replyID, MailNotificationAction.markReadID])
		precondition(category.actions[0].options.contains(.foreground) && !category.actions[1].options.contains(.foreground))
		let summaryInfo: [String: Any] = ["account": "other", "summary": true]
		precondition(MailNotificationAction(identifier: MailNotificationAction.replyID, userInfo: summaryInfo) == nil)
		precondition(MailNotificationAction(identifier: MailNotificationAction.markReadID, userInfo: summaryInfo) == nil)
		precondition(MailNotificationAction(identifier: UNNotificationDismissActionIdentifier, userInfo: ["account": "other", "message": "same"]) == nil)
		let summaryClick = MailNotificationAction(identifier: UNNotificationDefaultActionIdentifier, userInfo: summaryInfo)!

		_ = NSApplication.shared
		UserDefaults.standard.set(false, forKey: NotificationSettings.enabledKey)
		UserDefaults.standard.set(-1, forKey: ReadingSettings.markReadDelayKey)
		UserDefaults.standard.set("current", forKey: "lastAccountID")
		let store = MailStore(credentials: FixtureCredentials())
		let url = URL(fileURLWithPath: directory).appendingPathComponent("mailflare.sqlite")
		var db: OpaquePointer?
		precondition(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
		defer { sqlite3_close(db) }
		let sql = """
			INSERT INTO accounts (id,email,server_url,session_url,api_url,download_url,jmap_account_id,created_at)
				SELECT id, id||'@example.invalid','http://127.0.0.1:1','http://127.0.0.1:1/session',
					'http://127.0.0.1:1/api','','local',0 FROM (SELECT 'other' AS id UNION ALL SELECT 'current');
			INSERT INTO mailboxes (account_id,id,name,role,parent_id)
				SELECT id,'address','Team <team@example.invalid>',NULL,NULL FROM accounts;
			INSERT INTO mailboxes (account_id,id,name,role,parent_id,total_emails,unread_emails)
				SELECT id,'inbox','Inbox','inbox','address',55,1 FROM accounts;
			INSERT INTO identities (account_id,id,name,email)
				SELECT id, 'address~sender','Team','team@example.invalid' FROM accounts;
			INSERT INTO messages (account_id,id,thread_id,mailbox_id,from_email,subject,received_at,seen)
				SELECT id,'same','same','inbox', id||'@sender.invalid', id,1,0 FROM accounts;
			WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<55)
				INSERT INTO messages (account_id,id,thread_id,mailbox_id,subject,received_at,seen)
				SELECT 'other', CAST(i AS TEXT),'x','inbox','Newer', i+100,1 FROM n;
			INSERT INTO bodies (account_id,id,html,to_json,fetched_at,message_id)
				SELECT id,'same','<p>Hello</p>','[{"email":"team@example.invalid"}]',1,'orig@msg.invalid' FROM accounts;
			"""
		guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { fatalError(String(cString: sqlite3_errmsg(db))) }

		var windowOpenCount = 0
		store.presentNotificationWindow = { windowOpenCount += 1 }
		// A background response launches the app on its last account and acts only on the addressed account.
		let startedInBackground = !NSApp.isActive
		let mark = action(MailNotificationAction.markReadID, "other", "same")
		await store.notifier.handle(mark)
		guard let core = store.mailCore else { fatalError("Missing core") }
		let seen = try core.messageSummary(accountId: "other", messageId: "same")?.seen
		let otherSeen = try core.messageSummary(accountId: "current", messageId: "same")?.seen
		precondition(seen == true && otherSeen == false)
		precondition(store.account?.id == "current" && store.selectedID == nil && windowOpenCount == 0)
		precondition(store.backgroundNotificationLaunch == startedInBackground)
		await store.notifier.handle(mark) // Duplicate delivery is idempotent.
		await store.notifier.handle(action(UNNotificationDefaultActionIdentifier, "removed", "same"))
		precondition(windowOpenCount == 0 && store.account?.id == "current")

		store.newMessage()
		store.compose?.subject = "Draft already open"
		await store.notifier.handle(action(MailNotificationAction.replyID, "other", "same"))
		precondition(windowOpenCount == 1 && store.account?.id == "other" && store.scopeID == "address")
		precondition(!store.backgroundNotificationLaunch)
		precondition(store.selectedMessage?.subject == "other" && store.detail?.summary.subject == "other")
		precondition(store.messages.count == 50 && !store.messages.contains(where: { $0.id == "same" }))
		precondition(store.compose?.accountID == "other" && store.compose?.identityID == "address~sender")
		precondition(store.compose?.to.contains("other@sender.invalid") == true && store.compose?.inReplyTo == "orig@msg.invalid")
		await store.notifier.handle(action(UNNotificationDefaultActionIdentifier, "current", "same"))
		precondition(windowOpenCount == 2 && store.selectedMessage?.subject == "current")
		precondition(store.minimizedDrafts.contains(where: { $0.subject == "Draft already open" }))
		await store.notifier.handle(summaryClick)
		precondition(store.account?.id == "other" && store.scopeID == nil && store.selectedID == nil && store.sidebar == .allInboxes)
		await store.notifier.handle(action(UNNotificationDefaultActionIdentifier, "other", "gone"))
		precondition(store.selectedID == nil && store.banner == "This message is no longer available.")
		print("Verified notification actions, cold start, account and inbox targeting, sender identity, existing drafts, old mail and grouped notifications.")
	}
}
