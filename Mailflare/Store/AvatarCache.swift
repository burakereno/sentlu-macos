import AppKit
import CryptoKit
import SwiftUI
import MailflareCore
import Observation

/// All message rows share this lookup, including rows from different accounts with the same folder IDs.
struct MessageAvatarDirectory {
	struct Badge {
		let key: String
		let name: String
		let address: String
	}

	private var accounts: [String: Badge] = [:]
	private var folders: [String: [String: Badge]] = [:]
	private var senderKeys: [String: Set<String>] = [:]

	@MainActor
	mutating func add(_ account: Account, name: String, boxes: [Mailbox], identities: [Identity]) {
		accounts[account.id] = Badge(key: AvatarCache.key(account: account.id), name: name, address: account.email)
		guard !account.serverUrl.hasPrefix("imap://") else { return }
		var roots: [String: Badge] = [:]
		for inbox in MailStore.addressMailboxes(in: boxes) {
			let badge = Badge(key: AvatarCache.key(account: account.id, mailbox: inbox.id), name: inbox.inboxLabel, address: inbox.inboxEmail)
			roots[inbox.id] = badge
			registerSender(inbox.inboxEmail, key: badge.key)
		}
		guard !roots.isEmpty else { return }
		var badges = roots
		for box in boxes {
			if let parent = box.parentId, let badge = roots[parent] { badges[box.id] = badge }
		}
		folders[account.id] = badges

		// Workspace gives each sending alias an identity of the form mailboxID~address.
		for identity in identities {
			guard let separator = identity.id.firstIndex(of: "~"),
				  let root = roots[String(identity.id[..<separator])] else { continue }
			registerSender(identity.email, key: root.key)
		}
	}

	private mutating func registerSender(_ email: String, key: String) {
		let address = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
		guard address.contains("@") else { return }
		senderKeys[address, default: []].insert(key)
	}

	func senderKey(for email: String) -> String? {
		let address = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
		guard let matches = senderKeys[address], matches.count == 1 else { return nil }
		return matches.first
	}

	func destination(account: String, folder: String) -> Badge? {
		folders[account]?[folder] ?? accounts[account]
	}
}

extension EnvironmentValues {
	@Entry var messageAvatars = MessageAvatarDirectory()
}

/// Profile pictures for accounts and inboxes, cached on disk so they appear at launch.
@MainActor
@Observable
final class AvatarCache {
	enum WorkspaceUpdateError: Error { case invalidPicture, unavailable }

	private(set) var images: [String: NSImage] = [:]
	@ObservationIgnored private var requested: Set<String> = []
	@ObservationIgnored private var workspaceRefreshes: [String: Date] = [:]
	@ObservationIgnored private var accountReads: [String: UUID] = [:]
	private var workspaceWrites: [String: UUID] = [:]
	@ObservationIgnored private let directory: URL
	private static let sentluDefault = NSImage(named: "SentluAccountAvatar")

	init(directory: URL) {
		self.directory = directory
		try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
	}

	static func key(account: String, mailbox: String? = nil) -> String { mailbox.map { "\(account)/\($0)" } ?? "account/\(account)" }

	func displayImage(for key: String, accounts: [Account]) -> NSImage? {
		if let image = images[key] { return image }
		guard key.hasPrefix("account/"), let account = accounts.first(where: { Self.key(account: $0.id) == key }),
			  WorkspaceAccountAvatar.supports(account) else { return nil }
		return Self.sentluDefault
	}

	func isUpdatingWorkspacePicture(_ key: String) -> Bool { workspaceWrites[key] != nil }

	/// Loads once per launch, with an on-demand refresh when Accounts settings opens.
	func load(key: String, account: Account, mailboxID: String?, email: String, refresh: Bool = false) {
		guard accountReads[key] == nil, workspaceWrites[key] == nil else { return }
		let isWorkspaceProfile = mailboxID == nil && WorkspaceAccountAvatar.supports(account)
		let canRefresh = refresh && isWorkspaceProfile && Date().timeIntervalSince(workspaceRefreshes[key] ?? .distantPast) >= 30
		guard requested.insert(key).inserted || canRefresh else { return }
		let file = accountFile(key, workspace: isWorkspaceProfile)
		// A picture chosen on this Mac is never replaced by the server's.
		if let image = NSImage(contentsOf: localFile(key)) { images[key] = image; return }
		if let data = try? Data(contentsOf: file), let image = NSImage(data: data) { images[key] = image }
		if isWorkspaceProfile { workspaceRefreshes[key] = Date() }
		let readID = UUID()
		accountReads[key] = readID
		Task {
			let result = await Self.fetch(account: account, mailboxID: mailboxID, email: email, isWorkspaceProfile: isWorkspaceProfile)
			guard accountReads[key] == readID else { return }
			accountReads[key] = nil
			guard let result, !hasLocal(key) else { return }
			switch result {
			case .none:
				try? FileManager.default.removeItem(at: file)
				images[key] = nil
			case .some(let data):
				guard let image = NSImage(data: data) else { return }
				try? data.write(to: file, options: .atomic)
				images[key] = image
			}
		}
	}

