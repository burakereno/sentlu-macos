import AppKit
import MailflareCore
import Observation

/// One verifier serves the reader, visible rows and newly synced inbox messages.
@MainActor
@Observable
final class GmailSenderBrands {
	struct Key: Hashable {
		let account: String
		let message: String
	}

	private struct Entry {
		let image: NSImage
		let until: Date
	}

	private var entries: [Key: Entry] = [:]
	// A miss has no visual effect on any row.
	@ObservationIgnored private var misses: [Key: Date] = [:]
	@ObservationIgnored private var online = true
	@ObservationIgnored private var priorityRun = 0
	@ObservationIgnored private let load: @MainActor (Key) async -> VerifiedBrand?
	@ObservationIgnored private(set) var worker: Task<Void, Never>?
	@ObservationIgnored private var active: (key: Key, task: Task<VerifiedBrand?, Never>)?
	@ObservationIgnored private var opened: Key?
	@ObservationIgnored private var visible: [Key] = []
	@ObservationIgnored private var arrivals: ArraySlice<Key> = []
	@ObservationIgnored private var arrivalSet: Set<Key> = []

	init(load: @escaping @MainActor (Key) async -> VerifiedBrand?) { self.load = load }

	func image(for key: Key) -> NSImage? {
		guard let entry = entries[key], entry.until > Date() else { return nil }
		return entry.image
	}

	private func needsLookup(_ key: Key) -> Bool {
		if active?.key == key && active?.task.isCancelled == false { return false }
		let now = Date()
		return (entries[key]?.until ?? .distantPast) <= now && (misses[key] ?? .distantPast) <= now
	}

	func enqueueArrivals(_ keys: [Key]) {
		for key in keys where needsLookup(key) && arrivalSet.insert(key).inserted { arrivals.append(key) }
		start()
	}

	func setVisible(_ keys: [Key]) {
		visible = keys.filter(needsLookup)
		start()
	}

	func prioritizeOpened(_ key: Key) {
		opened = needsLookup(key) ? key : nil
		start()
	}

	func forget(account: String) {
		if active?.key.account == account { active?.task.cancel() }
		if opened?.account == account { opened = nil }
		visible.removeAll { $0.account == account }
		arrivals.removeAll { $0.account == account }
		arrivalSet = arrivalSet.filter { $0.account != account }
		misses = misses.filter { $0.key.account != account }
		entries = entries.filter { $0.key.account != account }
	}

	func setOnline(_ available: Bool) {
		guard online != available else { return }
		online = available
		if !available, let active, !active.task.isCancelled {
			active.task.cancel()
			enqueueArrivals([active.key])
		}
		if available { start() }
	}

	private func nextArrival() -> Key? {
		while let key = arrivals.popFirst() {
			// Release consumed storage even when new arrivals keep the queue alive.
			if arrivals.startIndex >= 256 && arrivals.startIndex >= arrivals.count {
				arrivals = Array(arrivals)[...]
			}
			if arrivalSet.remove(key) != nil { return key }
		}
		return nil
	}

	private func next() -> Key? {
		// Leave room for offscreen deliveries even while the user keeps scrolling.
		if priorityRun >= 4, let key = nextArrival() { priorityRun = 0; return key }
		if let key = opened { opened = nil; priorityRun += 1; return key }
		if !visible.isEmpty { priorityRun += 1; return visible.removeFirst() }
		priorityRun = 0
		return nextArrival()
	}

	private func start() {
		guard online, worker == nil, opened != nil || !visible.isEmpty || !arrivals.isEmpty else { return }
		worker = Task(priority: .utility) {
			defer {
				worker = nil
				if arrivals.isEmpty { arrivals = [] }
			}
			while online, let key = next() {
				arrivalSet.remove(key)
				guard needsLookup(key) else { continue }
				let task = Task(priority: .utility) { await load(key) }
				active = (key, task)
				let brand = await task.value
				active = nil
				guard !task.isCancelled else { continue }
				let now = Date()
				if let brand, brand.svg.count <= 64 * 1024,
				   let rendered = NSImage(data: brand.svg), rendered.isValid,
				   (1...4096).contains(rendered.size.width), (1...4096).contains(rendered.size.height) {
					let deadline = min(now.addingTimeInterval(300), Date(timeIntervalSince1970: Double(brand.expiresAt)))
					if deadline > now {
						if entries.count >= 128, entries[key] == nil, let oldest = entries.min(by: { $0.value.until < $1.value.until })?.key {
							entries.removeValue(forKey: oldest)
						}
						misses.removeValue(forKey: key)
						entries[key] = Entry(image: rendered, until: deadline)
						continue
					}
				}
				if entries[key] != nil { entries.removeValue(forKey: key) }
				if misses.count >= 128, let oldest = misses.min(by: { $0.value < $1.value })?.key {
					misses.removeValue(forKey: oldest)
				}
				misses[key] = now.addingTimeInterval(120)
			}
		}
	}
}
