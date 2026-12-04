import AppKit
import Foundation
import SQLite3
import SwiftUI
import MailflareCore
@testable import Sentlu

private final class TestCredentials: CredentialStore, @unchecked Sendable {
	private let lock = NSLock()
	private var temporarilyUnreadable: Set<String> = []
	func setUnavailable(_ id: String, _ unavailable: Bool) {
		lock.withLock {
			if unavailable { temporarilyUnreadable.insert(id) } else { temporarilyUnreadable.remove(id) }
		}
	}
	func read(accountId: String) throws -> String? {
		if lock.withLock({ temporarilyUnreadable.contains(accountId) }) {
			throw CoreError.Storage(message: "Keychain unavailable during test")
		}
		return load(accountId: accountId)
	}
	private var present: Set<String> = ["test", "second", "third"]
	func load(accountId: String) -> String? { lock.withLock { present.contains(accountId) ? "fixture-credential" : nil } }
	func save(accountId: String, secret: String) -> Bool {
		lock.withLock { _ = present.insert(accountId) }
		return true
	}
	func delete(accountId: String) { lock.withLock { _ = present.remove(accountId) } }
}

@main
enum MailStateTests {
	@MainActor private static func checkIMAPSenderBrands() async {
		let first = IMAPSenderBrands.Key(account: "gmail-one", message: "same-uid")
		let second = IMAPSenderBrands.Key(account: "icloud", message: "same-uid")
		let other = IMAPSenderBrands.Key(account: "gmail-one", message: "other-uid")
		let svg = Data("""
			<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 16 16" baseProfile="tiny-ps">
				<title>Test brand</title><rect width="16" height="16" fill="orange"/>
			</svg>
			""".utf8)
		let expiry = UInt64(Date().timeIntervalSince1970) + 60
		let opened = IMAPSenderBrands.Key(account: "gmail-one", message: "opened")
		let hidden = IMAPSenderBrands.Key(account: "gmail-one", message: "hidden")
		let stale = IMAPSenderBrands.Key(account: "gmail-one", message: "scrolled-away")
		var calls: [IMAPSenderBrands.Key] = []
		var release: CheckedContinuation<Void, Never>?
		var active = 0
		let cache = IMAPSenderBrands { key in
			active += 1
			precondition(active == 1, "Only one logo request can use the network")
			defer { active -= 1 }
			calls.append(key)
			if key == first { await withCheckedContinuation { release = $0 } }
			if key == second { return nil }
			return VerifiedBrand(svg: svg, expiresAt: expiry)
		}
		precondition(cache.image(for: first) == nil)
		cache.enqueueArrivals([first, hidden, other, second, first])
		while release == nil { await Task.yield() }
		cache.setVisible([stale])
		cache.setVisible([other, first])
		cache.prioritizeOpened(opened)
		cache.enqueueArrivals([hidden, first])
		release?.resume()
		await cache.worker?.value
		precondition(calls == [first, opened, other, hidden, second])
		precondition(cache.image(for: first)?.size == NSSize(width: 16, height: 16))
		precondition(cache.image(for: hidden) != nil && cache.image(for: second) == nil)
		cache.enqueueArrivals([first, second])
		cache.setVisible([other, second])
		cache.prioritizeOpened(first)
		precondition(cache.worker == nil && calls.count == 5, "Idle and repeated triggers should do no work")
		cache.forget(account: first.account)
		precondition(cache.image(for: first) == nil)
		cache.prioritizeOpened(second)
		precondition(cache.worker == nil, "Negative results must survive unrelated account removal")

		var unlocked = false
		let cancelling = IMAPSenderBrands { key in
			precondition(key == first)
			await withCheckedContinuation { release = $0 }
			unlocked = true
			return VerifiedBrand(svg: svg, expiresAt: expiry)
		}
		release = nil
		cancelling.enqueueArrivals([first, other])
		while release == nil { await Task.yield() }
		cancelling.forget(account: first.account)
		release?.resume()
		await cancelling.worker?.value
		precondition(unlocked && cancelling.image(for: first) == nil && cancelling.image(for: other) == nil)
		// Disconnect during a lookup, receive the same hints repeatedly and reconnect.
		var offlineCalls: [IMAPSenderBrands.Key] = []
		release = nil
		let paused = IMAPSenderBrands { key in
			offlineCalls.append(key)
			if offlineCalls.count == 1 { await withCheckedContinuation { release = $0 } }
			return nil
		}
		paused.enqueueArrivals([first])
		while release == nil { await Task.yield() }
		paused.setOnline(false)
		for _ in 0..<100 {
			paused.enqueueArrivals([first, other])
			paused.setVisible([first])
		}
		release?.resume()
		await paused.worker?.value
		precondition(offlineCalls == [first] && paused.worker == nil)
		paused.setOnline(true)
		await paused.worker?.value
		precondition(offlineCalls == [first, first, other])
		for _ in 0..<100 {
			paused.setOnline(true)
			paused.enqueueArrivals([first, other])
			paused.setVisible([first, other])
		}
		precondition(paused.worker == nil && offlineCalls.count == 3)

		var served: [IMAPSenderBrands.Key] = []
		let burst = IMAPSenderBrands { served.append($0); return nil }
		let visible = (0..<20).map { IMAPSenderBrands.Key(account: first.account, message: String($0)) }
		let arrived = (0..<600).map { IMAPSenderBrands.Key(account: second.account, message: String($0)) }
		burst.setOnline(false)
		for _ in 0..<10 { burst.enqueueArrivals(arrived); burst.setVisible(visible) }
		precondition(burst.worker == nil)
		burst.setOnline(true)
		await burst.worker?.value
		precondition(served.count == 620 && Set(served).count == 620)
		precondition(served.firstIndex(of: arrived[0]) == 4 && served.firstIndex(of: arrived[1]) == 9)
		precondition(burst.worker == nil)
		await checkDisplayedBrandRenewal(first, svg: svg)
		print("Verified 620 distinct lookups, repeated hints, reconnect, queue fairness, cached misses and sign-out.")
	}

