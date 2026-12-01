import AppKit
import Foundation
import Observation
import Security

/// Updates Sentlu from the GitHub releases of `repository`. Each release carries a zip
/// ("Sentlu v1.2.0.zip") holding Sentlu.app; its version comes from the release tag.
/// Installing downloads the zip next to the running app, checks that the new app is signed by the
/// same developer, swaps it in place and relaunches.
@MainActor
@Observable
final class AppUpdater {
	struct Release: Equatable {
		let version: String
		let zipURL: URL
		let pageURL: URL?
	}

	enum Phase: Equatable {
		case idle
		case downloading
		case installing
		case failed(String)
	}

	static let repository = Bundle.main.object(forInfoDictionaryKey: "SentluUpdateRepository") as? String ?? "burakereno/sentlu-macos"
	private static let checkInterval: Duration = .seconds(6 * 60 * 60)
	private let credentials = KeychainCredentialStore(service: "updates")
	private static let network = URLSession(configuration: .ephemeral, delegate: ReleaseRedirects(), delegateQueue: nil)
	@ObservationIgnored private var lookup: Task<Release?, Error>?
	private(set) var accessMessage: String?

	func setAccessToken(_ input: String) {
		let token = input.trimmingCharacters(in: .whitespacesAndNewlines)
		let saved = token.isEmpty ? credentials.remove(accountId: Self.repository) : credentials.save(accountId: Self.repository, secret: token)
		if saved { lookup?.cancel(); lookup = nil; available = nil }
		accessMessage = saved ? (token.isEmpty ? "Update token removed." : "Update token saved in Keychain.") : "Keychain could not save this change."
	}

	/// The newer release, once a check found one.
	private(set) var available: Release?
	private(set) var phase: Phase = .idle
	@ObservationIgnored var prepareForRestart: () async -> Bool = { true }

	static var currentVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

	// MARK: Checking

	/// Checks at launch and then every few hours while the app runs.
	func checkPeriodically() async {
		while !Task.isCancelled {
			if ReadingSettings.autoCheckUpdates { await check(userInitiated: false) }
			try? await Task.sleep(for: Self.checkInterval)
		}
	}

	/// Looks up the latest release. A check the user asked for reports when there is nothing new.
	func check(userInitiated: Bool = true) async {
		#if DEBUG
		if Bundle.main.bundleIdentifier == "com.sentlu.macos.dev", ProcessInfo.processInfo.environment["SENTLU_UPDATE_FEED"] == nil {
			if userInitiated { alert("Sentlu Dev", "Build the app locally to update this development copy.") }
			return
		}
		#endif
		do {
			let task: Task<Release?, Error>
			if let lookup { task = lookup } else {
				let token = credentials.load(accountId: Self.repository)
				task = Task { try await Self.latestRelease(token: token) }
				lookup = task
			}
			defer { if lookup == task { lookup = nil } }
			let release = try await task.value
			guard !task.isCancelled else { return }
			if let release, Self.isVersion(release.version, newerThan: Self.currentVersion) {
				available = release
			} else {
				available = nil
				if userInitiated {
					if release == nil {
						alert("No release available", "If this is a private release, add a GitHub token in Version settings. Installed version: \(Self.currentVersion).")
					} else {
						alert("Sentlu is up to date", "Version \(Self.currentVersion) is the latest.")
					}
				}
			}
		} catch {
			if userInitiated { alert("Could not check for updates", error.localizedDescription) }
		}
	}

