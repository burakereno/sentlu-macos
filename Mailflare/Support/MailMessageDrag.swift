import MailflareCore
import SwiftUI
import UniformTypeIdentifiers

/// Only an opaque token crosses the pasteboard. Message identities stay within the originating store.
struct MailMessageDrag {
	static let type = UTType(exportedAs: "com.sentlu.mail-message-selection", conformingTo: .data)
	let token = UUID()
	let rows: [Row]
	struct Row: Equatable {
		let qualifiedID: String
		let account: String
		let mailbox: String
	}
}

enum MailDropTarget {
	case archive(account: String?, inbox: String?)
	case folder(Mailbox)
}

extension MailStore {
	func dragProvider(for id: String) -> NSItemProvider {
		let ids = Set(actionIDs(for: id))
		let rows = actionSummaries(for: ids).map(dragRow)
		let drag = MailMessageDrag(rows: rows)
		draggedMessages = drag
		let provider = NSItemProvider()
		let token = Data(drag.token.uuidString.utf8)
		provider.registerDataRepresentation(forTypeIdentifier: MailMessageDrag.type.identifier, visibility: .ownProcess) { completion in
			completion(token, nil)
			return nil
		}
		return provider
	}

	private func dragRow(_ message: MessageSummary) -> MailMessageDrag.Row {
		let id = qualifiedID(message.id)
		return .init(qualifiedID: id, account: ViewMessageID.split(id).account ?? "", mailbox: message.mailboxId)
	}

	func accepts(_ drag: MailMessageDrag, at target: MailDropTarget) -> Bool {
		guard !drag.rows.isEmpty else { return false }
		let grouped = Dictionary(grouping: drag.rows, by: \.account)
		var changes = false
		for (account, rows) in grouped {
			let boxes = mailboxes(of: account)
			let byID = Dictionary(uniqueKeysWithValues: boxes.map { ($0.id, $0) })
			let sources = Set(rows.map(\.mailbox))
			guard sources.allSatisfy({ byID[$0] != nil }) else { return false }
			switch target {
			case let .archive(scope, inbox):
				guard scope == nil || scope == account else { return false }
				for id in sources {
					guard let source = byID[id], inbox == nil || (source.parentId ?? id) == inbox,
						  let archive = Self.destination(forRole: "archive", source: source, in: boxes) else { return false }
					if id != archive.id { changes = true }
				}
			case .folder(let box):
				guard box.accountId == account, let live = byID[box.id], live.role == nil, !Self.isPending(live) else { return false }
				let roots = Set(Self.addressMailboxes(in: boxes).map(\.id))
				if !roots.isEmpty {
					guard let root = live.parentId, roots.contains(root),
						  sources.allSatisfy({ byID[$0]?.parentId == root }) else { return false }
				}
				if sources.contains(where: { $0 != box.id }) { changes = true }
			}
		}
		return changes
	}

	@discardableResult
	func finishDrag(token: UUID, at target: MailDropTarget) -> Bool {
		guard let drag = draggedMessages, drag.token == token else { return false }
		draggedMessages = nil
		guard accepts(drag, at: target) else { return false }
		let wanted = Dictionary(uniqueKeysWithValues: drag.rows.map { ($0.qualifiedID, $0) })
		let selectedIDs = Set(drag.rows.map { row in activeViewID == nil ? ViewMessageID.split(row.qualifiedID).message : row.qualifiedID })
		let listed = Set(messages.map(\.id))
		let index = inboxConversations
		guard selectedIDs.allSatisfy({ listed.contains($0) || index?.rowIDs[$0] != nil }) else { return false }
		let ids = actionSummaries(for: selectedIDs).compactMap { message -> String? in
			let row = dragRow(message)
			return wanted[row.qualifiedID] == row ? message.id : nil
		}
		guard ids.count == drag.rows.count else { return false }
		switch target {
		case .archive:
			archive(ids: ids)
		case .folder(let box):
			if folderSupport(accountID: box.accountId)?.noun == "label" { applyLabel(ids: ids, to: box) }
			else { move(ids: ids, to: box) }
		}
		return true
	}
}

private struct MailDrop: DropDelegate {
	let store: MailStore
	let target: MailDropTarget
	@Binding var highlighted: Bool

	func validateDrop(info: DropInfo) -> Bool {
		guard info.hasItemsConforming(to: [MailMessageDrag.type]), let drag = store.draggedMessages else { return false }
		return store.accepts(drag, at: target)
	}
	func dropEntered(info: DropInfo) { highlighted = validateDrop(info: info) }
	func dropExited(info: DropInfo) { highlighted = false }
	func dropUpdated(info: DropInfo) -> DropProposal? {
		if case .folder(let box) = target, store.folderSupport(accountID: box.accountId)?.noun == "label" { return DropProposal(operation: .copy) }
		return DropProposal(operation: .move)
	}
	func performDrop(info: DropInfo) -> Bool {
		highlighted = false
		guard validateDrop(info: info), let provider = info.itemProviders(for: [MailMessageDrag.type]).first else { return false }
		provider.loadDataRepresentation(forTypeIdentifier: MailMessageDrag.type.identifier) { data, _ in
			guard let data, let token = UUID(uuidString: String(decoding: data, as: UTF8.self)) else { return }
			Task { @MainActor in store.finishDrag(token: token, at: target) }
		}
		return true
	}
}

struct SidebarMailDrop: ViewModifier {
	@Environment(MailStore.self) private var store
	let target: MailDropTarget?
	@State private var highlighted = false
	func body(content: Content) -> some View {
		if let target {
			content
				.overlay { RoundedRectangle(cornerRadius: 8).stroke(highlighted ? Color.accentColor : .clear, lineWidth: 2).allowsHitTesting(false) }
				.onDrop(of: [MailMessageDrag.type], delegate: MailDrop(store: store, target: target, highlighted: $highlighted))
		} else { content }
	}
}