	@MainActor private static func checkDisplayedBrandRenewal(_ key: IMAPSenderBrands.Key, svg: Data) async {
		let start = Date(timeIntervalSince1970: 10_000)
		var now = start
		var calls = 0
		var gate: CheckedContinuation<Void, Never>?
		let cache = IMAPSenderBrands(now: { now }) { _ in
			calls += 1
			if calls == 2 { await withCheckedContinuation { gate = $0 } }
			if calls == 3 { return nil }
			return VerifiedBrand(svg: svg, expiresAt: UInt64(now.timeIntervalSince1970) + 300)
		}
		cache.enqueueArrivals([key])
		await cache.worker?.value
		let initial = cache.image(for: key)!
		let first = cache.nextDisplayDeadline(for: [key])!
		precondition(cache.nextDisplayDeadline(for: []) == nil)
		precondition(first.date == start.addingTimeInterval(270) && calls == 1)
		now = first.date
		await cache.maintainDisplay(first)
		while gate == nil { await Task.yield() }
		for _ in 0..<100 {
			await cache.maintainDisplay(first)
			cache.setVisible([key])
			cache.enqueueArrivals([key])
		}
		precondition(cache.image(for: key) === initial && calls == 2)
		gate?.resume()
		await cache.worker?.value
		now = start.addingTimeInterval(301)
		precondition(cache.image(for: key) != nil && calls == 2, "Visible logo outlives the original proof after renewal without opening mail")
		let second = cache.nextDisplayDeadline(for: [key])!
		now = second.date
		await cache.maintainDisplay(second)
		await cache.worker?.value
		let expiry = cache.nextDisplayDeadline(for: [key])!
		precondition(calls == 3 && cache.image(for: key) != nil)
		now = expiry.date
		await cache.maintainDisplay(expiry)
		cache.setVisible([key])
		precondition(cache.image(for: key) == nil && cache.worker == nil && calls == 3)

		let retry = cache.nextDisplayDeadline(for: [key])!
		now = retry.date
		await cache.maintainDisplay(retry)
		await cache.worker?.value
		precondition(calls == 4 && cache.image(for: key) != nil)

		var burstCalls = 0
		let limited = IMAPSenderBrands(now: { now }) { _ in
			burstCalls += 1
			return VerifiedBrand(svg: svg, expiresAt: UInt64(now.timeIntervalSince1970) + 10)
		}
		limited.setVisible([key])
		await limited.worker?.value
		let short = limited.nextDisplayDeadline(for: [key])!
		now = now.addingTimeInterval(1)
		limited.enqueueArrivals((0..<140).map { .init(account: key.account, message: "offscreen-\($0)") })
		await limited.worker?.value
		precondition(limited.image(for: key) != nil && burstCalls == 141, "Offscreen arrivals evicted a visible logo")
		limited.setOnline(false)
		now = short.date
		await limited.maintainDisplay(short)
		limited.setOnline(true)
		precondition(limited.image(for: key) == nil && limited.worker == nil && burstCalls == 141)
		print("Verified visible BIMI renewal, expiry, shared requests, failure backoff and bounded cache under arrival pressure.")
	}

