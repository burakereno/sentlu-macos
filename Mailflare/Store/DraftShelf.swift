import Foundation
import Observation

/// One file per account lets sign-out remove even a damaged archive without
/// reading or rewriting another account's drafts.
@Observable
final class DraftShelf {
	private let directory: URL
	private var contents: [String: [ComposeDraft]] = [:]

	init(directory: URL) { self.directory = directory }

	private func file(_ owner: String) -> URL {
		let name = Data(owner.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
		return directory.appendingPathComponent(name + ".json")
	}

	func load(_ owner: String) throws {
		guard contents[owner] == nil else { return }
		let url = file(owner)
		let rows = FileManager.default.fileExists(atPath: url.path)
			? try JSONDecoder().decode([ComposeDraft].self, from: Data(contentsOf: url)) : []
		contents[owner] = rows
	}

	func list(_ owner: String) -> [ComposeDraft] { contents[owner] ?? [] }

	func save(_ draft: ComposeDraft, owner: String) throws {
		try load(owner)
		let rows = [draft] + list(owner).filter { $0.id != draft.id }
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
		try JSONEncoder().encode(rows).write(to: file(owner), options: [.atomic])
		contents[owner] = rows
	}

	func remove(_ id: UUID, owner: String) throws {
		try load(owner)
		guard list(owner).contains(where: { $0.id == id }) else { return }
		let rows = list(owner).filter { $0.id != id }
		if rows.isEmpty { try forget(owner); return }
		try JSONEncoder().encode(rows).write(to: file(owner), options: .atomic)
		contents[owner] = rows
	}

	func forget(_ owner: String) throws {
		let url = file(owner)
		if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
		contents[owner] = nil
	}
}
