import Foundation

/// The core returns at most 500 rows per read. Keep offsets independent of the number
/// of matches so a sparse filter can still reach the oldest message in the cache.
enum MailPaging {
	static func scan<Row>(stored: Int, retain: Int, from start: Int = 0,
						  read: (UInt32, UInt32) throws -> [Row],
						  matches: (Row) -> Bool) rethrows -> (rows: [Row], count: Int) {
		var offset = start
		var rows: [Row] = []
		var count = 0
		while offset < stored {
			let size = min(500, stored - offset)
			let batch = try read(UInt32(offset), UInt32(size))
			for row in batch where matches(row) {
				count += 1
				if rows.count < retain { rows.append(row) }
			}
			offset += batch.count
			if batch.count < size { break }
		}
		return (rows, count)
	}
}

enum MailPoll {
	static func delay(previous: TimeInterval?, active: Bool, failed: Bool) -> TimeInterval {
		let minimum: TimeInterval = active ? 60 : 180
		let maximum: TimeInterval = failed || !active ? 900 : 300
		return min(maximum, max(minimum, (previous ?? (failed ? minimum : minimum / 2)) * 2))
	}
}