	@MainActor static func main() async throws {
		await checkIMAPSenderBrands()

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

		let quickFile = directory.appendingPathComponent("quick.json")
		let keyA = QuickReplies.key(account: "A", message: "42")
		let keyB = QuickReplies.key(account: "B", message: "42")
		try JSONEncoder().encode([keyA: "reply A", keyB: "reply B"]).write(to: quickFile)
		let replies = QuickReplies(file: quickFile)
		precondition(replies.draft(for: keyA) == .init(html: "reply A"))
		guard var groupDraft = replies.draft(for: keyB) else { fatalError("Missing migrated quick reply") }
		groupDraft.replyAll = true
		replies.set(groupDraft, for: keyB)
		replies.forget(account: "A")
		let reopenedReplies = QuickReplies(file: quickFile)
		precondition(reopenedReplies.draft(for: keyA) == nil && reopenedReplies.draft(for: keyB) == .init(html: "reply B", replyAll: true))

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

	@MainActor private static func verifyMessageAvatars(in temp: URL) async throws {
		let workspace = Account(id: "projects", email: "login@example.invalid", displayName: "Workspace", serverUrl: "https://workspace.sentlu.com")
		let gmail = Account(id: "personal", email: "personal@example.invalid", displayName: "Personal", serverUrl: "imap://imap.gmail.com")
		let icloud = Account(id: "icloud", email: "me@custom.example", displayName: "iCloud", serverUrl: "imap://imap.mail.me.com")
		let other = Account(id: "other", email: "me@example.org", displayName: "Other", serverUrl: "imap://mail.example.org")
		let store = MailStore(credentials: TestCredentials())
		store.account = workspace
		store.accountList = [workspace, gmail, icloud, other]
		for owner in store.accountList {
			let message = MessageSummary(id: ViewMessageID.make(account: owner.id, message: "same-uid"), threadId: "", mailboxId: "INBOX",
				fromName: "Brand", fromEmail: "news@example.org", toDisplay: "", subject: "", preview: "", receivedAt: 1,
				seen: false, flagged: false, hasAttachment: false)
			let key = store.imapBrandKey(for: message, role: "inbox")
			if owner.id == workspace.id {
				precondition(key == nil && store.messageBrandLookup(for: message, role: "inbox")?.accountID == workspace.id)
			} else {
				precondition(key == IMAPSenderBrands.Key(account: owner.id, message: "same-uid"))
				precondition(store.messageBrandLookup(for: message, role: "inbox") == nil)
				for role in ["drafts", "sent", "junk", "trash"] { precondition(store.imapBrandKey(for: message, role: role) == nil) }
			}
		}
		func box(_ id: String, _ name: String, parent: String? = nil, role: String? = nil) -> Mailbox {
			Mailbox(id: id, accountId: workspace.id, name: name, parentId: parent, role: role, sortOrder: 0, totalEmails: 0, unreadEmails: 0)
		}
		store.mailboxes = [
			box("creweld", "Creweld <sender@creweld.invalid>"), box("creweld~inbox", "Inbox", parent: "creweld", role: "inbox"),
			box("crewdone", "Crewdone <hello@crewdone.invalid>"), box("INBOX", "Inbox", parent: "crewdone", role: "inbox"),
			box("project-folder", "Invoices", parent: "crewdone"),
		]
		store.identities = [Identity(id: "creweld~support@creweld.invalid", name: "Creweld", email: "support@creweld.invalid")]
		let avatars = store.messageAvatarDirectory
		let redKey = AvatarCache.key(account: workspace.id, mailbox: "creweld")
		let greenKey = AvatarCache.key(account: workspace.id, mailbox: "crewdone")
		let blueKey = AvatarCache.key(account: gmail.id)
		precondition(avatars.senderKey(for: " SENDER@creweld.invalid ") == redKey)
		precondition(avatars.senderKey(for: "support@creweld.invalid") == redKey)
		precondition(avatars.senderKey(for: "other@creweld.invalid") == nil)
		precondition(avatars.senderKey(for: workspace.email) == nil)
		precondition(avatars.destination(account: workspace.id, folder: "project-folder")?.key == greenKey)
		precondition(avatars.destination(account: workspace.id, folder: "missing")?.key == AvatarCache.key(account: workspace.id))

		// Render the actual row with three distinct pictures. The two accounts deliberately share the folder ID.
		for (key, color) in [(redKey, Color.red), (greenKey, Color.green), (blueKey, Color.blue)] {
			let image = ImageRenderer(content: color.frame(width: 12, height: 12)).cgImage!
			let url = temp.appendingPathComponent("fixture-avatar.png")
			try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: url)
			let saved = await store.avatars.setLocal(key: key, from: url)
			precondition(saved)
		}
		for destination in [workspace, gmail] {
			let id = destination.id == workspace.id ? "mail" : ViewMessageID.make(account: gmail.id, message: "mail")
			let message = MessageSummary(id: id, threadId: "thread", mailboxId: "INBOX", fromName: "Creweld",
				fromEmail: "support@creweld.invalid", toDisplay: "", subject: "Test", preview: "", receivedAt: 1,
				seen: true, flagged: false, hasAttachment: false)
			let row = MessageRow(message: message, isDraft: false, isSelected: false, showsDivider: false)
				.environment(store).environment(\.messageAvatars, avatars).frame(width: 320)
			let bitmap = NSBitmapImageRep(cgImage: ImageRenderer(content: row).cgImage!)
			var redOnLeft = 0, destinationOnRight = 0
			for y in 0..<bitmap.pixelsHigh {
				for x in 0..<bitmap.pixelsWide {
					guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.9 else { continue }
					if x < 60 && color.redComponent > 0.8 && color.greenComponent < 0.4 { redOnLeft += 1 }
					let matches = destination.id == gmail.id
						? color.blueComponent > 0.8 && color.redComponent < 0.4
						: color.greenComponent > 0.5 && color.redComponent < 0.4
					if x > 260 && matches { destinationOnRight += 1 }
				}
			}
			precondition(redOnLeft > 100 && destinationOnRight > 40, "Unexpected sender or receiving avatar for \(destination.id)")
		}
		print("Verified project addresses and aliases, folder routing and rendered Workspace/Gmail row avatars.")
		verifyMessageRows(store: store, avatars: avatars)
	}

	@MainActor private static func verifyMessageRows(store: MailStore, avatars: MessageAvatarDirectory) {
		let longPreview = String(repeating: "Here is the message.\n", count: 9)
		let previews: [(body: String, filename: String?, display: String)] = [
			("", nil, ""),
			("", "", ""),
			("One line", nil, "One line"),
			(longPreview, "other.pdf", String(repeating: "Here is the message. ", count: 9).trimmingCharacters(in: .whitespaces)),
			(" \n\t", "report.pdf", "report.pdf"),
			("\u{200B}", "report.pdf", "report.pdf"),
			("<p>&nbsp;</p>", "report.pdf", "report.pdf"),
		]
		for preview in previews {
			precondition(PreviewText.forMessageList(preview.body, attachmentName: preview.filename) == preview.display)
			var message = MessageSummary(id: "preview", threadId: "thread", mailboxId: "INBOX", fromName: "Sender",
				fromEmail: "sender@example.invalid", toDisplay: "", subject: "Test", preview: preview.body, receivedAt: 1,
				seen: true, flagged: false, hasAttachment: preview.filename?.isEmpty == false, attachmentName: preview.filename)
			for width: CGFloat in [260, 420] {
				let row = MessageRow(message: message, isDraft: false, isSelected: false, showsDivider: false)
					.environment(store).environment(\.messageAvatars, avatars).frame(width: width)
				let image = ImageRenderer(content: row).cgImage!
				precondition(image.height == 76, "Unexpected height for preview '\(preview.display)' at width \(width)")
			}
			guard !preview.display.isEmpty else { continue }
			let width: CGFloat = 260
			func render(_ summary: MessageSummary) -> NSBitmapImageRep {
				let row = MessageRow(message: summary, isDraft: false, isSelected: false, showsDivider: false)
					.environment(store).environment(\.messageAvatars, avatars).frame(width: width)
				return NSBitmapImageRep(cgImage: ImageRenderer(content: row).cgImage!)
			}
			let withPreview = render(message)
			message.preview = ""
			message.attachmentName = nil
			let withoutPreview = render(message)
			let textColumns = Int(MessageRow.textInset)..<Int(width - 16)
			let previewRows = (0..<withPreview.pixelsHigh).filter { y in
				textColumns.contains { x in withPreview.colorAt(x: x, y: y) != withoutPreview.colorAt(x: x, y: y) }
			}
			guard let first = previewRows.first, let last = previewRows.last else { preconditionFailure("Preview is missing") }
			precondition(last - first < 17, "Preview spans more than one line")
		}
		print("Verified 76-point mail rows and preview text for empty, short, long, and attachment-only messages.")
	}