	private func accountFile(_ key: String, workspace: Bool) -> URL {
		// Older caches can hold a Gravatar from before Workspace got a dedicated default.
		directory.appendingPathComponent(key.replacingOccurrences(of: "/", with: "_") + (workspace ? ".workspace" : ".img"))
	}

	private func localFile(_ key: String) -> URL {
		directory.appendingPathComponent(key.replacingOccurrences(of: "/", with: "_") + ".local")
	}

	func hasLocal(_ key: String) -> Bool { FileManager.default.fileExists(atPath: localFile(key).path) }

	/// Uses a picture chosen on this Mac, shrunk to 256 px.
	func setLocal(key: String, from source: URL) async -> Bool {
		let id = UUID()
		workspaceWrites[key] = id
		defer { if workspaceWrites[key] == id { workspaceWrites[key] = nil } }
		let data = await Task.detached(priority: .userInitiated) {
			WorkspaceAccountAvatar.thumbnail(source).flatMap { WorkspaceAccountAvatar.squarePNG($0, side: 256) }
		}.value
		guard workspaceWrites[key] == id, let data, let image = NSImage(data: data),
			  (try? data.write(to: localFile(key), options: .atomic)) != nil else { return false }
		images[key] = image
		return true
	}

	func updateWorkspacePicture(for account: Account, source: URL?) async throws {
		let key = Self.key(account: account.id)
		guard WorkspaceAccountAvatar.supports(account), workspaceWrites[key] == nil,
			  var request = WorkspaceAccountAvatar.request(account: account) else { throw WorkspaceUpdateError.unavailable }
		let writeID = UUID()
		workspaceWrites[key] = writeID
		defer { if workspaceWrites[key] == writeID { workspaceWrites[key] = nil } }
		let picture: Data?
		if let source {
			let prepared = await Task.detached(priority: .userInitiated) { [request] in
				var upload = request
				let png = WorkspaceAccountAvatar.upload(source, into: &upload)
				return (upload, png)
			}.value
			guard let png = prepared.1 else { throw WorkspaceUpdateError.invalidPicture }
			request = prepared.0
			picture = png
		} else {
			request.httpMethod = "DELETE"
			picture = nil
		}
		guard workspaceWrites[key] == writeID, !Task.isCancelled else { throw CancellationError() }
		let (_, response) = try await MailOrigin.session.data(for: request)
		guard workspaceWrites[key] == writeID else { throw CancellationError() }
		guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw WorkspaceUpdateError.unavailable }

