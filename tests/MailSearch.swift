import AppKit
import MailflareCore
import SQLite3
@testable import Sentlu

private final class OfflineCredentials: CredentialStore, @unchecked Sendable {
	func load(accountId: String) -> String? { nil }
	func save(accountId: String, secret: String) -> Bool { true }
	func delete(accountId: String) {}
}

@main
enum MailSearchTests {
	@MainActor static func main() throws {
		guard Bundle.main.bundleIdentifier?.hasPrefix("com.sentlu.tests.") == true,
			  let directory = ProcessInfo.processInfo.environment["SENTLU_DATA_DIR"] else {
			fatalError("A temporary search fixture is required")
		}
		_ = NSApplication.shared
		let store = MailStore(credentials: OfflineCredentials())
		var database: OpaquePointer?
		let path = URL(fileURLWithPath: directory).appendingPathComponent("mailflare.sqlite").path
		precondition(sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
		defer { sqlite3_close(database) }
		sqlite3_busy_timeout(database, 5_000)
		let seed = """
			INSERT INTO accounts (id,email,display_name,server_url,session_url,api_url,download_url,jmap_account_id,created_at)
			VALUES ('a','a@example.invalid','Work','http://127.0.0.1:1','','','','a',0),
			       ('b','b@example.invalid','Work','http://127.0.0.1:1','','','','b',0);
			WITH folders(id,name,role) AS (VALUES ('in','Inbox','inbox'), ('out','Sent','sent'),
				('dr','Drafts','drafts'), ('ar','Archive','archive'), ('cu','Projects',NULL),
				('j','Spam','junk'), ('t','Trash','trash'))
			INSERT INTO mailboxes (account_id,id,name,role,parent_id)
			SELECT accounts.id, folders.id, folders.name, folders.role, 'work' FROM accounts CROSS JOIN folders;
			INSERT INTO mailboxes (account_id,id,name,role,parent_id)
			VALUES ('a','other','Personal Sent','sent','personal');
			INSERT INTO messages (account_id,id,thread_id,mailbox_id,subject,received_at,seen)
			SELECT account_id,id,id,id,'Ax meeting',1,1 FROM mailboxes;
			"""
		precondition(sqlite3_exec(database, seed, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(database)))
		let accounts = try store.mailCore!.accounts()
		let first = accounts.first { $0.id == "a" }!
		store.accountList = accounts
		store.account = first
		store.refreshMailboxes(updateDock: false)
		store.sidebar = .allInboxes
		store.unreadOnly = true
		store.searchText = "ax"
		store.reload()

		let expected = ["role:inbox", "role:sent", "role:drafts", "role:archive", "folder:Projects", "role:junk", "role:trash"]
		precondition(store.searchScopeLabel == first.email && store.searchScopeHelp == first.email)
		precondition(store.searchResultSections.map(\.id) == expected)
		precondition(store.searchResultSections.filter(\.initiallyCollapsed).map(\.id) == ["role:junk", "role:trash"])
		precondition(store.messages.count == 8 && store.messages.allSatisfy { ViewMessageID.split($0.id).account == nil })

		store.selectAllAccounts()
		store.searchText = "ax"
		store.reload()
		precondition(store.searchScopeLabel == "All Accounts")
		precondition(store.searchResultSections.map(\.id) == expected)
		precondition(Set(store.messages.map(\.id)).count == 15)
		let trash = store.searchResultSections.last!
		precondition(Set(trash.messages.map(\.id)) == [ViewMessageID.make(account: "a", message: "t"),
													  ViewMessageID.make(account: "b", message: "t")])
		store.selectedID = trash.messages[0].id
		store.unreadOnly = false
		store.searchText = ""
		store.reload()
		precondition(store.selectedID == nil && store.searchResultSections.isEmpty)
		precondition(store.messages.count == 2 && store.messages.allSatisfy { $0.mailboxId == "in" })

		let view = InboxView(name: "Work address", members: [.init(accountID: "a", inboxID: "work")])
		store.inboxViews = [view]
		store.selectView(view.id)
		store.searchText = "ax"
		store.reload()
		precondition(store.searchScopeLabel == view.name && store.messages.count == 7)
		precondition(store.messages.allSatisfy { ViewMessageID.split($0.id).account == "a" && $0.mailboxId != "other" })
		print("Verified folder groups, collapsed Spam and Trash, account scope, duplicate names, saved views and clearing search.")
		try verifyGmailArchiveReplicas(store, database: database)
		try verifySidebarSearchScopes(store, database: database)
	}

	@MainActor private static func verifySidebarSearchScopes(_ store: MailStore, database: OpaquePointer?) throws {
		let login = "shared@example.invalid"
		let sentluAddress = "support@sentlu.example.invalid"
		let creweldAddress = "hello@creweld.example.invalid"
		let workspace = "scope-workspace"
		let gmail = "scope-gmail"
		let seed = """
			INSERT INTO accounts (id,email,display_name,server_url,session_url,api_url,download_url,jmap_account_id,created_at,protocol,mail_config)
			VALUES ('\(workspace)','\(login)','Workspace login','https://workspace.sentlu.com','','','','\(workspace)',0,'jmap',NULL),
			       ('\(gmail)','\(login)','\(login)','imap://imap.gmail.com','','','','',0,'imap',
			        '{"incoming":{"host":"imap.gmail.com","port":993,"security":"Tls"},"outgoing":{"host":"smtp.gmail.com","port":465,"security":"Tls"},"username":"\(login)"}');
			INSERT INTO mailboxes (account_id,id,name,parent_id,role) VALUES
			 ('\(workspace)','sentlu','Sentlu <\(sentluAddress)>',NULL,NULL),
			 ('\(workspace)','creweld','Creweld <\(creweldAddress)>',NULL,NULL),
			 ('\(workspace)','sentlu-in','Inbox','sentlu','inbox'),
			 ('\(workspace)','sentlu-ar','Archive','sentlu','archive'),
			 ('\(workspace)','sentlu-projects','Projects','sentlu',NULL),
			 ('\(workspace)','sentlu-nested','Current','sentlu-projects',NULL),
			 ('\(workspace)','creweld-in','Inbox','creweld','inbox'),
			 ('\(workspace)','creweld-design','Design','creweld',NULL),
			 ('\(workspace)','creweld-nested','Current','creweld-design',NULL),
			 ('\(gmail)','address','\(login)',NULL,NULL),
			 ('\(gmail)','m/INBOX','Inbox','address','inbox'),
			 ('\(gmail)','m/Projects','Projects','address',NULL);
			INSERT INTO messages (account_id,id,thread_id,mailbox_id,subject,received_at,seen) VALUES
			 ('\(workspace)','m/INBOX:1','m/INBOX:1','sentlu-in','Nx meeting',1,1),
			 ('\(workspace)','sentlu-ar','sentlu-ar','sentlu-ar','Nx meeting',2,1),
			 ('\(workspace)','sentlu-nested','sentlu-nested','sentlu-nested','Nx meeting',3,1),
			 ('\(workspace)','creweld-in','creweld-in','creweld-in','Nx meeting',4,1),
			 ('\(workspace)','creweld-nested','creweld-nested','creweld-nested','Nx meeting',5,1),
			 ('\(gmail)','m/INBOX:1','m/INBOX:1','m/INBOX','Nx meeting',6,1),
			 ('\(gmail)','m/Projects:1','m/Projects:1','m/Projects','Nx meeting',7,1);
			INSERT INTO messages (account_id,id,thread_id,mailbox_id,subject,received_at,seen)
			VALUES ('\(workspace)','sentlu-old','sentlu-old','sentlu-nested','Lm project',1,1);
			WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 520)
			INSERT INTO messages (account_id,id,thread_id,mailbox_id,subject,received_at,seen)
			SELECT '\(workspace)','creweld-new-' || i,'creweld-new-' || i,'creweld-nested','Lm project',i + 100,1 FROM n;
			"""
		precondition(sqlite3_exec(database, seed, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(database)))
		store.accountList = try store.mailCore!.accounts()
		store.account = store.accountList.first { $0.id == workspace }
		store.knownNames[login] = "Gmail"
		store.activeViewID = nil
		store.refreshMailboxes(updateDock: false)
		let sentluInbox = store.inboxAddresses.first { $0.id == "sentlu" }!
		let creweldInbox = store.inboxAddresses.first { $0.id == "creweld" }!
		let sentluRows: Set<String> = ["m/INBOX:1", "sentlu-ar", "sentlu-nested"]
		let creweldRows: Set<String> = ["creweld-in", "creweld-nested"]
		let gmailRows: Set<String> = ["m/INBOX:1", "m/Projects:1"]
		func searchIDs(_ query: String = "nx") -> Set<String> {
			store.searchText = query
			store.reload()
			return Set(store.messages.map(\.id))
		}
		func qualify(_ rows: Set<String>, account: String) -> Set<String> {
			Set(rows.map { ViewMessageID.make(account: account, message: $0) })
		}
		func expectScope(_ title: String, address: String) {
			precondition(store.searchScopeLabel == title, "Expected \(title), got \(store.searchScopeLabel)")
			precondition(store.searchScopeHelp == address, "The search scope tooltip must show the exact mailbox address")
		}

		store.selectInbox(sentluInbox, accountID: workspace)
		precondition(searchIDs() == sentluRows, "A selected Workspace address includes its nested folders only")
		expectScope("Sentlu", address: sentluAddress)
		precondition(searchIDs("lm") == ["sentlu-old"], "Newer sibling hits must not consume the selected address's local search limit")
		store.selectInbox(creweldInbox, accountID: workspace)
		precondition(searchIDs() == creweldRows)
		expectScope("Creweld", address: creweldAddress)
		store.selectInbox(nil, accountID: workspace)
		precondition(searchIDs() == sentluRows.union(creweldRows))
		expectScope(MailStore.allInboxesTitle, address: login)
		let sentluIndex = store.mailboxes.firstIndex { $0.id == sentluInbox.id }!
		store.mailboxes[sentluIndex].name = "Team <\(sentluAddress)>"
		expectScope("Sentlu", address: login)
		store.mailboxes[sentluIndex] = sentluInbox

		let combined = qualify(sentluRows.union(creweldRows), account: workspace).union(qualify(gmailRows, account: gmail))
		store.selectAllAccounts()
		precondition(searchIDs() == combined && store.searchScopeLabel == MailStore.allAccountsTitle)
		for (title, owner, address, rows) in [("Sentlu", workspace, sentluAddress, sentluRows),
										("Creweld", workspace, creweldAddress, creweldRows), ("Gmail", gmail, login, gmailRows)] {
			let group = store.sidebarGroups.first { $0.title == title && $0.account.id == owner }!
			precondition(group.help == address)
			store.openGroupItem(.allInboxes, in: group)
			precondition(store.activeViewID == MailStore.allAccountsID && store.focus == group.focus)
			precondition(searchIDs() == qualify(rows, account: owner), "Sidebar focus must narrow search to \(title)")
			expectScope(group.title, address: group.help)
			if title == "Sentlu" {
				precondition(searchIDs("lm") == qualify(["sentlu-old"], account: workspace))
			}
		}
		store.openTopItem(.allInboxes)
		precondition(searchIDs() == combined && store.searchScopeLabel == MailStore.allAccountsTitle)

		let view = InboxView(name: "Project + Gmail", members: [
			.init(accountID: workspace, inboxID: creweldInbox.id), .init(accountID: gmail, inboxID: nil),
		])
		store.inboxViews = [view]
		store.selectView(view.id)
		precondition(searchIDs() == qualify(creweldRows, account: workspace).union(qualify(gmailRows, account: gmail)))
		precondition(store.searchScopeLabel == view.name && store.searchScopeHelp == view.name)
		print("Verified sidebar search names and exact addresses, nested folders, same-login accounts, and combined scopes.")
	}

	@MainActor private static func verifyGmailArchiveReplicas(_ store: MailStore, database: OpaquePointer?) throws {
		let inbox = "m/INBOX"
		let allMail = "m/[Gmail]/Tüm Postalar"
		let trash = "m/[Gmail]/Çöp Kutusu"
		let userArchive = "m/Archive"
		let seed = """
			WITH gmail(id) AS (VALUES ('gmail-a'), ('gmail-b'))
			INSERT INTO accounts (id,email,display_name,server_url,session_url,api_url,download_url,jmap_account_id,created_at,protocol,mail_config)
			SELECT id,id || '@example.invalid','Work','imap://imap.gmail.com','','','','',0,'imap',
			 '{"incoming":{"host":"imap.gmail.com","port":993,"security":"Tls"},"outgoing":{"host":"smtp.gmail.com","port":465,"security":"Tls"},"username":"fixture@example.invalid"}'
			FROM gmail;
			WITH folders(id,name,role) AS (VALUES ('\(inbox)','Inbox','inbox'),
			 ('\(allMail)','Tüm Postalar','archive'), ('\(trash)','Çöp Kutusu','trash'), ('\(userArchive)','Archive','archive'))
			INSERT INTO mailboxes (account_id,id,name,role,parent_id)
			SELECT accounts.id, folders.id, folders.name, folders.role, 'address'
			FROM accounts CROSS JOIN folders WHERE accounts.protocol = 'imap';
			WITH hits(account,folder,uid,gmail,rfc) AS (VALUES
			 ('gmail-a','\(inbox)',1,'101',NULL), ('gmail-a','\(trash)',1,'101',NULL),
			 ('gmail-a','\(allMail)',1,'101',NULL), ('gmail-a','\(userArchive)',1,'101',NULL),
			 ('gmail-a','\(inbox)',2,'201',NULL), ('gmail-a','\(allMail)',2,'202',NULL),
			 ('gmail-a','\(inbox)',3,NULL,NULL), ('gmail-a','\(allMail)',3,NULL,NULL),
			 ('gmail-a','\(inbox)',4,NULL,NULL), ('gmail-a','\(allMail)',4,NULL,NULL),
			 ('gmail-a','\(inbox)',5,'301','conflict@example.invalid'), ('gmail-a','\(allMail)',5,'302','conflict@example.invalid'),
			 ('gmail-a','\(inbox)',6,'401','mixed@example.invalid'), ('gmail-a','\(allMail)',6,NULL,'mixed@example.invalid'),
			 ('gmail-a','\(inbox)',7,NULL,'reused-size@example.invalid'), ('gmail-a','\(allMail)',7,NULL,'reused-size@example.invalid'),
			 ('gmail-a','\(inbox)',8,NULL,'reused-date@example.invalid'), ('gmail-a','\(allMail)',8,NULL,'reused-date@example.invalid'),
			 ('gmail-b','\(allMail)',1,'101',NULL))
			INSERT INTO messages (account_id,id,thread_id,mailbox_id,subject,from_email,received_at,seen,size,gmail_message_id,rfc_message_id)
			SELECT account,folder || ':' || uid,'same-thread',folder,'Gz meeting','same@example.invalid',
			 CASE WHEN folder = '\(allMail)' AND uid = 8 THEN 101 ELSE 100 END,1,
			 CASE WHEN folder = '\(allMail)' AND uid IN (1, 7) THEN 43 ELSE 42 END,gmail,rfc FROM hits;
			INSERT INTO bodies (account_id,id,html,fetched_at,message_id)
			VALUES ('gmail-a','\(inbox):3','<p>Legacy</p>',0,'legacy@example.invalid'),
			       ('gmail-a','\(allMail):3','<p>Legacy</p>',0,'legacy@example.invalid');
			"""
		precondition(sqlite3_exec(database, seed, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(database)))
		let core = store.mailCore!
		store.accountList = try core.accounts()
		store.account = store.accountList.first { $0.id == "gmail-a" }
		store.activeViewID = nil
		store.refreshMailboxes(updateDock: false)
		store.selectedID = "\(allMail):1"
		store.searchText = "gz"
		store.reload()
		precondition(store.selectedID == nil, "A hidden All Mail replica must not remain actionable")
		let visible = Set(store.messages.map(\.id))
		let expected: Set<String> = ["\(inbox):1", "\(trash):1", "\(userArchive):1", "\(inbox):2", "\(allMail):2", "\(inbox):3",
									 "\(inbox):4", "\(allMail):4", "\(inbox):5", "\(allMail):5", "\(inbox):6",
									 "\(inbox):7", "\(allMail):7", "\(inbox):8", "\(allMail):8"]
		precondition(visible == expected, "Unexpected Gmail search results: \(visible.sorted())")
		precondition(store.searchScopeLabel == "Gmail" && store.searchScopeHelp == "gmail-a@example.invalid")
		precondition(store.searchResultSections.last?.messages.map(\.id) == ["\(trash):1"])
		store.selectedID = "\(inbox):1"
		store.multiSelection = ["\(inbox):1", "\(trash):1", "\(allMail):1"]
		store.reload()
		precondition(store.multiSelection == ["\(inbox):1", "\(trash):1"])
		store.selectAllAccounts()
		store.searchText = "gz"
		store.reload()
		let allAccounts = Set(store.messages.map(\.id))
		precondition(allAccounts == Set(visible.map { ViewMessageID.make(account: "gmail-a", message: $0) })
			.union([ViewMessageID.make(account: "gmail-b", message: "\(allMail):1")]))
		store.activeViewID = nil
		store.sidebar = .allArchive
		store.searchText = ""
		store.reload()
		precondition(store.messages.contains { $0.id == "\(allMail):1" }, "The regular Archive still lists Gmail's actual All Mail membership")
		print("Verified Gmail All Mail replicas, exact and legacy identities, same-thread messages, localized Archive and account isolation.")
	}
}