	@MainActor static func nativeMailbox() async throws {
		guard Bundle.main.bundleIdentifier?.hasPrefix("com.sentlu.tests.") == true,
			  let directory = ProcessInfo.processInfo.environment["SENTLU_DATA_DIR"] else { fatalError("Temporary test directory required") }
		UserDefaults.standard.set(false, forKey: "notificationsEnabled")
		precondition(!ReadingSettings.useGravatar && !UserDefaults.standard.bool(forKey: ReadingSettings.loadRemoteContentKey))
		_ = NSApplication.shared
		try await verifyMessageAvatars(in: URL(fileURLWithPath: directory))
		let credentials = TestCredentials()
		let store = MailStore(credentials: credentials)
		let url = URL(fileURLWithPath: directory).appendingPathComponent("mailflare.sqlite")
		var database: OpaquePointer?
		precondition(sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
		defer { sqlite3_close(database) }
		// The fixture writes alongside the core's outbox worker, using the same lock timeout.
		precondition(sqlite3_busy_timeout(database, 5_000) == SQLITE_OK)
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
		let lateDraft = QuickReplies.Draft(html: "Late edit", replyAll: true)
		store.keepQuickReply(lateDraft, source: pinnedReply)
		precondition(store.quickReplies.draft(for: store.quickReplyKey("1")) == nil)
		precondition(store.quickReplies.draft(for: store.quickReplyKey(pinnedReply)) == lateDraft)
		store.accountList = [secondary]
		store.keepQuickReply(.init(html: "After sign-out"), source: pinnedReply)
		precondition(store.quickReplies.draft(for: store.quickReplyKey(pinnedReply)) == lateDraft)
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
		try await verifyAccountOrder(store, primary: account, secondary: secondary, database: database)
		try verifyAccountLock(store, primary: account, secondary: secondary, credentials: credentials)
		try await verifyStartupCredentials(database: database)
		await verifySidebarGroupOrder(database: database)
		verifySidebarInboxScope(database: database)
	}

	@MainActor static func verifyComposeSender(_ store: MailStore, primary: Account, secondary: Account, database: OpaquePointer?) async throws {
		let sql = """
			INSERT INTO accounts (id,email,server_url,session_url,api_url,download_url,jmap_account_id,created_at)
			VALUES ('second','other@example.invalid','http://127.0.0.1:1','','','','second',0);
			INSERT INTO identities (account_id,id,name,email) VALUES
				('test','imap','Primary','test@example.invalid'),
				('second','imap','Secondary','other@example.invalid');
			UPDATE messages SET from_email='fixture-primary@example.invalid' WHERE account_id='test' AND id='1';
			INSERT INTO messages (account_id,id,thread_id,mailbox_id,from_email,received_at)
			VALUES ('second','sender','sender','inbox','fixture-secondary@example.invalid',0),
				('test','saved','saved','drafts','test@example.invalid',0);
			INSERT INTO mailboxes (account_id,id,name,role) VALUES ('test','drafts','Drafts','drafts');
			INSERT INTO bodies (account_id,id,html,fetched_at) VALUES ('test','saved','<p>Review</p>',0);
			INSERT INTO draft_headers (account_id,id,bcc,in_reply_to) VALUES
				('test','saved','[{"email":"blind@example.invalid"}]','parent@example.invalid');
			"""
		precondition(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(database)))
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
		let primarySuggestions = await store.suggestions("fixture", for: draft)
		precondition(primarySuggestions.map(\.email) == ["fixture-primary@example.invalid"])
		precondition(store.chooseSender(choices[1], for: &draft))
		let secondarySuggestions = await store.suggestions("fixture", for: draft)
		precondition(secondarySuggestions.map(\.email) == ["fixture-secondary@example.invalid"])
		precondition(store.composeSender(for: draft)?.identity.email == secondary.email)
		var reply = ComposeDraft()
		reply.accountID = primary.id
		reply.identityID = "imap"
		precondition(!store.chooseSender(choices[1], for: &reply))

		draft.to = "recipient@example.invalid"
		draft.subject = "Selected sending account"
		store.minimize(draft)
		store.newMessage()
		let fresh = store.compose!
		precondition(fresh.id != draft.id && store.minimizedDrafts.contains(draft))
		store.discardComposer(fresh)
		store.resumeDraft(draft.id)
		precondition(store.compose == draft)

		let previousPhase = store.phase
		store.phase = .ready
		do {
			try await store.reviewDraft("saved", accountID: primary.id)
			preconditionFailure("Review incorrectly succeeded while another composer was open")
		} catch { precondition(store.compose == draft) }

		let display = EmailAddress(name: "Doe, Jane", email: "jane+work@example.com")
		let formatted = Addresses.format([display])
		precondition(Addresses.parse(formatted) == [display])
		let quotedLocal = #""first,last"@example.com"#
		precondition(Addresses.parse(quotedLocal).first?.email == quotedLocal)
		let mixed = Addresses.List(formatted + "; user@intranet, eksik")
		precondition(mixed.addresses.map(\.email) == [display.email, "user@intranet"])
		precondition(mixed.firstInvalid() == "eksik" && mixed.firstInvalid(includingLast: false) == nil)
		precondition(Addresses.List("eksik, ").firstInvalid(includingLast: false) == "eksik")
		for invalid in ["a@@example.com", "@example.com", "name@", "first last@example.com",
						"a..b@example.com", "name <a@example.com> extra", "name@example..com"] {
			precondition(Addresses.List(invalid).firstInvalid() == invalid)
		}
		for key in [\ComposeDraft.to, \ComposeDraft.cc, \ComposeDraft.bcc] {
			var unfinished = draft
			unfinished[keyPath: key] = formatted + ", eksik"
			do {
				try store.commit(unfinished, send: true)
				preconditionFailure("Queued a message with an invalid recipient")
			} catch {
				precondition(describe(error).contains("eksik") && store.composerWrite == nil && store.compose != nil)
			}
			try store.commit(unfinished, send: false)
			precondition(store.compose == nil && store.minimizedDrafts.contains(unfinished))
			store.resumeDraft(unfinished.id)
			precondition(store.compose == unfinished)
		}
		store.compose = draft

		var broken = draft
		let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		broken.attachments = [OutgoingAttachment(filePath: missing.path, blobId: nil, name: "missing.txt", mimeType: "text/plain", size: 1)]
		try store.commit(broken, send: false)
		precondition(store.composerWrite != nil && store.compose?.id == draft.id)
		let exit = ComposeWindow()
		let failedExit = await exit.prepareForExit(store: store)
		precondition(!failedExit && store.compose == broken && store.failedComposerID == broken.id)
		try store.commit(draft, send: true)
		let queuedExit = await exit.prepareForExit(store: store)
		precondition(queuedExit && store.composerWrite == nil && store.compose == nil)
		let deadline = ContinuousClock.now + .seconds(5)
		while store.outboxes[secondary.id]?.contains(where: { $0.subject == draft.subject }) != true || store.minimizedDraft != nil {
			precondition(ContinuousClock.now < deadline, "The send did not queue under the selected account")
			try await Task.sleep(for: .milliseconds(20))
		}
		precondition(store.outboxes[primary.id]?.contains(where: { $0.subject == draft.subject }) != true)
		try await store.reviewDraft("saved", accountID: primary.id)
		let reviewed = store.compose!
		precondition(reviewed.replacesDraftID == "saved" && reviewed.accountID == primary.id)
		precondition(Addresses.parse(reviewed.bcc).map(\.email) == ["blind@example.invalid"] && reviewed.inReplyTo == "parent@example.invalid")
		try await store.reviewDraft("saved", accountID: primary.id)
		precondition(store.compose?.id == reviewed.id, "Repeated review replaced the user's editor")
		store.closeComposer(reviewed.id)
		store.phase = previousPhase
		print("Verified scoped sender suggestions, draft recovery, assistant review, queue failures and quit while queueing.")
	}

