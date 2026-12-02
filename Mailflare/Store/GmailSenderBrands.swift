import AppKit
import MailflareCore
import Observation

/// Cache a proof by account and IMAP message ID. A visible list row only reads the cache.
@MainActor
@Observable
final class GmailSenderBrands {
	struct Key: Hashable {
		let account: String
		let message: String
	}

	private struct Entry {
		let image: NSImage?
		let until: Date
	}

	private var entries: [Key: Entry] = [:]
	@ObservationIgnored private var pending: (key: Key, task: Task<Void, Never>)?

	func image(for key: Key) -> NSImage? {
		guard let entry = entries[key], entry.until > Date() else { return nil }
		return entry.image
	}

	func forget(account: String) {
		if pending?.key.account == account { pending?.task.cancel() }
		entries = entries.filter { $0.key.account != account }
	}

	func verify(_ key: Key, isCurrent: () -> Bool = { true }, load: @escaping @MainActor () async -> VerifiedBrand?) async {
		while !Task.isCancelled {
			if let entry = entries[key], entry.until > Date() { return }
			if let pending {
				await pending.task.value
				continue
			}
			guard isCurrent() else { return }
			let task = Task(priority: .utility) {
				defer { pending = nil }
				let brand = await load()
				guard !Task.isCancelled else { return }
				let now = Date()
				if let brand, brand.svg.count <= 64 * 1024,
				   let rendered = NSImage(data: brand.svg), rendered.isValid,
				   (1...4096).contains(rendered.size.width), (1...4096).contains(rendered.size.height) {
					let deadline = min(now.addingTimeInterval(300), Date(timeIntervalSince1970: Double(brand.expiresAt)))
					if deadline > now { save(rendered, key: key, until: deadline); return }
				}
				save(nil, key: key, until: now.addingTimeInterval(120))
			}
			pending = (key, task)
			await task.value
			return
		}
	}

	private func save(_ image: NSImage?, key: Key, until: Date) {
		if entries.count >= 128, entries[key] == nil,
		   let oldest = entries.min(by: { $0.value.until < $1.value.until })?.key {
			entries.removeValue(forKey: oldest)
		}
		entries[key] = Entry(image: image, until: until)
	}
}