	static func latestRelease(token: String?, session: URLSession? = nil) async throws -> Release? {
		var url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
		#if DEBUG
		// Debug builds can read a local feed to try an update without publishing a release.
		if let feed = ProcessInfo.processInfo.environment["SENTLU_UPDATE_FEED"], let local = URL(string: feed), ReleaseRedirects.isLoopback(local) { url = local }
		#endif
		let request = releaseRequest(url, accept: "application/vnd.github+json", token: token)
		let (data, response) = try await (session ?? network).data(for: request)
		let status = (response as? HTTPURLResponse)?.statusCode ?? 0
		// No published release yet.
		if status == 404 { return nil }
		guard status == 200 else { throw UpdateError("GitHub answered with status \(status).") }

		struct Payload: Decodable {
			struct Asset: Decodable {
				let id: Int64?
				let name: String
				let browser_download_url: URL
			}
			let tag_name: String
			let name: String?
			let html_url: URL?
			let draft: Bool
			let prerelease: Bool
			let assets: [Asset]
		}
		let payload = try JSONDecoder().decode(Payload.self, from: data)
		guard !payload.draft, !payload.prerelease,
			let zip = payload.assets.first(where: { $0.name.lowercased().hasSuffix(".zip") }),
			let version = version(in: payload.tag_name) ?? payload.name.flatMap(version(in:)) ?? version(in: zip.name)
		else { return nil }
		#if DEBUG
		if ReleaseRedirects.isLoopback(url) {
			guard ReleaseRedirects.sameOrigin(url, zip.browser_download_url) else { throw UpdateError("Unexpected update download location.") }
			return Release(version: version, zipURL: zip.browser_download_url, pageURL: nil)
		}
		#endif
		guard let id = zip.id, id > 0, let endpoint = URL(string: "https://api.github.com/repos/\(repository)/releases/assets/\(id)") else {
			throw UpdateError("The release is missing its GitHub download link.")
		}
		return Release(version: version, zipURL: endpoint, pageURL: payload.html_url?.host == "github.com" && payload.html_url?.scheme == "https" ? payload.html_url : nil)
	}

	static func releaseRequest(_ url: URL, accept: String, token: String?) -> URLRequest {
		var request = URLRequest(url: url)
		request.setValue(accept, forHTTPHeaderField: "Accept")
		request.setValue("Sentlu/\(currentVersion)", forHTTPHeaderField: "User-Agent")
		request.cachePolicy = .reloadIgnoringLocalCacheData
		if url.scheme == "https", url.host == "api.github.com", url.port == nil, url.user == nil, url.password == nil,
		   url.path.hasPrefix("/repos/\(repository)/releases/"), let token, !token.isEmpty {
			request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
		}
		return request
	}