	@MainActor static func verifyAccountOrder(_ store: MailStore, primary: Account, secondary: Account, database: OpaquePointer?) async throws {
		let third = Account(id: "third", email: primary.email, displayName: "Another account", serverUrl: "imap://imap.example.invalid")
		let sql = """
			INSERT INTO accounts (id,email,server_url,session_url,api_url,download_url,jmap_account_id,created_at)
			VALUES ('third','test@example.invalid','imap://imap.example.invalid','','','','third',2);
			INSERT INTO identities (account_id,id,name,email) VALUES ('third','imap','Third','test@example.invalid');
			"""
		precondition(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(database)))
		let baseline = [primary, secondary, third]
		store.accountList = baseline
		precondition(store.displayedAccounts.map(\.id) == baseline.map(\.id))
		store.mailboxes = ["first", "second"].enumerated().flatMap { offset, id in
			[Mailbox(id: id, accountId: primary.id, name: "\(id.capitalized) <\(id)@example.invalid>", parentId: nil,
				role: nil, sortOrder: UInt32(offset), totalEmails: 0, unreadEmails: 0),
			 Mailbox(id: id + "-inbox", accountId: primary.id, name: "Inbox", parentId: id,
				role: "inbox", sortOrder: 0, totalEmails: 0, unreadEmails: 0)]
		}
		store.selectAllAccounts()
		precondition(store.moveAccount(third.id, relativeTo: primary.id, before: true))
		precondition(store.displayedAccounts.map(\.id) == [third.id, primary.id, secondary.id])
		precondition(store.sidebarGroups.map(\.account.id) == [third.id, primary.id, primary.id, secondary.id])
		precondition(store.sidebarGroups.compactMap(\.inbox?.id) == ["first", "second"])
		let groups = store.sidebarGroups.filter { $0.account.id == primary.id }
		precondition(groups.map(\.title) == ["First", "Second"])
		store.focus = groups[1].focus
		precondition(store.title == "Inbox — Second")
		precondition(store.loadView?.members == [.init(accountID: primary.id, inboxID: "second")])
		let originalMailboxes = store.mailboxes
		store.mailboxes.removeAll { $0.id == "second" || $0.parentId == "second" }
		let only = store.sidebarGroups.first { $0.account.id == primary.id }!
		precondition(only.title == "First" && only.id == groups[0].id && only.inbox == nil)
		store.focus = only.focus
		precondition(store.title == "Inbox — First")
		precondition(store.loadView?.members == [.init(accountID: primary.id, inboxID: nil)])
		store.focus = nil
		store.mailboxes = originalMailboxes
		precondition(store.accountList.map(\.id) == baseline.map(\.id) && store.account?.id == primary.id)
		precondition(!store.moveAccount(third.id, relativeTo: primary.id, before: true))
		precondition(!store.moveAccount(third.id, relativeTo: "removed", before: false))

