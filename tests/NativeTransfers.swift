import AppKit
import CryptoKit
import MailflareCore
import SQLite3
import SwiftUI
import UniformTypeIdentifiers
@testable import Sentlu

private final class FixtureCredentials: CredentialStore, @unchecked Sendable {
	func load(accountId: String) -> String? { "local-fixture" }
	func save(accountId: String, secret: String) -> Bool { false }
	func delete(accountId: String) {}
}

@main
enum NativeTransferTests {
	@MainActor static func main() async throws {
		guard Bundle.main.bundleIdentifier?.hasPrefix("com.sentlu.tests.") == true,
			  let path = ProcessInfo.processInfo.environment["SENTLU_DATA_DIR"] else { fatalError("Use an isolated test profile") }
		_ = NSApplication.shared
		let base = URL(fileURLWithPath: path, isDirectory: true)
		let store = MailStore(credentials: FixtureCredentials())
		var db: OpaquePointer?
		precondition(sqlite3_open_v2(base.appendingPathComponent("mailflare.sqlite").path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
		defer { sqlite3_close(db) }
		let sql = """
			INSERT INTO accounts (id,email,server_url,session_url,api_url,download_url,jmap_account_id,created_at)
			SELECT id, id||'@gmail.com','http://127.0.0.1:1','','','','server',0 FROM (SELECT 'A' AS id UNION ALL SELECT 'B');
			INSERT INTO mailboxes (account_id,id,name,role,parent_id)
			SELECT accounts.id, b.id, b.id, b.role, b.parent FROM accounts CROSS JOIN (
				SELECT 'work' AS id, NULL AS role, NULL AS parent UNION ALL SELECT 'other',NULL,NULL UNION ALL
				SELECT 'in','inbox','work' UNION ALL SELECT 'elsewhere','inbox','other' UNION ALL
				SELECT 'archive','archive','work' UNION ALL SELECT 'project',NULL,'work') b;
			INSERT INTO messages(account_id,id,thread_id,mailbox_id,subject,received_at,seen)
			SELECT id, 'same', 'same','in','Test',100,1 FROM accounts;
			INSERT INTO messages(account_id,id,thread_id,mailbox_id,subject,received_at,seen)
			VALUES('A','second','second','elsewhere','Shared inbox',90,1);
			"""
		guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { fatalError(String(cString: sqlite3_errmsg(db))) }
		let accounts = ["A", "B"].map { Account(id: $0, email: $0 + "@gmail.com", displayName: $0, serverUrl: "http://127.0.0.1:1") }
		verifyAccountDragPreview(accounts)
		store.accountList = accounts
		let boxes = store.mailboxes(of: "A")
		store.account = accounts[0]; store.mailboxes = boxes
		store.sidebar = .allInboxes
		store.reload()
		precondition(!store.isGmail, "A Workspace login address must not determine mailbox semantics")
		let project = boxes.first { $0.id == "project" }!
		let foreign = store.mailboxes(of: "B").first { $0.id == "project" }!
		store.multiSelection = ["same", "second"]
		let provider = store.dragProvider(for: "same")
		guard let mixed = store.draggedMessages else { fatalError("Missing drag") }
		let typeID = MailMessageDrag.type.identifier
		let declarations = Bundle.main.object(forInfoDictionaryKey: "UTExportedTypeDeclarations") as? [[String: Any]] ?? []
		precondition(declarations.contains { $0["UTTypeIdentifier"] as? String == typeID && ($0["UTTypeConformsTo"] as? [String])?.contains("public.data") == true })
		precondition(MailMessageDrag.type.conforms(to: .data))
		precondition(provider.registeredTypeIdentifiers == [typeID])
		precondition(!store.accepts(mixed, at: .folder(project)))
		precondition(!store.accepts(mixed, at: .folder(foreign)))
		precondition(!store.accepts(mixed, at: .archive(account: "A", inbox: "work")))
		store.multiSelection = []
		let single = store.dragProvider(for: "same")
		let token: UUID = try await withCheckedThrowingContinuation { continuation in
			single.loadDataRepresentation(forTypeIdentifier: MailMessageDrag.type.identifier) { data, error in
				if let data, let uuid = UUID(uuidString: String(decoding: data, as: UTF8.self)) { continuation.resume(returning: uuid) }
				else { continuation.resume(throwing: error ?? CocoaError(.fileReadCorruptFile)) }
			}
		}
		precondition(!store.finishDrag(token: mixed.token, at: .folder(project)))
		precondition(store.finishDrag(token: token, at: .folder(project)))
		precondition(!store.finishDrag(token: token, at: .folder(project)))
		store.sidebar = .mailbox("project"); store.reload()
		precondition(store.messages.map(\.id) == ["same"])
		_ = store.dragProvider(for: "same")
		precondition(store.finishDrag(token: store.draggedMessages!.token, at: .archive(account: "A", inbox: "work")))
		store.sidebar = .allArchive; store.reload()
		precondition(store.messages.map(\.id) == ["same"])

		let attachment = Attachment(blobId: "identical", name: "invoice.txt", mimeType: "text/plain", size: 1)
		for account in accounts {
			let key = SHA256.hash(data: Data(attachment.blobId.utf8)).map { String(format: "%02x", $0) }.joined()
			let dir = base.appendingPathComponent("attachments-v2").appendingPathComponent(account.id).appendingPathComponent(key)
			try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
			try Data(account.id.utf8).write(to: dir.appendingPathComponent("invoice.txt"))
		}
		let source = ViewMessageID.make(account: "B", message: "same")
		async let first = store.attachmentURL(attachment, source: source)
		async let second = store.attachmentURL(attachment, source: source)
		let urls = try await (first, second)
		let contents = try Data(contentsOf: urls.0)
		precondition(contents == Data("B".utf8) && urls.0 == urls.1)
		let a = try await store.attachmentURL(attachment, source: ViewMessageID.make(account: "A", message: "same"))
		precondition(a != urls.0)
		let pathName = Attachment(blobId: "blob", name: "../../bad/name:part.txt", mimeType: "text/plain", size: 1)
		precondition(!ReceivedFile.name(pathName).contains("/") && !ReceivedFile.name(pathName).contains(":"))

		let promise = AttachmentFilePromise(attachment: attachment) { try await store.attachmentURL(attachment, source: source) }
		let destination = base.appendingPathComponent("Invoice exported to Finder.txt")
		precondition(promise.filePromiseProvider(promise, fileNameForType: promise.fileType) == "invoice.txt")
		precondition(UTType(promise.fileType)?.conforms(to: .text) == true)
		try await write(promise, to: destination)
		let exported = try Data(contentsOf: destination)
		precondition(exported == contents)
		do { try await write(promise, to: destination); fatalError("A file promise overwrote an existing file") } catch {}
		try ReceivedFile.save(a, to: destination)
		let replaced = try Data(contentsOf: destination)
		precondition(replaced == Data("A".utf8))
		do { try ReceivedFile.save(base.appendingPathComponent("missing"), to: destination); fatalError("Copied missing source") } catch {}
		let preserved = try Data(contentsOf: destination)
		precondition(preserved == replaced)
		print("Verified account-scoped drag, stale drop rejection, folder and archive moves, preview file resolution, and Finder file promises.")
	}

	@MainActor static func verifyAccountDragPreview(_ accounts: [Account]) {
		let list = AccountOrderList(accounts: accounts, name: { $0.id }, move: { _, _, _ in
			preconditionFailure("A drag preview must not save the account order")
		}, row: { Text($0.id) })
		let coordinator = list.makeCoordinator()
		let table = AccountOrderList<Account, Text>.DragTable(frame: NSRect(x: 0, y: 0, width: 400, height: 116))
		table.rowHeight = 58
		table.intercellSpacing = .zero
		table.addTableColumn(NSTableColumn(identifier: .init("accounts")))
		table.dataSource = coordinator
		table.delegate = coordinator
		table.reloadData()
		let top = table.rect(ofRow: 0).midY
		let bottom = table.rect(ofRow: 1).midY
		guard let firstCell = table.view(atColumn: 0, row: 0, makeIfNecessary: true),
			  let item = coordinator.tableView(table, pasteboardWriterForRow: 1) else { fatalError("Missing test rows") }
		let info = AccountDragInfo(source: table)
		defer { info.draggingPasteboard.releaseGlobally() }
		precondition(info.draggingPasteboard.writeObjects([item]))
		info.draggingLocation = table.convert(NSPoint(x: 20, y: bottom), to: nil)
		precondition(table.draggingEntered(info) == .move)
		for _ in 0..<2 {
			info.draggingLocation = table.convert(NSPoint(x: 20, y: top), to: nil)
			precondition(table.draggingUpdated(info) == .move && table.row(for: firstCell) == 1,
						 "Upper account must move down before release")
			info.draggingLocation = table.convert(NSPoint(x: 20, y: bottom), to: nil)
			precondition(table.draggingUpdated(info) == .move && table.row(for: firstCell) == 0,
						 "Returning to the source row must move the other account back before release")
		}
		precondition(table.prepareForDragOperation(info) && table.performDragOperation(info))
	}

	static func write(_ promise: AttachmentFilePromise, to url: URL) async throws {
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
			promise.filePromiseProvider(promise, writePromiseTo: url) { error in
				if let error { continuation.resume(throwing: error) } else { continuation.resume() }
			}
		}
	}
}

@MainActor
private final class AccountDragInfo: NSObject, NSDraggingInfo {
	let draggingPasteboard = NSPasteboard.withUniqueName()
	let draggingSource: Any?
	var draggingLocation = NSPoint.zero
	var draggingFormation = NSDraggingFormation.none
	var animatesToDestination = false
	var numberOfValidItemsForDrop = 1
	let draggingSourceOperationMask = NSDragOperation.move
	let draggingSequenceNumber = 1
	let springLoadingHighlight = NSSpringLoadingHighlight.none
	var draggingDestinationWindow: NSWindow? { (draggingSource as? NSView)?.window }
	var draggedImageLocation: NSPoint { draggingLocation }
	nonisolated var draggedImage: NSImage? { nil }

	init(source: NSTableView) { draggingSource = source }

	func slideDraggedImage(to screenPoint: NSPoint) {}
	func resetSpringLoading() {}
	func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
								searchOptions: [NSPasteboard.ReadingOptionKey: Any],
								using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
