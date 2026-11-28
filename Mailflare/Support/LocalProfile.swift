import Foundation

enum LocalProfile {
	static let identifier = Bundle.main.bundleIdentifier ?? "com.sentlu.macos"

	static var directory: URL {
		#if DEBUG
		if let path = ProcessInfo.processInfo.environment["SENTLU_DATA_DIR"] {
			return URL(fileURLWithPath: path, isDirectory: true)
		}
		#endif
		let name = identifier == "com.sentlu.macos.dev" ? "Sentlu Dev" : "Sentlu"
		return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
			.appendingPathComponent(name, isDirectory: true)
	}
}