		store.unifiedExcluded = [primary.id]
		store.selectAllAccounts()
		store.newMessage()
		let draft = store.compose!
		let senders = store.composeSenders(for: draft)
		precondition(store.inAccountDisplayOrder(senders, by: \.accountID).map(\.accountID) == [third.id, secondary.id])
		precondition(store.composeSender(for: draft)?.accountID == secondary.id, "Display order changed the fallback sender")
		store.discardComposer(draft)

		let reopened = MailStore(credentials: TestCredentials())
		let added = Account(id: "new", email: "new@example.invalid", displayName: "New", serverUrl: "imap://imap.example.invalid")
		reopened.accountList = [added, secondary, third]
		precondition(reopened.displayedAccounts.map(\.id) == [third.id, secondary.id, added.id])
		precondition(reopened.moveAccount(third.id, relativeTo: added.id, before: false))
		precondition(reopened.displayedAccounts.map(\.id) == [secondary.id, added.id, third.id])

		print("Verified persisted display order, same-address accounts, grouped inboxes and fallback sender.")
	}

	@MainActor private static func verifySidebarGroupOrder(database: OpaquePointer?) async {
		let workspace = Account(id: "mixed-workspace", email: "member@example.invalid", displayName: "Workspace", serverUrl: "http://127.0.0.1:1")
		let gmail = Account(id: "mixed-gmail", email: "gmail@example.invalid", displayName: "Gmail", serverUrl: "imap://imap.gmail.com")
		let imap = Account(id: "mixed-imap", email: "imap@example.invalid", displayName: "IMAP", serverUrl: "imap://mail.example.invalid")
		let added = Account(id: "mixed-new", email: "new@example.invalid", displayName: "New account", serverUrl: "imap://mail.example.invalid")
		let sql = """
			INSERT INTO accounts (id,email,server_url,session_url,api_url,download_url,jmap_account_id,created_at)
			VALUES ('mixed-workspace','member@example.invalid','http://127.0.0.1:1','','','','mixed-workspace',3);
			"""
		precondition(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(database)))

		func mailbox(_ id: String, name: String, order: UInt32) -> [Mailbox] {
			[Mailbox(id: id, accountId: workspace.id, name: "\(name) <\(id)@example.invalid>", parentId: nil,
				role: nil, sortOrder: order, totalEmails: 0, unreadEmails: 0),
			 Mailbox(id: id + "-inbox", accountId: workspace.id, name: "Inbox", parentId: id,
				role: "inbox", sortOrder: 0, totalEmails: 0, unreadEmails: 0)]
		}
		func groupID(_ title: String, in store: MailStore) -> String {
			guard let group = store.allSidebarGroups.first(where: { $0.title == title }) else {
				preconditionFailure("Missing sidebar group \(title)")
			}
			return group.id
		}
		let first = mailbox("project-a", name: "Project A", order: 10)
		let second = mailbox("project-b", name: "Project B", order: 20)
		let new = mailbox("project-c", name: "Project C", order: 0)
		let legacyOrder = [gmail.id, workspace.id, imap.id]
		UserDefaults.standard.set(legacyOrder, forKey: "accountDisplayOrder")
		let store = MailStore(credentials: TestCredentials())
		store.account = workspace
		store.accountList = [workspace, gmail, imap]
		store.mailboxes = second + first
		precondition(store.allSidebarGroups.map(\.title) == ["Gmail", "Project A", "Project B", "IMAP"])
		let gmailRow = groupID("Gmail", in: store)
		let imapRow = groupID("IMAP", in: store)
		let firstRow = groupID("Project A", in: store)
		let secondRow = groupID("Project B", in: store)
		precondition(store.moveSidebarGroup(gmailRow, relativeTo: firstRow, before: false))
		precondition(store.moveSidebarGroup(imapRow, relativeTo: secondRow, before: true))
		precondition(!store.moveSidebarGroup(imapRow, relativeTo: secondRow, before: true))
		let mixedOrder = [firstRow, gmailRow, imapRow, secondRow]
		precondition(store.allSidebarGroups.map(\.id) == mixedOrder)
		precondition(store.displayedAccounts.map(\.id) == legacyOrder)
		precondition(store.moveAccount(workspace.id, relativeTo: gmail.id, before: true))
		let settingsOrder = [workspace.id, gmail.id, imap.id]
		precondition(store.displayedAccounts.map(\.id) == settingsOrder)
		precondition(store.allSidebarGroups.map(\.id) == mixedOrder)

		store.activeViewID = MailStore.allAccountsID
		store.unifiedExcluded = []
		precondition(store.sidebarGroups.map(\.id) == mixedOrder)
		store.unifiedExcluded = [gmail.id]
		precondition(store.sidebarGroups.map(\.id) == [firstRow, imapRow, secondRow])
		let savedView = InboxView(name: "Selected projects", members: [
			.init(accountID: workspace.id, inboxID: "project-b"), .init(accountID: gmail.id, inboxID: nil),
		])
		store.inboxViews = [savedView]
		store.activeViewID = savedView.id
		precondition(store.sidebarGroups.map(\.id) == [gmailRow, secondRow])
		precondition(store.allSidebarGroups.map(\.id) == mixedOrder)
		store.activeViewID = nil
		precondition(store.sidebarGroups.map(\.id) == [firstRow, secondRow])

		store.mailboxes = first
		precondition(store.sidebarGroups.map(\.id) == [firstRow] && store.sidebarGroups.first?.inbox == nil)
		precondition(!store.moveSidebarGroup(imapRow, relativeTo: secondRow, before: false))
		precondition(store.moveSidebarGroup(imapRow, relativeTo: gmailRow, before: true))
		let reopened = MailStore(credentials: TestCredentials())
		reopened.account = workspace
		reopened.accountList = [added, imap, gmail, workspace]
		reopened.mailboxes = new + first + second
		let newMailboxRow = groupID("Project C", in: reopened)
		let newAccountRow = groupID("New account", in: reopened)
		let withNewRows = [firstRow, imapRow, gmailRow, secondRow, newMailboxRow, newAccountRow]
		precondition(reopened.displayedAccounts.map(\.id) == settingsOrder + [added.id])
		precondition(reopened.allSidebarGroups.map(\.id) == withNewRows)
		precondition(reopened.moveAccount(added.id, relativeTo: workspace.id, before: true))
		precondition(reopened.allSidebarGroups.map(\.id) == withNewRows)
		precondition(reopened.sidebarGroups.map(\.id) == [firstRow, secondRow, newMailboxRow])
		precondition(reopened.moveSidebarGroup(newAccountRow, relativeTo: gmailRow, before: true))
		precondition(reopened.displayedAccounts.map(\.id) == [added.id] + settingsOrder)

		reopened.account = nil
		await reopened.signOut(workspace)
		precondition(reopened.accountList.allSatisfy { $0.id != workspace.id })
		let readded = MailStore(credentials: TestCredentials())
		readded.account = workspace
		readded.accountList = [workspace, added, imap, gmail]
		readded.mailboxes = new + first + second
		precondition(readded.allSidebarGroups.map(\.id) == [imapRow, newAccountRow, gmailRow, newMailboxRow, firstRow, secondRow])
		print("Verified mixed sidebar ordering, view projections, discovery, persistence, and sign-out cleanup.")
	}

	@MainActor private static func verifySidebarInboxScope(database: OpaquePointer?) {
		let workspace = Account(id: "scope-workspace", email: "login@example.invalid", displayName: "Workspace", serverUrl: "http://127.0.0.1:1")
		let personal = Account(id: "scope-personal", email: "personal@example.invalid", displayName: "Personal", serverUrl: "imap://mail.example.invalid")
		let sql = """
			INSERT INTO accounts (id,email,server_url,session_url,api_url,download_url,jmap_account_id,created_at) VALUES
				('scope-workspace','login@example.invalid','http://127.0.0.1:1','','','','scope-workspace',4),
				('scope-personal','personal@example.invalid','imap://mail.example.invalid','','','','scope-personal',5);
			INSERT INTO mailboxes (account_id,id,name,parent_id,role,sort_order,total_emails,unread_emails) VALUES
				('scope-workspace','alpha','Alpha <alpha@example.invalid>',NULL,NULL,0,1,1),
				('scope-workspace','beta','Beta <beta@example.invalid>',NULL,NULL,1,2,2),
				('scope-workspace','alpha-inbox','Inbox','alpha','inbox',2,1,1),
				('scope-workspace','beta-inbox','Inbox','beta','inbox',3,1,1),
				('scope-workspace','beta-spam','Spam','beta','junk',5,1,1),
				('scope-personal','inbox','Inbox',NULL,'inbox',0,1,1),
				('scope-personal','spam','Spam',NULL,'junk',1,1,1);
			INSERT INTO messages (account_id,id,thread_id,mailbox_id,subject,received_at) VALUES
				('scope-workspace','a','a','alpha-inbox','Alpha inbox',30),
				('scope-workspace','b','b','beta-inbox','Beta inbox',20),
				('scope-personal','b','b','inbox','Personal inbox',10),
				('scope-workspace','d','d','beta-spam','Beta spam',50),
				('scope-personal','d','d','spam','Personal spam',40);
			"""
		precondition(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(database)))

		let store = MailStore(credentials: TestCredentials())
		store.account = workspace
		store.accountList = [workspace, personal]
		store.unifiedExcluded = []
		store.refreshMailboxes(updateDock: false)
		func expectMail(_ subjects: [String], file: StaticString = #file, line: UInt = #line) {
			let actual = store.messages.map(\.subject)
			precondition(actual == subjects && store.total == subjects.count, "\(store.title): expected \(subjects), got \(actual)", file: file, line: line)
		}

		store.selectAllAccounts()
		let combined = ["Alpha inbox", "Beta inbox", "Personal inbox"]
		expectMail(combined)
		guard let betaGroup = store.sidebarGroups.first(where: { $0.inbox?.id == "beta" }), let beta = betaGroup.inbox else {
			preconditionFailure("Beta inbox is missing from All Accounts")
		}
		store.selectedID = store.messages.first?.id
		store.multiSelection = Set(store.messages.map(\.id))
		store.openGroupItem(.allInboxes, in: betaGroup)
		expectMail(["Beta inbox"])
		precondition(store.selectedID == nil && store.multiSelection.isEmpty)
		precondition(store.title == "Inbox — Beta" && store.scopeTitle == MailStore.allAccountsTitle)
		precondition(store.unreadCount(for: .allInboxes) == 3 && store.unreadCount(for: .allJunk) == 2)
		precondition(store.unreadCount(accountID: workspace.id, inbox: beta) == 1)
		store.openTopItem(.allInboxes)
		expectMail(combined)

		let view = InboxView(name: "Selected inboxes", members: [
			.init(accountID: workspace.id, inboxID: beta.id), .init(accountID: personal.id, inboxID: nil),
		])
		store.inboxViews = [view]
		store.selectView(view.id)
		guard let personalGroup = store.sidebarGroups.first(where: { $0.account.id == personal.id }) else {
			preconditionFailure("Personal inbox is missing from the custom view")
		}
		store.openGroupItem(.allInboxes, in: personalGroup)
		expectMail(["Personal inbox"])
		precondition(store.scopeTitle == view.name)
		store.openTopItem(.allInboxes)
		expectMail(["Beta inbox", "Personal inbox"])
		store.openTopItem(.allJunk)
		expectMail(["Beta spam", "Personal spam"])

		store.selectedID = store.messages.last?.id
		store.multiSelection = Set(store.messages.map(\.id))
		store.selectInbox(beta, accountID: workspace.id)
		precondition(store.selectedID == nil && store.multiSelection.isEmpty)
		store.openTopItem(.allJunk)
		expectMail(["Beta spam"])
		precondition(store.scopeTitle == "Beta" && store.title == "Spam — Beta")
		precondition(store.unreadCount(for: .allInboxes) == 1 && store.unreadCount(for: .allJunk) == 1)
		store.openTopItem(.allInboxes)
		expectMail(["Beta inbox"])
		guard let alpha = store.inboxAddresses.first(where: { $0.id == "alpha" }) else {
			preconditionFailure("Alpha inbox is missing from the Workspace")
		}
		store.selectInbox(alpha, accountID: workspace.id)
		store.openTopItem(.allJunk)
		expectMail([])
		precondition(store.scopeTitle == "Alpha" && store.unreadCount(for: .allJunk) == 0)
		print("Verified inbox focus, combined and custom views, and mailbox-scoped Spam and unread counts.")
	}

	@MainActor static func finish(_ store: MailStore) async throws {
		let deadline = ContinuousClock.now + .seconds(5)
		while store.filtering {
			precondition(ContinuousClock.now < deadline, "Timed out reading local mail")
			try await Task.sleep(for: .milliseconds(10))
		}
	}

	@MainActor private static func verifyStartupCredentials(database: OpaquePointer?) async throws {
		let sql = """
			INSERT INTO accounts (id,email,server_url,session_url,api_url,download_url,jmap_account_id,created_at)
			VALUES ('healthy','a@example.invalid','http://127.0.0.1:1','','','','a',1),
				('missing','b@example.invalid','http://127.0.0.1:1','','','','b',2),
				('unavailable','c@example.invalid','http://127.0.0.1:1','','','','c',3);
			INSERT INTO mailboxes (account_id,id,name,role,total_emails,unread_emails)
			SELECT id, 'inbox', 'Inbox', 'inbox', 1, 1 FROM accounts WHERE id IN ('healthy', 'missing', 'unavailable');
			"""
		precondition(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(database)))
		UserDefaults.standard.set("healthy", forKey: "lastAccountID")
		let credentials = TestCredentials()
		_ = credentials.save(accountId: "healthy", secret: "fixture")
		_ = credentials.save(accountId: "unavailable", secret: "fixture")
		credentials.setUnavailable("unavailable", true)
		let reopened = MailStore(credentials: credentials)
		await reopened.restore()
		guard let core = reopened.mailCore else { preconditionFailure() }
		precondition(reopened.phase == .ready && reopened.account?.id == "healthy")
		precondition(reopened.availableAccounts.map(\.id) == ["healthy"])
		precondition(reopened.allAccountsView.accountIDs == ["healthy"])
		precondition(core.accountRequiresSignIn(accountId: "missing"))
		precondition(!core.accountRequiresSignIn(accountId: "unavailable"))
		do {
			_ = try core.mailboxes(accountId: "unavailable")
			preconditionFailure("Cached mailbox was available before the keychain read succeeded")
		} catch CoreError.Storage {}
		precondition(reopened.unavailableKeychains == ["unavailable"])
		credentials.setUnavailable("unavailable", false)
		reopened.retryKeychainAccess()
		precondition(Set(reopened.availableAccounts.map(\.id)) == ["healthy", "unavailable"])
		precondition(reopened.unavailableKeychains.isEmpty && reopened.account?.id == "healthy")
		let mailboxes = try core.mailboxes(accountId: "unavailable")
		precondition(mailboxes.map(\.id) == ["inbox"])
		print("Verified all startup credentials and recovery after temporary keychain unavailability.")
	}

	@MainActor private static func verifyAccountLock(_ store: MailStore, primary: Account, secondary: Account, credentials: TestCredentials) throws {
		guard let core = store.mailCore else { preconditionFailure() }
		let third = store.accountList.first { $0.id == "third" }!
		store.phase = .ready
		store.account = secondary
		store.unifiedExcluded = []
		store.selectAllAccounts()
		let hidden = store.allAccountsView.members.first { $0.accountID == primary.id }
		precondition(hidden != nil)
		credentials.delete(accountId: primary.id)
		_ = try core.checkSavedCredential(accountId: primary.id)
		store.handle(.authenticationRequired(accountId: primary.id))
		precondition(store.lockedAccounts == [primary.id])
		precondition(store.phase == .ready && store.account?.id == secondary.id)
		precondition(store.allAccountsView.accountIDs == [secondary.id, third.id])
		precondition(store.mailboxes(of: primary.id).isEmpty && store.identities(forAccount: primary.id).isEmpty)
		let oldID = ViewMessageID.make(account: primary.id, message: "1")
		store.select(oldID)
		precondition(store.selectedID == nil && store.detail == nil)
		var draft = ComposeDraft()
		draft.accountID = secondary.id
		draft.senderAccountIDs = [primary.id, secondary.id, third.id]
		precondition(store.composeSenders(for: draft).allSatisfy { $0.accountID != primary.id })

		credentials.delete(accountId: secondary.id)
		_ = try core.checkSavedCredential(accountId: secondary.id)
		store.handle(.authenticationRequired(accountId: secondary.id))
		precondition(store.phase == .ready && store.account?.id == third.id)
		precondition(store.allAccountsView.accountIDs == [third.id])
		credentials.delete(accountId: third.id)
		_ = try core.checkSavedCredential(accountId: third.id)
		store.handle(.authenticationRequired(accountId: third.id))
		precondition(store.phase == .signedOut && store.reauthenticationAccount?.id == third.id)
		precondition(store.accountList.count == 3 && store.messages.isEmpty)
		print("Verified background and active account locks, cached reader dismissal, sender filtering, and independent account fallback.")
	}
}
