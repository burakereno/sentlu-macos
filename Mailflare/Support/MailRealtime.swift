import AppKit
import Foundation
import Network

/// Live connections carry hints. The normal account sync applies changes to the cache.
@MainActor
final class MailRealtime {
	struct Account: Equatable {
		enum Transport: Equatable { case workspace(URL), imapIdle }
		let id: String
		let email: String
		let transport: Transport

		init?(id: String, email: String, serverURL: String) {
			self.id = id
			self.email = email
			if let origin = MailOrigin.server(serverURL) {
				transport = .workspace(origin)
			} else if ["imap://imap.gmail.com", "imap://imap.mail.me.com"].contains(serverURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
				transport = .imapIdle
			} else {
				return nil
			}
		}

		var loopback: Bool {
			guard case .workspace(let origin) = transport else { return false }
			return MailOrigin.isLoopback(origin.host)
		}
	}

	private struct Watch {
		let token: UUID
		let task: Task<Void, Never>
	}
	private var accounts: [String: Account] = [:]
	private var watches: [String: Watch] = [:]
	private(set) var connected: Set<String> = []
	private var reachable = true
	private var sleeping = false
	private var pathMonitor: NWPathMonitor?
	private var lastInterface: [String]?
	private var wakeObservers: [NSObjectProtocol] = []
	private let secret: (String) -> String?
	private let listenToIMAP: (String, (Event) -> Void) async throws -> TimeInterval?
	private let availabilityChanged: (Bool) -> Void
	private let eventReceived: (String, Event) -> Void

	init(
		secret: @escaping (String) -> String?,
		listenToIMAP: @escaping (String, (Event) -> Void) async throws -> TimeInterval?,
		availabilityChanged: @escaping (Bool) -> Void = { _ in },
		eventReceived: @escaping (String, Event) -> Void
	) {
		self.secret = secret
		self.listenToIMAP = listenToIMAP
		self.availabilityChanged = availabilityChanged
		self.eventReceived = eventReceived
	}

	func setAccounts(_ desired: [Account], monitorIMAP: Bool = false) {
		let next = Dictionary(uniqueKeysWithValues: desired.map { ($0.id, $0) })
		for (id, account) in accounts where next[id] != account { cancel(id) }
		accounts = next
		// Standard IMAP uses reachability for logo reads without opening an IDLE connection.
		if next.isEmpty && !monitorIMAP {
			stopMonitoring()
		} else {
			if pathMonitor == nil { startMonitoring() }
			connectMissing()
		}
	}

	private func cancel(_ id: String) {
		watches.removeValue(forKey: id)?.task.cancel()
		connected.remove(id)
	}

	func canReach(_ id: String) -> Bool {
		!sleeping && (reachable || accounts[id]?.loopback == true)
	}

	func safetyInterval(for id: String) -> TimeInterval {
		// A network can silently drop an IMAP session without closing the socket.
		accounts[id]?.transport == .imapIdle ? 5 * 60 : 30 * 60
	}

	private func connectMissing() {
		for (id, account) in accounts where watches[id] == nil && canReach(id) {
			let token = UUID()
			let task = Task { [weak self, secret, listenToIMAP] in
				await Self.watch(account, secret: { secret(id) }, listenToIMAP: listenToIMAP, event: { [weak self] event in
					guard let self, self.watches[id]?.token == token else { return }
					switch event {
					case .opened: self.connected.insert(id)
					case .changed, .authorizationRejected: break
					case .closed: self.connected.remove(id)
					}
					self.eventReceived(id, event)
				})
			}
			watches[id] = Watch(token: token, task: task)
		}
	}

	private func resetConnections() {
		for id in Array(watches.keys) { cancel(id) }
		connectMissing()
	}

