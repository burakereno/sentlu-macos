import AppKit
import MailflareCore
import Observation

/// One verifier serves the reader, visible rows and newly synced inbox messages.
@MainActor
@Observable
final class IMAPSenderBrands {
	struct Key: Hashable {
		let account: String
		let message: String
	}

	private struct Entry {
		let image: NSImage
		let until: Date
		// Nil once the early refresh has been queued. The old proof still expires at until.
		var refreshAt: Date?
	}

	struct DisplayDeadline: Equatable {
		let key: Key
		let date: Date
	}

	private var entries: [Key: Entry] = [:]
	private var recoveries: [Key: Date] = [:]
	// A miss has no visual effect on any row.
	@ObservationIgnored private var misses: [Key: Date] = [:]
	private(set) var online = true
	@ObservationIgnored private let now: () -> Date
	@ObservationIgnored private var priorityRun = 0
	@ObservationIgnored private let load: @MainActor (Key) async -> VerifiedBrand?
	@ObservationIgnored private(set) var worker: Task<Void, Never>?
	@ObservationIgnored private var active: (key: Key, task: Task<VerifiedBrand?, Never>)?
	@ObservationIgnored private var opened: Key?
	@ObservationIgnored private var renewals: [Key] = []
	@ObservationIgnored private var visible: [Key] = []
	@ObservationIgnored private var displayed: Set<Key> = []
	@ObservationIgnored private var arrivals: ArraySlice<Key> = []
	@ObservationIgnored private var arrivalSet: Set<Key> = []

	init(now: @escaping () -> Date = Date.init, load: @escaping @MainActor (Key) async -> VerifiedBrand?) {
		self.now = now
		self.load = load
	}

	func image(for key: Key) -> NSImage? {
		guard let entry = entries[key], entry.until > now() else { return nil }
		return entry.image
	}

	/// The list needs just one wake-up, regardless of how many verified logos are visible.
	func nextDisplayDeadline(for keys: [Key]) -> DisplayDeadline? {
		keys.compactMap { key -> DisplayDeadline? in
			guard let entry = entries[key] else {
				return online ? recoveries[key].map { DisplayDeadline(key: key, date: $0) } : nil
			}
			return DisplayDeadline(key: key, date: online ? entry.refreshAt ?? entry.until : entry.until)
		}.min { $0.date < $1.date }
	}

	func maintainDisplay(_ deadline: DisplayDeadline) async {
		let delay = deadline.date.timeIntervalSince(now())
		if delay > 0 {
			do { try await Task.sleep(for: .seconds(delay)) } catch { return }
		}
		let key = deadline.key
		guard !Task.isCancelled, nextDisplayDeadline(for: [key]) == deadline else { return }
		if entries[key] == nil {
			recoveries.removeValue(forKey: key)
		} else if let entry = entries[key], entry.until <= now() {
			entries.removeValue(forKey: key)
			// A short-lived proof gets no automatic renewal. An outstanding refresh already
			// owns its queue slot; a failed one retains its negative cache.
			guard let refreshAt = entry.refreshAt, refreshAt < entry.until else { return }
		} else {
			entries[key]?.refreshAt = nil
		}
		guard online, needsLookup(key) else { return }
		if !renewals.contains(key) { renewals.append(key) }
		start()
	}

	private func needsLookup(_ key: Key) -> Bool {
		if active?.key == key && active?.task.isCancelled == false { return false }
		let date = now()
		if let miss = misses[key], miss > date { return false }
		guard let entry = entries[key] else { return true }
		return entry.until <= date || entry.refreshAt == nil
	}

	func enqueueArrivals(_ keys: [Key]) {
		for key in keys where needsLookup(key) && arrivalSet.insert(key).inserted { arrivals.append(key) }
		start()
	}

	func setVisible(_ keys: [Key]) {
		displayed = Set(keys)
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
		renewals.removeAll { $0.account == account }
		visible.removeAll { $0.account == account }
		displayed = displayed.filter { $0.account != account }
		arrivals.removeAll { $0.account == account }
		arrivalSet = arrivalSet.filter { $0.account != account }
		misses = misses.filter { $0.key.account != account }
		recoveries = recoveries.filter { $0.key.account != account }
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
		if !renewals.isEmpty { priorityRun += 1; return renewals.removeFirst() }
		if !visible.isEmpty { priorityRun += 1; return visible.removeFirst() }
		priorityRun = 0
		return nextArrival()
	}

	private func start() {
		guard online, worker == nil, opened != nil || !renewals.isEmpty || !visible.isEmpty || !arrivals.isEmpty else { return }
		worker = Task(priority: .utility) {
			defer {
				worker = nil
				if arrivals.isEmpty { arrivals = [] }
			}
			while online, let key = next() {
				arrivalSet.remove(key)
				guard needsLookup(key) else { continue }
				let renewingProof = entries[key] != nil
				recoveries.removeValue(forKey: key)
				let task = Task(priority: .utility) { await load(key) }
				active = (key, task)
				let brand = await task.value
				active = nil
				guard !task.isCancelled else { continue }
				let now = now()
				if let brand, brand.svg.count <= 64 * 1024,
				   let rendered = NSImage(data: brand.svg), rendered.isValid,
				   (1...4096).contains(rendered.size.width), (1...4096).contains(rendered.size.height) {
					let deadline = min(now.addingTimeInterval(300), Date(timeIntervalSince1970: Double(brand.expiresAt)))
					if deadline > now {
						if entries.count >= 128, entries[key] == nil {
							// A burst of offscreen arrivals must not evict the logos in the viewport.
							let candidates = entries.lazy.filter { !self.displayed.contains($0.key) || $0.value.until <= now }
							guard let oldest = candidates.min(by: { $0.value.until < $1.value.until })?.key else { continue }
							entries.removeValue(forKey: oldest)
						}
						misses.removeValue(forKey: key)
						// Leave room for the core's 25-second verification timeout. Near a hard
						// evidence expiry, avoid rechecking the same short-lived proof in a loop.
						let refreshAt = deadline.timeIntervalSince(now) > 60 ? deadline.addingTimeInterval(-30) : deadline
						entries[key] = Entry(image: rendered, until: deadline, refreshAt: refreshAt)
						continue
					}
				}
				if let entry = entries[key], entry.until <= now { entries.removeValue(forKey: key) }
				if misses.count >= 128, let oldest = misses.min(by: { $0.value < $1.value })?.key {
					misses.removeValue(forKey: oldest)
				}
				let retryAt = now.addingTimeInterval(120)
				misses[key] = retryAt
				if renewingProof {
					if recoveries.count >= 128, let oldest = recoveries.min(by: { $0.value < $1.value })?.key {
						recoveries.removeValue(forKey: oldest)
					}
					recoveries[key] = retryAt
				}
			}
		}
	}
}