	/// The first dotted number in a tag or file name: "v1.2.0" and "Sentlu.v1.2.0.zip" give "1.2.0".
	nonisolated static func version(in text: String) -> String? {
		guard let range = text.range(of: #"\d+(\.\d+)*"#, options: .regularExpression) else { return nil }
		return String(text[range])
	}

	nonisolated static func isVersion(_ a: String, newerThan b: String) -> Bool {
		let x = a.split(separator: ".").map { Int($0) ?? 0 }
		let y = b.split(separator: ".").map { Int($0) ?? 0 }
		for i in 0..<max(x.count, y.count) {
			let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
			if l != r { return l > r }
		}
		return false
	}

	// MARK: Installing

	/// Downloads the available release, replaces the running app with it and relaunches.
	func install() async {
		guard let release = available, phase != .downloading, phase != .installing else { return }
		let appURL = Bundle.main.bundleURL
		do {
			guard !appURL.path.contains("/AppTranslocation/") else {
				throw UpdateError("Move Sentlu to the Applications folder, open it from there, then update.")
			}
			guard FileManager.default.isWritableFile(atPath: appURL.deletingLastPathComponent().path) else {
				throw UpdateError("Sentlu can't write to \(appURL.deletingLastPathComponent().path).")
			}
			phase = .downloading
			// A scratch folder on the app's own volume, so the final swap is a rename.
			let work = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: appURL, create: true)
			defer { try? FileManager.default.removeItem(at: work) }
			let request = Self.releaseRequest(release.zipURL, accept: "application/octet-stream", token: credentials.load(accountId: Self.repository))
			let (download, response) = try await Self.network.download(for: request)
			guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError("The download failed.") }
			let zip = work.appendingPathComponent("update.zip")
			try FileManager.default.moveItem(at: download, to: zip)

			phase = .installing
			let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
			try await Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
			let newApp = try Self.findApp(in: unpacked)
			try Self.verify(newApp, version: release.version)
			try await Self.run("/usr/sbin/spctl", ["--assess", "--type", "execute", newApp.path])
			guard await prepareForRestart() else { phase = .idle; return }
			_ = try FileManager.default.replaceItemAt(appURL, withItemAt: newApp)
			relaunch(appURL)
		} catch {
			phase = .failed(error.localizedDescription)
		}
	}

	private static func findApp(in folder: URL) throws -> URL {
		let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
		if let app = items.first(where: { $0.pathExtension == "app" }) { return app }
		// A zip made from a folder holding the app.
		for item in items where (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
			if let app = try? FileManager.default.contentsOfDirectory(at: item, includingPropertiesForKeys: nil).first(where: { $0.pathExtension == "app" }) {
				return app
			}
		}
		throw UpdateError("The update doesn't contain Sentlu.app.")
	}

	/// Accept only Sentlu's distribution signature, including on Macs running a local build.
	private static func verify(_ app: URL, version: String) throws {
		guard let bundle = Bundle(url: app), bundle.bundleIdentifier == Bundle.main.bundleIdentifier else {
			throw UpdateError("The update is not Sentlu.")
		}
		guard let packaged = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
			packaged == version, Self.isVersion(packaged, newerThan: currentVersion) else {
			throw UpdateError("The downloaded app has an unexpected version.")
		}
		let publisher = #"anchor apple generic and identifier "com.sentlu.macos" and certificate leaf[subject.OU] = "66K3EFBVB6" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#
		var requirement: SecRequirement?
		var staticCode: SecStaticCode?
		guard SecRequirementCreateWithString(publisher as CFString, [], &requirement) == errSecSuccess, let requirement,
			SecStaticCodeCreateWithPath(app as CFURL, [], &staticCode) == errSecSuccess, let staticCode,
			SecStaticCodeCheckValidity(staticCode, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate), requirement) == errSecSuccess
		else { throw UpdateError("The update does not have Sentlu’s Developer ID signature.") }
	}

	/// Opens the new copy once this process has exited, then quits.
	private func relaunch(_ appURL: URL) {
		let process = Process()
		process.executableURL = URL(fileURLWithPath: "/bin/sh")
		process.arguments = ["-c", "while /bin/kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$0\"", appURL.path]
		try? process.run()
		NSApp.terminate(nil)
	}

	private static func run(_ tool: String, _ arguments: [String]) async throws {
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
			let process = Process()
			process.executableURL = URL(fileURLWithPath: tool)
			process.arguments = arguments
			process.terminationHandler = { p in
				if p.terminationStatus == 0 { continuation.resume() } else {
					continuation.resume(throwing: UpdateError("\((tool as NSString).lastPathComponent) failed (\(p.terminationStatus)).")) }
			}
			do { try process.run() } catch { continuation.resume(throwing: error) }
		}
	}

	private func alert(_ title: String, _ message: String) {
		let alert = NSAlert()
		alert.messageText = title
		alert.informativeText = message
		alert.runModal()
	}
}

final class ReleaseRedirects: NSObject, URLSessionTaskDelegate {
	static func isLoopback(_ url: URL) -> Bool {
		["http", "https"].contains(url.scheme) && ["localhost", "127.0.0.1", "[::1]"].contains(url.host)
	}

	static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
		a.scheme == b.scheme && a.host == b.host && a.port == b.port && b.user == nil && b.password == nil
	}

	static func redirect(from origin: URL?, to request: URLRequest) -> URLRequest? {
		guard let url = request.url, url.user == nil, url.password == nil else { return nil }
		let githubHosts = ["github.com", "api.github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
		var allowed = url.scheme == "https" && url.port == nil && githubHosts.contains(url.host ?? "")
		#if DEBUG
		if let origin, isLoopback(origin) { allowed = sameOrigin(origin, url) }
		#endif
		guard allowed else { return nil }
		var sanitized = request
		sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
		return sanitized
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
					newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
		completionHandler(Self.redirect(from: task.originalRequest?.url, to: request))
	}
}

struct UpdateError: LocalizedError {
	let errorDescription: String?
	init(_ message: String) { errorDescription = message }
}
