import AppKit

/// Replies being written in the reader's reply box, by message, kept on this Mac until sent or
/// cleared. Typing changes the copy in memory at once; the file is written at most once a second,
/// off the main thread, and once more when the app quits.
@MainActor
final class QuickReplies {
	struct Draft: Codable, Equatable {
		var html = ""
		var replyAll = false
	}

	private var replies: [String: Draft] = [:]
	private let file: URL?
	private let writes = DispatchQueue(label: "com.sentlu.quick-reply-writes", qos: .utility)
	private var writeTask: Task<Void, Never>?
	private var quitObserver: NSObjectProtocol?
	private static let interval: Duration = .seconds(1)

	init(file: URL?) {
		self.file = file
		guard let file else { return }
		if let data = try? Data(contentsOf: file) {
			let decoder = JSONDecoder()
			if let saved = try? decoder.decode([String: Draft].self, from: data) { replies = saved }
			else if let legacy = try? decoder.decode([String: String].self, from: data) {
				replies = legacy.mapValues { Draft(html: $0) }
			}
		}
		quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.flush() }
		}
	}

	/// The key of a message: its account and the account's own id for it.
	static func key(account: String, message: String) -> String { account + "\n" + message }

	func draft(for key: String) -> Draft? { replies[key] }

	func set(_ draft: Draft, for key: String) {
		let value = draft.html.isEmpty ? nil : draft
		guard replies[key] != value else { return }
		replies[key] = value
		scheduleWrite()
	}

	/// Drops every reply in an account, when it is signed out.
	func forget(account: String) {
		let prefix = account + "\n"
		let before = replies.count
		replies = replies.filter { !$0.key.hasPrefix(prefix) }
		if replies.count != before { writeTask?.cancel(); writeTask = nil; write(synchronously: true) }
	}

	/// Writes now what a scheduled write would.
	func flush() {
		guard writeTask != nil else { writes.sync {}; return }
		writeTask?.cancel()
		writeTask = nil
		write(synchronously: true)
	}

	/// Throttled: the first change schedules a write a second later, and changes until then ride along.
	private func scheduleWrite() {
		guard file != nil, writeTask == nil else { return }
		writeTask = Task { [weak self] in
			try? await Task.sleep(for: Self.interval)
			guard let self, !Task.isCancelled else { return }
			self.writeTask = nil
			self.write(synchronously: false)
		}
	}

	private func write(synchronously: Bool) {
		guard let file, let data = try? JSONEncoder().encode(replies) else { return }
		if synchronously {
			writes.sync { try? data.write(to: file, options: .atomic) }
		} else {
			writes.async { try? data.write(to: file, options: .atomic) }
		}
	}
}
