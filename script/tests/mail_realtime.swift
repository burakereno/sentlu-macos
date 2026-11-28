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
			let account = MailRealtime.Account(id: host, email: "fixture@example.test", origin: URL(string: "https://" + host)!)
			let selected = try await MailRealtime.discover(account, authorization: "Basic fixture", session: session)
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
	}
}
