import AppKit
import Foundation

private final class LogoProtocol: URLProtocol, @unchecked Sendable {
	static let svg = Data(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><title>Demo</title><circle cx="24" cy="24" r="20" fill="blue"/></svg>"#.utf8)

	override class func canInit(with request: URLRequest) -> Bool { true }
	override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

	override func startLoading() {
		let path = request.url!.path
		let status: Int
		var headers = ["X-Sentlu-BIMI": "1", "X-Sentlu-BIMI-Max-Age": "120"]
		var body = Self.svg
		switch path {
		case "/api/messages/brand/bimi": status = 200
		case "/api/messages/absent/bimi": status = 204; body = Data()
		case "/api/messages/legacy/bimi": status = 404; body = Data(); headers = [:]
		case "/api/messages/oversized/bimi": status = 200; body = Data(repeating: 0, count: 65_537)
		default: preconditionFailure("Unexpected logo lookup")
		}
		precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer local-fixture")
		headers["Content-Type"] = "image/svg+xml"
		let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
		client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
		if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
		client?.urlProtocolDidFinishLoading(self)
	}

	override func stopLoading() {}
}

@main
struct BrandTests {
	@MainActor
	static func main() async {
		let configuration = URLSessionConfiguration.ephemeral
		configuration.protocolClasses = [LogoProtocol.self]
		let cache = MessageBrandCache(session: URLSession(configuration: configuration))
		func lookup(_ messageID: String, account: String = "workspace") -> MessageBrandCache.Lookup {
			MessageBrandCache.Lookup(accountID: account, server: "https://workspace.example/jmap?demo=1", messageID: messageID)!
		}
		precondition(MessageBrandCache.Lookup(accountID: "imap", server: "imap://imap.example", messageID: "1") == nil)
		precondition(MessageBrandCache.Lookup(accountID: "cleartext", server: "http://workspace.example", messageID: "1") == nil)
		precondition(lookup("folder/one#2").url.absoluteString == "https://workspace.example/api/messages/folder%2Fone%232/bimi")

		var credentialReads = 0
		func credential() -> String? { credentialReads += 1; return "local-fixture" }

		let brandLookup = lookup("brand")
		let first = Task { await cache.load(brandLookup, credential: credential) }
		let second = Task { await cache.load(brandLookup, credential: credential) }
		let (image, duplicate) = await (first.value, second.value)
		precondition(image != nil && image === duplicate && credentialReads == 1)
		var bounds = NSRect(x: 0, y: 0, width: 48, height: 48)
		precondition(image?.cgImage(forProposedRect: &bounds, context: nil, hints: nil) != nil)

		let absent = await cache.load(lookup("absent"), credential: credential)
		let repeatedMiss = await cache.load(lookup("absent"), credential: credential)
		precondition(absent == nil && repeatedMiss == nil && credentialReads == 2)
		let oversized = await cache.load(lookup("oversized"), credential: credential)
		precondition(oversized == nil && credentialReads == 3)
		let unsupported = await cache.load(lookup("legacy", account: "legacy"), credential: credential)
		let paused = await cache.load(lookup("brand", account: "legacy"), credential: credential)
		precondition(unsupported == nil && paused == nil && credentialReads == 4)
		let fromOtherAccount = await cache.load(lookup("brand", account: "second"), credential: credential)
		precondition(fromOtherAccount != nil && credentialReads == 5)
		cache.forget(account: "workspace")
		let reloaded = await cache.load(lookup("brand"), credential: credential)
		precondition(reloaded != nil && reloaded !== image && credentialReads == 6)

		// Optional run against the actual local Workspace process and its demo mailbox.
		let env = ProcessInfo.processInfo.environment
		if let key = env["SENTLU_TEST_BIMI_KEY"], let server = env["SENTLU_TEST_BIMI_ORIGIN"] {
			let local = MessageBrandCache()
			let brand = MessageBrandCache.Lookup(accountID: "local", server: server, messageID: "bimi-preview-local-verified")!
			let fallback = MessageBrandCache.Lookup(accountID: "local", server: server, messageID: "bimi-preview-local-fallback")!
			let verified = await local.load(brand) { key }
			let missing = await local.load(fallback) { key }
			precondition(verified != nil && missing == nil)
			print("Workspace → macOS: verified SVG decoded; missing mark keeps the fallback")
		}
		print("Message brand tests passed (scope, decoding, shared requests, cached misses, size limit and account reset)")
	}
}
