import Foundation
import MailflareCore

enum SidebarItem: Hashable {
	case allInboxes, vips, flagged, remindMe, allDrafts, allSent
	case allJunk, allTrash, allArchive
	case smartToday
	/// A tab the user made, by its id (see `CustomTab`).
	case customTab(String)
	case mailbox(String)
}

extension MessageSummary: Identifiable {
	var date: Date { Date(timeIntervalSince1970: TimeInterval(receivedAt)) }
	var senderDisplay: String { fromName.isEmpty ? fromEmail : fromName }
	var sender: EmailAddress { EmailAddress(name: fromName.isEmpty ? nil : fromName, email: fromEmail) }
}

extension Mailbox: Identifiable {
	/// An inbox's label without its address: the display name from "Name <me@example.com>",
	/// or the part before the @ when there is none.
	/// The address in "Name <me@example.com>", or the whole name when there are no brackets.
	var inboxEmail: String {
		if let open = name.firstIndex(of: "<"), let close = name.lastIndex(of: ">"), open < close {
			return String(name[name.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
		}
		return name.trimmingCharacters(in: .whitespaces)
	}

	var inboxLabel: String {
		if let open = name.firstIndex(of: "<") {
			let display = name[..<open].trimmingCharacters(in: .whitespaces)
			if !display.isEmpty { return display }
		}
		let bare = name.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
		return bare.split(separator: "@", maxSplits: 1).first.map(String.init) ?? bare
	}

	/// Mailflare's top-level mailbox per address holds all of its mail; only its children hold messages directly.
	var isAccount: Bool { parentId == nil && role == nil }
}

extension Identity: Identifiable {}

extension Account: Identifiable {
	/// The server's name for the account; its address when the name is just the address.
	var shownName: String {
		displayName.contains("@") ? (displayName.split(separator: "@").first.map(String.init) ?? displayName) : displayName
	}
}

extension EmailAddress: Hashable, Identifiable {
	public var id: String { email }
	var display: String { (name?.isEmpty == false ? name : nil) ?? email }
	var initials: String {
		let parts = display.split(whereSeparator: { " .@".contains($0) }).prefix(2)
		return parts.compactMap(\.first).map { String($0).uppercased() }.joined()
	}
	/// `Name <a@b>` for the To field.
	var formatted: String { name?.isEmpty == false ? "\(name!) <\(email)>" : email }
}

extension Attachment: Identifiable {
	public var id: String { blobId }
	var displayName: String { name ?? "attachment" }
}

struct ComposeDraft: Identifiable, Codable, Equatable {
	var id = UUID()
	/// The composer's heading: what kind of message this is, which the subject never changes.
	var title = "New Message"
	var identityID: String?
	var to = ""
	var cc = ""
	var bcc = ""
	var subject = ""
	/// The editable part of the message, as HTML.
	var body = ""
	var automaticSignature: String?
	/// The quoted original of a reply or forward: shown folded, and appended below the body on send.
	var quotedHTML = ""
	var inReplyTo: String?
	var references: [String] = []
	var attachments: [OutgoingAttachment] = []
	var replacesDraftID: String?
	/// The account the message is written in; nil is the account in view.
	var accountID: String?
	/// A new message in a combined view can use a sender from any of these accounts.
	var senderAccountIDs: [String]?
	/// The delivery account, when a sender has been picked. The local draft stays on its original shelf.
	var senderAccountID: String?

	var invalidRecipient: (field: String, value: String)? {
		for (field, text) in [("To", to), ("Cc", cc), ("Bcc", bcc)] {
			if let invalid = Addresses.List(text).firstInvalid() { return (field, invalid) }
		}
		return nil
	}

	func hasEditedHeaders(since original: Self) -> Bool {
		to != original.to || cc != original.cc || bcc != original.bcc || subject != original.subject
			|| identityID != original.identityID || senderAccountID != original.senderAccountID
			|| attachments != original.attachments
	}
}

extension OutgoingAttachment: @retroactive Codable {
	private enum CodingKeys: String, CodingKey { case filePath, blobId, name, mimeType, size }
	public init(from decoder: Decoder) throws {
		let values = try decoder.container(keyedBy: CodingKeys.self)
		self.init(filePath: try values.decodeIfPresent(String.self, forKey: .filePath),
				  blobId: try values.decodeIfPresent(String.self, forKey: .blobId),
				  name: try values.decode(String.self, forKey: .name),
				  mimeType: try values.decode(String.self, forKey: .mimeType),
				  size: try values.decode(UInt64.self, forKey: .size))
	}
	public func encode(to encoder: Encoder) throws {
		var values = encoder.container(keyedBy: CodingKeys.self)
		try values.encodeIfPresent(filePath, forKey: .filePath)
		try values.encodeIfPresent(blobId, forKey: .blobId)
		try values.encode(name, forKey: .name)
		try values.encode(mimeType, forKey: .mimeType)
		try values.encode(size, forKey: .size)
	}
}

extension OutgoingAttachment: Identifiable {
	public var id: String { (filePath ?? blobId ?? "") + name }
}

enum SignInOutcome {
	case signedIn
	case needsCode(challenge: String, serverURL: String)
}

enum Addresses {
	/// Keep the last entry even when empty so suggestions and validation agree about the current edit.
	struct List {
		let entries: [Substring]

		init(_ text: String) {
			var quoted = false
			var escaped = false
			entries = text.split(omittingEmptySubsequences: false) { character in
				if escaped { escaped = false; return false }
				if quoted && character == "\\" { escaped = true; return false }
				if character == "\"" { quoted.toggle(); return false }
				return !quoted && (character == "," || character == ";" || character.isNewline)
			}
		}

		var addresses: [EmailAddress] { entries.compactMap(Addresses.address) }

		func firstInvalid(includingLast: Bool = true) -> String? {
			let candidates = includingLast ? entries[...] : entries.dropLast()
			for entry in candidates {
				let value = entry.trimmingCharacters(in: .whitespacesAndNewlines)
				if !value.isEmpty && Addresses.address(entry) == nil { return value }
			}
			return nil
		}
	}

	// Dot-atom or quoted local part, with a DNS name or domain literal. Internal
	// domains, plus tags, and international addresses are valid composer input.
	private static let mailbox: NSRegularExpression = {
		let atom = #"[\p{L}\p{M}\p{N}!#$%&'*+/=?^_`{|}~-]+"#
		let quoted = #""(?:[^"\\\p{Cc}]|\\[^\p{Cc}])*""#
		let label = #"[\p{L}\p{N}](?:[\p{L}\p{M}\p{N}-]*[\p{L}\p{M}\p{N}])?"#
		let literal = #"\[(?:[Ii][Pp][Vv]6:)?[0-9A-Fa-f:.]+\]"#
		let pattern = #"\A(?:\#(atom)(?:\.\#(atom))*|\#(quoted))@(?:\#(label)(?:\.\#(label))*|\#(literal))\z"#
		return try! NSRegularExpression(pattern: pattern)
	}()

	private static func address(_ part: Substring) -> EmailAddress? {
		let text = part.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !text.isEmpty, text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
		var email = text
		var name: String?
		if text.last == ">", let open = text.lastIndex(of: "<") {
			let prefix = text[..<open].trimmingCharacters(in: .whitespaces)
			email = text[text.index(after: open)..<text.index(before: text.endIndex)].trimmingCharacters(in: .whitespaces)
			if prefix.hasPrefix("\"") {
				guard prefix.count >= 2, prefix.hasSuffix("\"") else { return nil }
				name = String(prefix.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
			} else {
				guard !prefix.contains(where: { "<>\"@".contains($0) }) else { return nil }
				name = prefix.isEmpty ? nil : prefix
			}
		}
		guard mailbox.firstMatch(in: email, range: NSRange(email.startIndex..., in: email)) != nil else { return nil }
		return EmailAddress(name: name, email: email)
	}

	static func parse(_ field: String) -> [EmailAddress] { List(field).addresses }

	static func format(_ list: [EmailAddress]) -> String {
		list.map { address in
			guard let name = address.name, name.contains(where: { ",;<>@\"\\".contains($0) }) else { return address.formatted }
			let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
			return "\"\(escaped)\" <\(address.email)>"
		}.joined(separator: ", ")
	}
}

func describe(_ error: Error) -> String {
	if let e = error as? CoreError {
		switch e {
		case .Auth(let m), .Discovery(let m), .Network(let m), .Server(let m),
			 .Storage(let m), .NotFound(let m), .InvalidInput(let m): return m
		}
	}
	return error.localizedDescription
}


/// Dates and times in the user's own locale and clock style (12 or 24 hour), always with the time.
enum MailDate {
	/// List rows: just the time for today's mail, otherwise the date and the time.
	static func list(_ date: Date) -> String {
		if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
		if Calendar.current.isDate(date, equalTo: .now, toGranularity: .year) {
			return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
		}
		return date.formatted(.dateTime.year().month(.abbreviated).day().hour().minute())
	}

	/// The reader: the full date with the time.
	static func full(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }
}

struct Toast: Identifiable, Equatable {
	let id = UUID()
	var title: String
	var detail: String
	var icon: AppIcon
	var isProgress: Bool
}
