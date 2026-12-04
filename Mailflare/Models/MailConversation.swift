import Foundation
import MailflareCore

/// The inbox row stays anchored to an inbox message, even when the most recent reply is in Sent.
struct InboxConversations {
	var rows: [MessageSummary] = []
	private(set) var threads: [String: [ConversationMember]] = [:]
	private(set) var rowIDs: [String: String] = [:]

	mutating func add(_ inbox: [MessageSummary], members: [ConversationMember]) {
		let byThread = Dictionary(grouping: members, by: { $0.summary.threadId })
		for message in inbox where rowIDs[message.id] == nil {
			rows.append(message)
			guard !message.threadId.isEmpty, let thread = byThread[message.threadId], thread.count > 1,
				  thread.contains(where: { $0.summary.id == message.id }) else { continue }
			threads[message.id] = thread
			for member in thread { rowIDs[member.summary.id] = message.id }
		}
	}

	func members(for id: String) -> [ConversationMember] {
		rowIDs[id].flatMap { threads[$0] } ?? []
	}

	func latest(_ row: MessageSummary) -> MessageSummary { threads[row.id]?.last?.summary ?? row }

	mutating func sortRows() {
		let threads = threads
		rows.sort {
			let lhs = threads[$0.id]?.last?.summary ?? $0
			let rhs = threads[$1.id]?.last?.summary ?? $1
			return lhs.receivedAt == rhs.receivedAt ? lhs.id < rhs.id : lhs.receivedAt > rhs.receivedAt
		}
	}
}

extension Array where Element == ConversationMember {
	/// Keep the title stable while opening replies, including a reply to a subjectless email.
	var conversationSubject: String {
		guard var subject = first?.summary.subject.trimmingCharacters(in: .whitespacesAndNewlines) else { return "" }
		while subject.lowercased().hasPrefix("re:") {
			subject = String(subject.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
		}
		return subject
	}
}
