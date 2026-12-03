import AppKit
import MailflareCore
import SQLite3
@testable import Sentlu

private final class FixtureCredentials: CredentialStore, @unchecked Sendable {
	func load(accountId: String) -> String? { "fixture" }
	func save(accountId: String, secret: String) -> Bool { true }
	func delete(accountId: String) {}
}

@main
enum MailSearchRequestsTests {
	@MainActor static func main() async throws {
		guard Bundle.main.bundleIdentifier?.hasPrefix("com.sentlu.tests.") == true,
			  let directory = ProcessInfo.processInfo.environment["SENTLU_DATA_DIR"] else { fatalError("Expected an isolated mail store") }
		_ = NSApplication.shared
		var calls: [String] = []
		var active = 0
		var peak = 0
		var release: CheckedContinuation<Void, Never>?
		let store = MailStore(credentials: FixtureCredentials(), fetchServerSearch: { core, account, query, mailboxIDs, limit in
			if query == "across" {
				if account == "slow" {
					await withCheckedContinuation { release = $0 }
					return []
				}
				return [try core.messageSummary(accountId: account, messageId: "remote")!]
			}
			precondition(account == "test" && limit == 50)
			if query == "scoped" {
				precondition(Set(mailboxIDs ?? []) == ["selected", "selected-in", "selected-projects", "selected-nested"],
							 "Send only the selected address's folders, including nested folders, to the provider")
			} else {
				precondition(mailboxIDs == nil, "An account-wide search must keep every mailbox eligible")
			}
			active += 1
			peak = max(peak, active)
			defer { active -= 1 }
			calls.append(query)
			switch query {
			case "older":
				await withCheckedContinuation { release = $0 }
				return [try core.messageSummary(accountId: account, messageId: "stale")!]
			case "latest":
				let stored = try core.messageSummary(accountId: account, messageId: "local")!
				var server = try core.messageSummary(accountId: account, messageId: "remote")!
				server.mailboxId = "trash"
				return [stored, server, server]
			case "broken": throw CoreError.Storage(message: "Fixture search failed")
			case "scoped":
				return try ["scoped-local", "scoped-outside"].map { try core.messageSummary(accountId: account, messageId: $0)! }
			default: preconditionFailure("Unexpected remote search for \(query)")
			}
		})
		let core = store.mailCore!
		do {
			_ = try await core.searchServer(accountId: "test", query: "weekly\nmeeting", limit: 50)
			preconditionFailure("The core must reject multiline queries before contacting an account")
		} catch CoreError.InvalidInput { }
		var database: OpaquePointer?
		let path = URL(fileURLWithPath: directory).appendingPathComponent("mailflare.sqlite").path
		precondition(sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
		defer { sqlite3_close(database) }
		sqlite3_busy_timeout(database, 5000)
		let fixture = """
			INSERT INTO accounts(id,email,server_url,session_url,api_url,download_url,jmap_account_id,created_at)
			VALUES ('test','test@example.invalid','http://127.0.0.1:1','','','','test',0);
			INSERT INTO mailboxes(account_id,id,name,parent_id,role,total_emails,unread_emails) VALUES
			 ('test','inbox','Inbox',NULL,'inbox',0,0),
			 ('test','archive','Archive',NULL,'archive',0,0),
			 ('test','sent','Sent',NULL,'sent',0,0),
			 ('test','trash','Trash',NULL,'trash',0,0),
			 ('test','selected','Selected <main@example.invalid>',NULL,NULL,0,0),
			 ('test','selected-in','Inbox','selected','inbox',0,0),
			 ('test','selected-projects','Projects','selected',NULL,0,0),
			 ('test','selected-nested','Current','selected-projects',NULL,0,0),
			 ('test','sibling','Sibling <other@example.invalid>',NULL,NULL,0,0),
			 ('test','sibling-in','Inbox','sibling','inbox',0,0),
			 ('test','sibling-nested','Current','sibling',NULL,0,0);
			INSERT INTO messages(account_id,id,thread_id,mailbox_id,received_at,subject,seen) VALUES
			 ('test','stale','stale','archive',4,'Server-only old body',1),
			 ('test','local','local','inbox',3,'Latest',1),
			 ('test','remote','remote','archive',2,'Server-only new body',1),
			 ('test','failed-local','failed-local','archive',1,'Broken',1),
			 ('test','scoped-local','scoped-local','selected-nested',1,'Cached body',1),
			 ('test','scoped-outside','scoped-outside','sibling-nested',1,'Cached body',1);
			WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 50)
			INSERT INTO messages(account_id,id,thread_id,mailbox_id,received_at,subject,seen)
			SELECT 'test','dense-' || i,'dense-' || i,'archive',i,'Crowded',1 FROM n;
			"""
		guard sqlite3_exec(database, fixture, nil, nil, nil) == SQLITE_OK else {
			fatalError(String(cString: sqlite3_errmsg(database)))
		}
		store.accountList = try core.accounts()
		store.account = store.accountList.first
		store.mailboxes = try core.mailboxes(accountId: "test")
		store.activeViewID = nil
		func search(_ text: String) {
			store.searchText = text
			store.searchChanged()
		}

		store.reload()
		try await Task.sleep(for: .milliseconds(550))
		precondition(calls.isEmpty && !store.isSearchingServer, "Idle mail must not start a remote search")
		search("crowded")
		await waitFor { store.messages.count == 50 }
		try await Task.sleep(for: .milliseconds(550))
		precondition(calls.isEmpty && !store.isSearchingServer, "Dense local results must skip the server")

		search("obsolete")
		search("older")
		await waitFor { release != nil }
		search("latest")
		await waitFor { store.messages.map(\.id) == ["local"] }
		for _ in 0..<8 { store.reload(); store.searchChanged() }
		try await Task.sleep(for: .milliseconds(550))
		await waitFor { !store.isSearchingServer && store.messages.map(\.id) == ["local", "remote"] }
		release?.resume()
		release = nil
		await waitFor { active == 0 }
		await waitFor { !store.isSearchingServer && store.messages.map(\.id) == ["local", "remote"] }
		precondition(calls == ["older", "latest"] && peak == 2, "Ignore stale hits and merge current ones without duplicates")
		precondition(store.searchResultSections.map(\.title) == ["Inbox", "Trash"], "Use the server's extra membership in the search list")
		precondition(store.messages.last?.mailboxId == "archive", "Grouping must keep the original mailbox for mail actions")
		precondition(sqlite3_exec(database, "UPDATE messages SET mailbox_id = 'sent' WHERE account_id = 'test' AND id = 'remote'", nil, nil, nil) == SQLITE_OK)
		store.reload()
		precondition(store.searchResultSections.map(\.title) == ["Inbox", "Sent"], "A changed stored mailbox invalidates the search override")

		search("broken")
		await waitFor { calls.last == "broken" && !store.isSearchingServer }
		precondition(store.messages.map(\.id) == ["failed-local"], "Keep local hits when the provider fails")
		for _ in 0..<8 { store.reload(); store.searchChanged() }
		try await Task.sleep(for: .milliseconds(550))
		precondition(calls == ["older", "latest", "broken"], "Repeated refreshes must not retry the same failed search")
		search("")
		await waitFor { store.messages.map(\.id) == ["local"] }
		precondition(!store.isSearchingServer)

		let selected = store.inboxAddresses.first { $0.id == "selected" }!
		store.selectInbox(selected, accountID: "test")
		search("scoped")
		await waitFor { calls.last == "scoped" && !store.isSearchingServer }
		precondition(store.messages.map(\.id) == ["scoped-local"], "A sibling hit returned by the provider must stay out of the selected address")
		let extra = """
			INSERT INTO accounts(id,email,server_url,session_url,api_url,download_url,jmap_account_id,created_at)
			VALUES ('slow','slow@example.invalid','http://127.0.0.1:1','','','','slow',0);
			INSERT INTO mailboxes(account_id,id,name,parent_id,role,total_emails,unread_emails)
			VALUES ('slow','inbox','Inbox',NULL,'inbox',0,0);
			"""
		precondition(sqlite3_exec(database, extra, nil, nil, nil) == SQLITE_OK)
		store.accountList = try core.accounts()
		store.selectAllAccounts()
		search("across")
		await waitFor {
			release != nil && store.isSearchingServer && store.messages.contains { $0.id == ViewMessageID.make(account: "test", message: "remote") }
		}
		release?.resume()
		release = nil
		await waitFor { !store.isSearchingServer }
		print("Verified idle search, dense local results, debounce, replacement of obsolete provider calls, deduplication, mailbox grouping, scoped requests and failure recovery.")
	}

	@MainActor private static func waitFor(_ condition: () -> Bool) async {
		let deadline = ContinuousClock.now + .seconds(5)
		while !condition() && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
		precondition(condition(), "Timed out waiting for fixture search")
	}
}
