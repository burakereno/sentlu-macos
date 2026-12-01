import Foundation

/// Bearer credentials are valid only at the account's own origin. The loopback
/// exception lets a local workspace run over HTTP without weakening other accounts.
enum MailOrigin {
	static func isLoopback(_ host: String?) -> Bool {
		["localhost", "127.0.0.1", "[::1]", "::1"].contains(host?.lowercased() ?? "")
	}

	static func server(_ value: String) -> URL? {
		let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !text.isEmpty else { return nil }
		let hasScheme = text.contains("://")
		guard var parts = URLComponents(string: hasScheme ? text : "https://" + text),
			  let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
		let local = isLoopback(host)
		if !hasScheme && local { parts.scheme = "http" }
		guard parts.scheme?.lowercased() == "https" || (local && parts.scheme?.lowercased() == "http") else { return nil }
		return parts.url
	}

	static func same(_ first: URL, _ second: URL) -> Bool {
		func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
		return first.scheme?.lowercased() == second.scheme?.lowercased()
			&& first.host?.lowercased() == second.host?.lowercased()
			&& second.host != nil && second.user == nil && second.password == nil && port(first) == port(second)
	}

	static let session = makeSession()

	static func makeSession(resourceTimeout: TimeInterval? = nil) -> URLSession {
		let configuration = URLSessionConfiguration.ephemeral
		configuration.httpShouldSetCookies = false
		if let resourceTimeout { configuration.timeoutIntervalForResource = resourceTimeout }
		return URLSession(configuration: configuration, delegate: Redirects(), delegateQueue: nil)
	}

	private final class Redirects: NSObject, URLSessionTaskDelegate {
		func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
						newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
			guard let origin = task.originalRequest?.url, let url = request.url, MailOrigin.same(origin, url) else {
				completionHandler(nil)
				return
			}
			completionHandler(request)
		}
	}
}
