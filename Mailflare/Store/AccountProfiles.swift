import Foundation
import MailflareCore
import Observation

/// Workspace stores signatures by sending identity. Other servers retain the account profile.
@MainActor
@Observable
final class AccountProfiles {
	static let defaultSignature = "Sent from Sentlu for Mac"

	private struct Entry: Codable {
		var name: String?
		var signature: String?
		var workspaceProfileName: String?
	}

	/// What the server reported for an account.
	struct Remote: Equatable {
		var name = ""
		var signature = ""
		/// Whether the server accepted an edit last time (nil until one was tried).
		var editable: Bool?
		var identityID: String?
	}

	struct Sender: Identifiable, Equatable, Codable {
		let id: String
		let email: String
		let editable: Bool
		let inherited: String
		let value: String?

		var effective: String { value ?? inherited }
	}

	private(set) var senders: [String: [Sender]]
	private let credentials: any CredentialStore
	@ObservationIgnored private var pending: [String: Task<Void, Never>] = [:]
	private static let sendersKey = "workspaceSenderSignatures"
	private var entries: [String: Entry]
	private(set) var remote: [String: Remote] = [:]
	@ObservationIgnored private var fetched: Set<String> = []
	@ObservationIgnored private var generation: [String: Int] = [:]

	private static let defaultsKey = "accountProfiles"

	init(credentials: any CredentialStore = KeychainCredentialStore()) {
		self.credentials = credentials
		senders = UserDefaults.standard.data(forKey: Self.sendersKey).flatMap {
			try? JSONDecoder().decode([String: [Sender]].self, from: $0)
		} ?? [:]
		if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
		   let saved = try? JSONDecoder().decode([String: Entry].self, from: data) { entries = saved } else { entries = [:] }
	}

	// MARK: Reading

	func workspaceManagesName(_ account: Account) -> Bool {
		MailProviders.provider(for: account).kind == .sentlu || entries[account.id]?.workspaceProfileName != nil || senders[account.id] != nil
	}

	func name(for account: Account) -> String? {
		let entry = entries[account.id]
		return workspaceManagesName(account) ? entry?.workspaceProfileName : entry?.name
	}

	/// The signature in effect: set here, else the server's, else the default.
	func signature(_ accountID: String) -> String {
		if let own = entries[accountID]?.signature, !own.isEmpty { return own }
		if let theirs = remote[accountID]?.signature.trimmingCharacters(in: .whitespacesAndNewlines), !theirs.isEmpty { return theirs }
		return Self.defaultSignature
	}

	/// Whether a signature was set, here or on the server (otherwise the default applies).
	func hasSignature(_ accountID: String) -> Bool { signature(accountID) != Self.defaultSignature }

	/// The signature as a composer block: a gap, then the lines.
	func signatureHTML(_ accountID: String, identityID: String? = nil) -> String {
		let sender = senders[accountID]?.first { $0.id == identityID }
		let value = sender?.effective ?? (senders[accountID] == nil ? signature(accountID) : "")
		guard !value.isEmpty else { return "" }
		if sender != nil, value.range(of: #"</?[a-z][a-z0-9]*[\s>/]"#, options: [.regularExpression, .caseInsensitive]) != nil {
			return "<div data-mailflare-signature=\"1\"><br><br>" + ComposerEditor.sanitize(value) + "</div>"
		}
		let lines = value.components(separatedBy: .newlines).map { Self.escape($0) }.joined(separator: "<br>")
		return "<div data-mailflare-signature=\"1\"><br><br>\(lines)</div>"
	}

	private static func escape(_ text: String) -> String {
		text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
	}

	// MARK: Server

	/// Coalesce an account's concurrent composer and settings reads.
	func refresh(_ account: Account, force: Bool = false) async {
		if let task = pending[account.id] { await task.value; return }
		if !force && fetched.contains(account.id) { return }
		let before = generation[account.id, default: 0]
		let task = Task { @MainActor in
			guard let session = await Self.session(for: account, secret: credentials.load(accountId: account.id)),
				  generation[account.id, default: 0] == before else { return }
			if let name = session.workspaceProfileName, !name.isEmpty, entries[account.id]?.workspaceProfileName != name {
				entries[account.id, default: Entry()].workspaceProfileName = name
				persist()
			}
			guard let result = await Self.call(session, "Identity/get", ["ids": NSNull()]),
				  let list = result["list"] as? [[String: Any]], generation[account.id, default: 0] == before else { return }
			fetched.insert(account.id)
			let addresses = list.compactMap { row -> Sender? in
				guard let id = row["id"] as? String, let email = row["email"] as? String,
					  let editable = row["sentluMayEditSignature"] as? Bool else { return nil }
				return Sender(id: id, email: email, editable: editable, inherited: row["sentluMailboxSignature"] as? String ?? "", value: row["sentluSignature"] as? String)
			}
			let next = addresses.isEmpty ? nil : addresses
			if senders[account.id] != next {
				senders[account.id] = next
				persist()
			}
			if let row = list.first(where: { ($0["email"] as? String)?.lowercased() == account.email.lowercased() }) ?? list.first {
				var current = remote[account.id] ?? Remote()
				current.name = row["name"] as? String ?? ""; current.signature = row["textSignature"] as? String ?? ""
				current.identityID = row["id"] as? String
				remote[account.id] = current
			}
		}
		pending[account.id] = task
		await task.value
		if generation[account.id, default: 0] == before { pending[account.id] = nil }
	}

