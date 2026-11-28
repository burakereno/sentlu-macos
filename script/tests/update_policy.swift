import Foundation

// Stand-ins for app services. This executable exercises the real updater without reading any user credentials.
enum ReadingSettings { static let autoCheckUpdates = false }
struct KeychainCredentialStore {
	init(service: String) {}
	func load(accountId: String) -> String? { nil }
	func remove(accountId: String) -> Bool { true }
	func save(accountId: String, secret: String) -> Bool { true }
}

private class FixtureProtocol: URLProtocol {
	class var publicRelease: Bool { false }
	override class func canInit(with request: URLRequest) -> Bool { true }
	override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
	override func startLoading() {
		let authorized = request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture"
		let json = #"{"tag_name":"v2.1.0","draft":false,"prerelease":false,"assets":[{"name":"Sentlu.dmg","id":40,"browser_download_url":"https://github.com/installer"},{"name":"Sentlu.dmg.update.json","id":41,"browser_download_url":"https://github.com/manifest"},{"name":"Sentlu.zip","id":42,"browser_download_url":"https://unrelated.invalid/archive.zip"}]}"#
		let response = HTTPURLResponse(url: request.url!, statusCode: (Self.publicRelease || authorized) ? 200 : 404, httpVersion: nil, headerFields: nil)!
		client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
		client?.urlProtocol(self, didLoad: Data(json.utf8))
		client?.urlProtocolDidFinishLoading(self)
	}
	override func stopLoading() {}
}

private final class PublicFixture: FixtureProtocol {
	override class var publicRelease: Bool { true }
}

@main
enum UpdatePolicyTests {
	@MainActor static func main() async throws {
		let config = URLSessionConfiguration.ephemeral
		config.protocolClasses = [FixtureProtocol.self]
		let session = URLSession(configuration: config)
		defer { session.invalidateAndCancel() }
		let publicLookup = try await AppUpdater.latestRelease(token: nil, session: session)
		precondition(publicLookup == nil)
		let privateLookup = try await AppUpdater.latestRelease(token: "fixture", session: session)
		guard let release = privateLookup else { fatalError("Private release was unavailable") }
		let publicConfig = URLSessionConfiguration.ephemeral
		publicConfig.protocolClasses = [PublicFixture.self]
		let publicSession = URLSession(configuration: publicConfig)
		defer { publicSession.invalidateAndCancel() }
		let anonymousRelease = try await AppUpdater.latestRelease(token: nil, session: publicSession)
		precondition(anonymousRelease == release)
		precondition(release.version == "2.1.0" && release.zipURL == URL(string: "https://api.github.com/repos/\(AppUpdater.repository)/releases/assets/42"))
		let binary = AppUpdater.releaseRequest(release.zipURL, accept: "application/octet-stream", token: "fixture")
		precondition(binary.value(forHTTPHeaderField: "Accept") == "application/octet-stream")
		precondition(binary.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
		for raw in ["https://unrelated.invalid/download", "http://api.github.com/test", "https://api.github.com/repos/other/project/releases/assets/42"] {
			let request = AppUpdater.releaseRequest(URL(string: raw)!, accept: "application/octet-stream", token: "fixture")
			precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
		}
		var download = binary
		download.url = URL(string: "https://release-assets.githubusercontent.com/file")
		let sanitized = ReleaseRedirects.redirect(from: binary.url, to: download)
		precondition(sanitized != nil && sanitized?.value(forHTTPHeaderField: "Authorization") == nil)
		for raw in ["https://unrelated.invalid/download", "http://release-assets.githubusercontent.com/file"] {
			download.url = URL(string: raw)
			precondition(ReleaseRedirects.redirect(from: binary.url, to: download) == nil)
		}
		print("Verified public and private release lookup, ZIP selection, credential scope and download redirects.")
	}
}
