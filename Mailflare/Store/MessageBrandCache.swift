import AppKit
import Foundation

/// A logo authenticates one delivered message, so never share it by sender address.
@MainActor
final class MessageBrandCache {
	struct Lookup: Hashable {
		let accountID: String
		let origin: URL
		let url: URL

		init?(accountID: String, server: String, messageID: String) {
			guard let server = MailOrigin.server(server),
				  var parts = URLComponents(url: server, resolvingAgainstBaseURL: false),
				  !messageID.isEmpty, messageID != ".", messageID != "..", messageID.utf8.count <= 512 else { return nil }
			let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
			guard let encoded = messageID.addingPercentEncoding(withAllowedCharacters: unreserved) else { return nil }
			parts.path = ""
			parts.query = nil
			parts.fragment = nil
			guard let origin = parts.url else { return nil }
			parts.percentEncodedPath = "/api/messages/" + encoded + "/bimi"
			guard let url = parts.url else { return nil }
			self.accountID = accountID
			self.origin = origin
			self.url = url
		}
	}

	private struct Entry {
		let image: NSImage?
		let until: Date
	}

	private struct Pending {
		let token: UUID
		let task: Task<NSImage?, Never>
	}

	private enum Result {
		case image(NSImage, TimeInterval)
		case absent
		case retry(TimeInterval)
		case pauseAccount(TimeInterval)
	}

	private let session: URLSession
	private var entries: [Lookup: Entry] = [:]
	private var pending: [Lookup: Pending] = [:]
	private var pauseUntil: [String: Date] = [:]
	private static let capacity = 256
	private static let concurrency = 3
	private static let maxBytes = 64 * 1024

	init(session: URLSession? = nil) {
		self.session = session ?? MailOrigin.makeSession(resourceTimeout: 20)
	}

	func cachedImage(for lookup: Lookup) -> NSImage? {
		guard let entry = entries[lookup], entry.until > Date() else { return nil }
		return entry.image
	}

	func forget(account id: String) {
		entries = entries.filter { $0.key.accountID != id }
		pauseUntil[id] = nil
		// Keep a cancelled transfer in its slot until it finishes.
		for (lookup, work) in pending where lookup.accountID == id { work.task.cancel() }
	}

	func load(_ lookup: Lookup, credential: @MainActor () -> String?) async -> NSImage? {
		while !Task.isCancelled {
			let now = Date()
			if let entry = entries[lookup], entry.until > now { return entry.image }
			if let paused = pauseUntil[lookup.accountID], paused > now { return nil }
			if let work = pending[lookup] { return await work.task.value }
			if pending.count >= Self.concurrency, let work = pending.values.first {
				_ = await work.task.value
				continue
			}
			guard let secret = credential(), !secret.isEmpty else { return nil }
			let token = UUID()
			let task = Task(priority: .utility) { [self] () -> NSImage? in
				let result = await fetch(lookup, secret: secret)
				guard pending[lookup]?.token == token else { return nil }
				pending[lookup] = nil
				guard !Task.isCancelled else { return nil }
				switch result {
				case .image(let image, let age):
					save(image, for: lookup, age: age)
					return image
				case .absent: save(nil, for: lookup, age: 300)
				case .retry(let age): save(nil, for: lookup, age: age)
				case .pauseAccount(let age): pauseUntil[lookup.accountID] = Date().addingTimeInterval(age)
				}
				return nil
			}
			pending[lookup] = Pending(token: token, task: task)
			return await task.value
		}
		return nil
	}

	private func save(_ image: NSImage?, for lookup: Lookup, age: TimeInterval) {
		guard age > 0 else { return }
		if entries.count >= Self.capacity, entries[lookup] == nil,
		   let oldest = entries.min(by: { $0.value.until < $1.value.until })?.key {
			entries.removeValue(forKey: oldest)
		}
		entries[lookup] = Entry(image: image, until: Date().addingTimeInterval(age))
	}

	private func fetch(_ lookup: Lookup, secret: String) async -> Result {
		var request = URLRequest(url: lookup.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
		request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
		request.setValue("image/svg+xml", forHTTPHeaderField: "Accept")
		do {
			let (bytes, response) = try await session.bytes(for: request)
			defer { bytes.task.cancel() }
			guard let http = response as? HTTPURLResponse, let replyURL = http.url,
				  MailOrigin.same(lookup.origin, replyURL) else { return .retry(30) }
			let supported = http.value(forHTTPHeaderField: "X-Sentlu-BIMI") == "1"
			switch http.statusCode {
			case 401, 403: return .pauseAccount(60)
			case 404: return supported ? .absent : .pauseAccount(300)
			case 429, 503:
				let retry = http.value(forHTTPHeaderField: "Retry-After")
				return .pauseAccount(max(30, min(900, retry.flatMap(TimeInterval.init) ?? 30)))
			case 204: return supported ? .absent : .pauseAccount(300)
			case 200: break
			default: return .retry(30)
			}
			guard supported, http.mimeType == "image/svg+xml" else { return .pauseAccount(300) }
			guard http.expectedContentLength <= Self.maxBytes else { return .absent }
			var data = Data()
			for try await byte in bytes {
				guard data.count < Self.maxBytes else { return .absent }
				data.append(byte)
			}
			guard let image = NSImage(data: data), image.isValid,
				  (1...4096).contains(image.size.width), (1...4096).contains(image.size.height) else { return .absent }
			let age = http.value(forHTTPHeaderField: "X-Sentlu-BIMI-Max-Age").flatMap(Int.init) ?? 0
			return .image(image, TimeInterval(max(0, min(300, age))))
		} catch {
			return .pauseAccount(30)
		}
	}
}