	func saveSignature(_ account: Account, sender: Sender, value: String?) async -> Bool {
		guard sender.editable else { return false }
		let before = generation[account.id, default: 0]
		let value = value?.trimmingCharacters(in: .whitespacesAndNewlines)
		let patch: [String: Any] = ["sentluSignature": value as Any? ?? NSNull()]
		guard let session = await Self.session(for: account, secret: credentials.load(accountId: account.id)),
			  let result = await Self.call(session, "Identity/set", ["update": [sender.id: patch]]),
			  (result["updated"] as? [String: Any])?[sender.id] != nil,
			  generation[account.id, default: 0] == before else { return false }
		if let previous = pending[account.id] { await previous.value }
		guard generation[account.id, default: 0] == before else { return false }
		if let index = senders[account.id]?.firstIndex(where: { $0.id == sender.id }) {
			senders[account.id]?[index] = Sender(id: sender.id, email: sender.email, editable: sender.editable, inherited: sender.inherited, value: value)
			persist()
		}
		await refresh(account, force: true)
		return true
	}

	/// Saves a name and signature. Returns a note to show when the server did not take them.
	@discardableResult
	func save(_ account: Account, name: String, signature: String) async -> String? {
		let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
		let signature = signature.trimmingCharacters(in: .whitespacesAndNewlines)
		let serverName = remote[account.id]?.name ?? ""
		let serverSignature = remote[account.id]?.signature ?? ""
		let wantedSignature = signature == Self.defaultSignature ? "" : signature
		let nameIsManaged = workspaceManagesName(account)
		let nameChanged = !nameIsManaged && name != serverName

		let before = generation[account.id, default: 0]
		var note: String?
		if let id = remote[account.id]?.identityID, nameChanged || wantedSignature != serverSignature {
			let accepted = await Self.updateIdentity(account, secret: credentials.load(accountId: account.id), id: id, name: nameIsManaged ? nil : name, signature: wantedSignature)
			guard generation[account.id, default: 0] == before else { return nil }
			remote[account.id]?.editable = accepted
			if accepted {
				if !nameIsManaged { remote[account.id]?.name = name }
				remote[account.id]?.signature = wantedSignature
			} else {
				note = "Your server doesn't allow changes here, so they are kept on this Mac."
			}
		}
		let accepted = remote[account.id]?.editable == true
		var entry = entries[account.id] ?? Entry()
		if !nameIsManaged { entry.name = accepted || name.isEmpty || name == serverName ? nil : name }
		entry.signature = accepted || wantedSignature.isEmpty || wantedSignature == serverSignature ? nil : wantedSignature
		entries[account.id] = entry.name == nil && entry.signature == nil && entry.workspaceProfileName == nil ? nil : entry
		persist()
		return note
	}

	func forget(_ accountID: String) {
		generation[accountID, default: 0] += 1
		pending.removeValue(forKey: accountID)?.cancel()
		senders[accountID] = nil
		fetched.remove(accountID)
		entries[accountID] = nil
		remote[accountID] = nil
		persist()
	}

	private func persist() {
		if let data = try? JSONEncoder().encode(senders) { UserDefaults.standard.set(data, forKey: Self.sendersKey) }
		if let data = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(data, forKey: Self.defaultsKey) }
	}

	// MARK: JMAP

	private struct Session {
		var api: URL
		var accountID: String
		var secret: String
		var workspaceProfileName: String?
	}

	private nonisolated static func session(for account: Account, secret: String?) async -> Session? {
		guard let origin = MailOrigin.server(account.serverUrl) else { return nil }
		var parts = URLComponents(url: origin, resolvingAgainstBaseURL: false)
		guard let host = parts?.host, !host.isEmpty, ["http", "https"].contains(parts?.scheme ?? ""),
			  let secret else { return nil }
		parts?.path = "/.well-known/jmap"; parts?.query = nil; parts?.fragment = nil
		guard let url = parts?.url else { return nil }
		var request = URLRequest(url: url)
		request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
		request.timeoutInterval = 15
		guard let (data, response) = try? await MailOrigin.session.data(for: request),
			  (response as? HTTPURLResponse)?.statusCode == 200,
			  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			  let api = (json["apiUrl"] as? String).flatMap({ URL(string: $0, relativeTo: url)?.absoluteURL }), MailOrigin.same(url, api) else { return nil }
		let primary = json["primaryAccounts"] as? [String: String]
		guard let accountID = primary?["urn:ietf:params:jmap:mail"] ?? (json["accounts"] as? [String: Any])?.keys.first else { return nil }
		return Session(api: api, accountID: accountID, secret: secret,
					   workspaceProfileName: (json["sentluProfileName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
	}

	private nonisolated static func call(_ session: Session, _ method: String, _ args: [String: Any]) async -> [String: Any]? {
		var request = URLRequest(url: session.api)
		request.httpMethod = "POST"
		request.timeoutInterval = 15
		request.setValue("Bearer \(session.secret)", forHTTPHeaderField: "Authorization")
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		var arguments = args
		arguments["accountId"] = session.accountID
		let body: [String: Any] = [
			"using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail", "urn:ietf:params:jmap:submission"],
			"methodCalls": [[method, arguments, "0"]],
		]
		request.httpBody = try? JSONSerialization.data(withJSONObject: body)
		guard let (data, response) = try? await MailOrigin.session.data(for: request),
			  (response as? HTTPURLResponse)?.statusCode == 200,
			  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			  let first = (json["methodResponses"] as? [[Any]])?.first, first.count > 1, first[0] as? String == method else { return nil }
		return first[1] as? [String: Any]
	}

	/// Whether the server applied the change.
	private nonisolated static func updateIdentity(_ account: Account, secret: String?, id: String, name: String?, signature: String) async -> Bool {
		var patch = ["textSignature": signature]
		patch["name"] = name
		guard let session = await session(for: account, secret: secret),
			  let result = await call(session, "Identity/set", ["update": [id: patch]]) else { return false }
		return (result["updated"] as? [String: Any])?[id] != nil
	}
}