		accountReads[key] = nil
		requested.insert(key)
		workspaceRefreshes[key] = Date()
		try? FileManager.default.removeItem(at: localFile(key))
		let file = accountFile(key, workspace: true)
		if let picture {
			try? picture.write(to: file, options: .atomic)
			images[key] = NSImage(data: picture)
		} else {
			try? FileManager.default.removeItem(at: file)
			images[key] = nil
		}
	}

	/// Drops the chosen picture; the server's (or Gravatar's) comes back at the next launch.
	func removeLocal(key: String) {
		workspaceWrites[key] = nil
		try? FileManager.default.removeItem(at: localFile(key))
		images[key] = nil
		requested.remove(key)
		accountReads[key] = nil
	}

	func forget(account id: String) {
		let owns: (String) -> Bool = { $0 == Self.key(account: id) || $0.hasPrefix(id + "/") }
		images = images.filter { !owns($0.key) }
		requested = requested.filter { !owns($0) }
		workspaceRefreshes = workspaceRefreshes.filter { !owns($0.key) }
		accountReads = accountReads.filter { !owns($0.key) }
		workspaceWrites = workspaceWrites.filter { !owns($0.key) }
		for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
			let base = file.deletingPathExtension().lastPathComponent
			if base == "account_" + id || base.hasPrefix(id + "_") { try? FileManager.default.removeItem(at: file) }
		}
	}

	/// `.some(data)` is a picture, `.none` means the server has none, nil means try again later.
	private static func fetch(account: Account, mailboxID: String?, email: String, isWorkspaceProfile: Bool) async -> Data?? {
		guard MailOrigin.server(account.serverUrl) != nil else { return await gravatar(email) }
		guard var request = WorkspaceAccountAvatar.request(account: account, mailboxID: mailboxID) else { return nil }
		if isWorkspaceProfile { request.cachePolicy = .reloadIgnoringLocalCacheData }
		guard let (data, response) = try? await MailOrigin.session.data(for: request), let http = response as? HTTPURLResponse else { return nil }
		if http.statusCode == 404 {
			if isWorkspaceProfile { return .some(nil) }
			return await gravatar(email)
		}
		return http.statusCode == 200 ? .some(data) : nil
	}

	// MARK: Senders

	static func contactKey(_ email: String) -> String { "contact/" + normalize(email) }

	private static func normalize(_ email: String) -> String { email.trimmingCharacters(in: .whitespaces).lowercased() }

	private static func sha256Hex(_ text: String) -> String {
		SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
	}

	private nonisolated static let foundTTL: TimeInterval = 30 * 86400
	private nonisolated static let missTTL: TimeInterval = 7 * 86400

	/// A sender's Gravatar, once per launch. Both outcomes are remembered on disk: a picture is shown
	/// at once from the file and refreshed after a month, and a miss (a `.miss` marker) is not asked
	/// again for a week, so scrolling a long list does not repeat the lookups.
	func loadContact(email: String) {
		let address = Self.normalize(email)
		guard address.contains("@") else { return }
		let key = Self.contactKey(address)
		let base = directory.appendingPathComponent("contact_" + Self.sha256Hex(address))
		let file = base.appendingPathExtension("img"), miss = base.appendingPathExtension("miss")
		// A picture chosen on this Mac is never replaced by Gravatar's.
		if let image = NSImage(contentsOf: localFile(key)) { images[key] = image; return }
		guard ReadingSettings.useGravatar, requested.insert(key).inserted else { return }
		Task {
			let cached = await Task.detached(priority: .utility) { Self.readContact(file: file, miss: miss) }.value
			if hasLocal(key) { return }
			if let data = cached.data, let image = NSImage(data: data) { images[key] = image }
			if cached.isFresh { return }
			guard let result = await Self.gravatar(address, size: 96), !hasLocal(key) else { return }
			switch result {
			case .none:
				try? FileManager.default.removeItem(at: file)
				try? Data().write(to: miss, options: .atomic)
				images[key] = nil
			case .some(let data):
				guard let image = NSImage(data: data) else { return }
				try? data.write(to: file, options: .atomic)
				try? FileManager.default.removeItem(at: miss)
				images[key] = image
			}
		}
	}

	private nonisolated static func readContact(file: URL, miss: URL) -> (data: Data?, isFresh: Bool) {
		func age(_ url: URL) -> TimeInterval? {
			guard let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return nil }
			return Date().timeIntervalSince(date)
		}
		if let age = age(file), let data = try? Data(contentsOf: file) { return (data, age < foundTTL) }
		if let age = age(miss) { return (nil, age < missTTL) }
		return (nil, false)
	}

	private static func gravatar(_ email: String, size: Int = 256) async -> Data?? {
		let normalized = normalize(email)
		guard ReadingSettings.useGravatar, !normalized.isEmpty else { return nil }
		let hash = sha256Hex(normalized)
		guard let url = URL(string: "https://gravatar.com/avatar/\(hash)?s=\(size)&d=404"),
			  let (data, response) = try? await URLSession.shared.data(from: url), let http = response as? HTTPURLResponse else { return nil }
		if http.statusCode == 404 { return .some(nil) }
		return http.statusCode == 200 ? .some(data) : nil
	}
}

/// The look every avatar falls back to when there is no picture: the initial in dark text on one of
/// ten pastel colors picked from a hash of the address or key (the web app's palette and hash).
enum AvatarStyle {
	private static let palette: [UInt32] = [
		0xFFCDD2, 0xF8BBD0, 0xE1BEE7, 0xC5CAE9, 0xBBDEFB, 0xB2DFDB, 0xC8E6C9, 0xFFE0B2, 0xD7CCC8, 0xCFD8DC,
	]

	static let text = Color(red: 0.125, green: 0.129, blue: 0.141)

	static func background(for identity: String) -> Color {
		var hash: Int32 = 0
		for unit in identity.trimmingCharacters(in: .whitespaces).lowercased().utf16 { hash = hash &* 31 &+ Int32(unit) }
		let rgb = palette[Int(UInt32(bitPattern: hash) % UInt32(palette.count))]
		return Color(red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
	}
}