	private func startMonitoring() {
		let monitor = NWPathMonitor()
		pathMonitor = monitor
		monitor.pathUpdateHandler = { [weak self, weak monitor] path in
			let available = path.status == .satisfied
			let interfaces = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.name).sorted()
			Task { @MainActor in
				guard let self, let monitor, self.pathMonitor === monitor else { return }
				let didChange = self.reachable != available || (self.lastInterface != nil && self.lastInterface != interfaces)
				self.reachable = available
				self.lastInterface = interfaces
				self.availabilityChanged(available && !self.sleeping)
				if didChange { self.resetConnections() }
			}
		}
		monitor.start(queue: DispatchQueue(label: "com.sentlu.macos.mail-network"))
		let center = NSWorkspace.shared.notificationCenter
		for (name, asleep) in [(NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false)] {
			wakeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
				Task { @MainActor in
					guard let self, self.pathMonitor != nil else { return }
					self.sleeping = asleep
					self.availabilityChanged(self.reachable && !asleep)
					self.resetConnections()
				}
			})
		}
	}

	private func stopMonitoring() {
		pathMonitor?.cancel()
		pathMonitor = nil
		for observer in wakeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
		wakeObservers.removeAll()
		lastInterface = nil
		reachable = true
		sleeping = false
		availabilityChanged(true)
	}

	deinit {
		pathMonitor?.cancel()
		for observer in wakeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
		for watch in watches.values { watch.task.cancel() }
	}

	enum Event: Equatable { case opened, changed, closed, authorizationRejected }
	private struct Failure: Error {
		let retryAfter: TimeInterval?
		var authorizationRejected = false
	}
	private struct Discovery: Decodable { let sentluRealtimeUrl: String? }

	static func endpoint(_ value: String, relativeTo origin: URL) -> URL? {
		guard let url = URL(string: value, relativeTo: origin)?.absoluteURL,
			  var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
			  parts.fragment == nil, parts.user == nil, parts.password == nil else { return nil }
		switch parts.scheme?.lowercased() {
		case "wss": parts.scheme = "https"
		case "ws": parts.scheme = "http"
		case "http", "https": break
		default: return nil
		}
		guard let web = parts.url, MailOrigin.same(origin, web), MailOrigin.server(web.absoluteString) != nil else { return nil }
		parts.scheme = web.scheme?.lowercased() == "https" ? "wss" : "ws"
		return parts.url
	}

	static func isChange(_ frame: URLSessionWebSocketTask.Message) -> Bool {
		struct Hint: Decodable { let type: String }
		guard case .string(let string) = frame, let hint = try? JSONDecoder().decode(Hint.self, from: Data(string.utf8)) else { return false }
		return hint.type == "mail_changed"
	}

	static func retryAfter(_ http: HTTPURLResponse?) -> TimeInterval? {
		guard let value = http?.value(forHTTPHeaderField: "Retry-After") else { return nil }
		if let seconds = TimeInterval(value), seconds.isFinite, seconds >= 0 { return seconds }
		let format = DateFormatter()
		format.locale = Locale(identifier: "en_US_POSIX")
		format.timeZone = TimeZone(secondsFromGMT: 0)
		format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
		return format.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
	}

	static func discover(_ origin: URL, authorization: String, session: URLSession = MailOrigin.session) async throws -> URL? {
		let url = origin.appendingPathComponent(".well-known/jmap")
		var request = URLRequest(url: url)
		request.timeoutInterval = 20
		request.setValue(authorization, forHTTPHeaderField: "Authorization")
		request.setValue("application/json", forHTTPHeaderField: "Accept")
		let (data, response) = try await session.data(for: request)
		let http = response as? HTTPURLResponse
		if http?.statusCode == 404 { return nil }
		if http?.statusCode == 401 || http?.statusCode == 403 {
			throw Failure(retryAfter: 300, authorizationRejected: true)
		}
		guard http?.statusCode == 200 else { throw Failure(retryAfter: retryAfter(http)) }
		guard let info = try? JSONDecoder().decode(Discovery.self, from: data), let value = info.sentluRealtimeUrl else { return nil }
		return endpoint(value, relativeTo: url)
	}

	private static func watch(
		_ account: Account, secret: () -> String?,
		listenToIMAP: (String, (Event) -> Void) async throws -> TimeInterval?, event: @escaping (Event) -> Void
	) async {
		var url: URL?
		var delay: TimeInterval = 2
		while !Task.isCancelled {
			var suggested: TimeInterval?
			do {
				var started: Date?
				defer { if let started, Date().timeIntervalSince(started) > 60 { delay = 2 } }
				switch account.transport {
				case .imapIdle:
					started = Date()
					suggested = try await listenToIMAP(account.id, event)
				case .workspace(let origin):
					guard let key = secret() else { throw Failure(retryAfter: 300) }
					let auth = "Basic " + Data("\(account.email):\(key)".utf8).base64EncodedString()
					if url == nil { url = try await discover(origin, authorization: auth) }
					guard let endpoint = url else {
						// Recheck occasionally in case an older server gains live updates.
						try await Task.sleep(for: .seconds(6 * 60 * 60))
						continue
					}
					started = Date()
					try await listen(endpoint, authorization: auth, event: event)
				}
			} catch let failure as Failure {
				suggested = failure.retryAfter
				if failure.authorizationRejected { event(.authorizationRejected) }
				if suggested != nil { url = nil }
			} catch {}
			event(.closed)
			guard !Task.isCancelled else { return }
			var pause = max(suggested ?? 0, Double.random(in: delay...delay * 1.25))
			// Chunk large Retry-After values to keep Duration representable.
			while pause > 0 {
				let chunk = min(pause, 86400)
				do { try await Task.sleep(for: .seconds(chunk)) } catch { return }
				pause -= chunk
			}
			delay = min(delay * 2, 300)
		}
	}

	private static func listen(_ url: URL, authorization: String, event: (Event) -> Void) async throws {
		let (opened, continuation) = AsyncStream<Void>.makeStream()
		let config = URLSessionConfiguration.ephemeral
		config.httpShouldSetCookies = false
		config.urlCredentialStorage = nil
		let session = URLSession(configuration: config, delegate: SocketDelegate(continuation), delegateQueue: nil)
		var request = URLRequest(url: url)
		request.timeoutInterval = 30
		request.setValue(authorization, forHTTPHeaderField: "Authorization")
		let socket = session.webSocketTask(with: request)
		socket.maximumMessageSize = 4096
		defer { session.invalidateAndCancel() }
		try await withTaskCancellationHandler {
			try Task.checkCancellation()
			socket.resume()
			var iterator = opened.makeAsyncIterator()
			guard await iterator.next() != nil else {
				let http = socket.response as? HTTPURLResponse
				throw Failure(retryAfter: retryAfter(http) ?? ([401, 403, 404, 410].contains(http?.statusCode ?? 0) ? 300 : nil))
			}
			try Task.checkCancellation()
			event(.opened)
			while !Task.isCancelled {
				let frame = try await socket.receive()
				if isChange(frame) { event(.changed) }
			}
		} onCancel: {
			socket.cancel(with: .goingAway, reason: nil)
			session.invalidateAndCancel()
			continuation.finish()
		}
	}

	private final class SocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
		let opened: AsyncStream<Void>.Continuation
		init(_ opened: AsyncStream<Void>.Continuation) { self.opened = opened }
		func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
			opened.yield(())
			opened.finish()
		}
		func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) { opened.finish() }
		func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { opened.finish() }
		func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
						newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
	}
}
