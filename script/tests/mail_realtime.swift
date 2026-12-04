import Foundation

// Compile with MailOrigin.swift and MailRealtime.swift. All requests stay in URLProtocol.
private final class DiscoveryFixture: URLProtocol {
	override class func canInit(with request: URLRequest) -> Bool { true }
	override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
	override func startLoading() {
		precondition(request.url?.path == "/.well-known/jmap")
		precondition(request.value(forHTTPHeaderField: "Accept") == "application/json")
		precondition(request.value(forHTTPHeaderField: "Authorization") == "Basic fixture")
		let body: String
		switch request.url?.host {
		case "supported.example": body = #"{"sentluRealtimeUrl":"/jmap/realtime"}"#
		case "other.example": body = #"{"apiUrl":"/jmap/api","eventSourceUrl":"/jmap/events"}"#
		case "redirect.example": body = #"{"sentluRealtimeUrl":"wss://other.example/jmap/realtime"}"#
		default: preconditionFailure("unexpected request")
		}
		let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
		client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
		client?.urlProtocol(self, didLoad: Data(body.utf8))
		client?.urlProtocolDidFinishLoading(self)
	}
	override func stopLoading() {}
}

@main enum RealtimeTests {
	@MainActor static func main() async throws {
		let origin = URL(string: "https://workspace.example/.well-known/jmap")!
		let endpoint = URL(string: "wss://workspace.example/jmap/realtime")!
		for value in ["/jmap/realtime", "https://workspace.example/jmap/realtime", endpoint.absoluteString] {
			precondition(MailRealtime.endpoint(value, relativeTo: origin) == endpoint)
		}
		for value in ["ws://workspace.example/jmap/realtime", "wss://other.example/jmap/realtime",
					  "wss://user@workspace.example/jmap/realtime", "https://workspace.example:444/jmap/realtime",
					  "file:///jmap/realtime", "/jmap/realtime#part"] {
			precondition(MailRealtime.endpoint(value, relativeTo: origin) == nil)
		}
		let local = URL(string: "http://127.0.0.1:8181/.well-known/jmap")!
		precondition(MailRealtime.endpoint("/jmap/realtime", relativeTo: local)?.absoluteString == "ws://127.0.0.1:8181/jmap/realtime")
		precondition(MailRealtime.endpoint("ws://127.0.0.1:8182/jmap/realtime", relativeTo: local) == nil)

		let config = URLSessionConfiguration.ephemeral
		config.protocolClasses = [DiscoveryFixture.self]
		let session = URLSession(configuration: config)
		defer { session.invalidateAndCancel() }
		for host in ["supported.example", "other.example", "redirect.example"] {
			let selected = try await MailRealtime.discover(URL(string: "https://" + host)!, authorization: "Basic fixture", session: session)
			precondition(selected?.absoluteString == (host == "supported.example" ? "wss://supported.example/jmap/realtime" : nil))
		}
		let hint = #"{"type":"mail_changed"}"#
		precondition(MailRealtime.isChange(.string(hint)))
		for frame in [#"{"type":"new_mail","subject":"web-only"}"#, "{}", "invalid", #"{"type":5}"#] {
			precondition(!MailRealtime.isChange(.string(frame)))
		}
		precondition(!MailRealtime.isChange(.data(Data(hint.utf8))))
		let limit = HTTPURLResponse(url: origin, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "300"])
		precondition(MailRealtime.retryAfter(limit) == 300)
		print("Verified discovery credentials, optional capability fallback, endpoint origin, hint frames and retry delay.")
		func account(_ url: String) -> MailRealtime.Account? {
			MailRealtime.Account(id: url, email: "me@custom.example", serverURL: url)
		}
		let gmail = account("imap://IMAP.GMAIL.COM")!
		let icloud = account("imap://IMAP.MAIL.ME.COM")!
		precondition(gmail.transport == .imapIdle && icloud.transport == .imapIdle)
		precondition(account("https://workspace.example")?.transport == .workspace(URL(string: "https://workspace.example")!))
		for url in ["imap://imap.example.org", "imap://imap.gmail.com.example.org", "imap://imap.mail.me.com.example.org", "imap://imap.mail.me.com@other.example"] {
			precondition(account(url) == nil)
		}
		try await verifyIMAPWatch(gmail)
		try await verifyIMAPWatch(icloud)
		try await verifyUnsupportedIDLE(icloud)
	}

	@MainActor private static func verifyIMAPWatch(_ account: MailRealtime.Account) async throws {
		var connections = 0
		var hints: [MailRealtime.Event] = []
		var cancelled = false
		let realtime = MailRealtime(
			secret: { _ in preconditionFailure("IMAP should authenticate through the core") },
			listenToIMAP: { id, emit in
				precondition(id == account.id)
				connections += 1
				emit(.opened)
				if connections == 1 {
					emit(.changed)
					return nil
				}
				do { try await Task.sleep(for: .seconds(60)) }
				catch { cancelled = true }
				return nil
			},
			eventReceived: { id, event in
				precondition(id == account.id)
				hints.append(event)
			}
		)
		defer { realtime.setAccounts([]) }
		realtime.setAccounts([account])
		realtime.setAccounts([account])
		precondition(realtime.safetyInterval(for: account.id) == 300)
		precondition(realtime.safetyInterval(for: "other") == 1800)
		try await until { hints.count >= 3 }
		precondition(hints == [.opened, .changed, .closed])
		precondition(realtime.connected.isEmpty)
		try await until { realtime.connected.contains(account.id) }
		precondition(connections == 2 && hints == [.opened, .changed, .closed, .opened])
		realtime.setAccounts([])
		try await until { cancelled }
		precondition(realtime.connected.isEmpty && hints.count == 4)
		print("Verified change hints, fallback on disconnect, catch-up on reconnect and cancellation for \(account.id).")
	}

	@MainActor private static func verifyUnsupportedIDLE(_ account: MailRealtime.Account) async throws {
		var attempts = 0
		var events: [MailRealtime.Event] = []
		let realtime = MailRealtime(
			secret: { _ in preconditionFailure("IMAP should authenticate through the core") },
			listenToIMAP: { _, _ in
				attempts += 1
				return 6 * 60 * 60
			},
			eventReceived: { _, event in events.append(event) }
		)
		defer { realtime.setAccounts([]) }
		realtime.setAccounts([account])
		try await until { !events.isEmpty }
		realtime.setAccounts([account])
		// Wait past the normal first reconnect so ignoring the capability delay fails the test.
		try await Task.sleep(for: .seconds(3))
		precondition(attempts == 1 && events == [.closed])
		precondition(realtime.canReach(account.id) && !realtime.connected.contains(account.id))
		print("Verified polling remains eligible with no immediate IDLE retry when iCloud lacks the capability.")
	}

	@MainActor private static func until(_ condition: () -> Bool) async throws {
		let deadline = ContinuousClock.now + .seconds(6)
		while !condition() {
			precondition(ContinuousClock.now < deadline, "Timed out waiting for the IMAP watcher")
			try await Task.sleep(for: .milliseconds(10))
		}
	}
}
