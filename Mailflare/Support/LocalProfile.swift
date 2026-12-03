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

	#if DEBUG
	static func claimDevelopmentInstance() {
		guard identifier == "com.sentlu.macos.dev" else { return }
		let profileDirectory = directory
		do {
			try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
		} catch {
			fputs("Sentlu Dev could not create its profile directory: \(error.localizedDescription)\n", stderr)
			exit(EXIT_FAILURE)
		}
		let lockPath = profileDirectory.appendingPathComponent(".instance.lock").path
		let descriptor = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
		guard descriptor >= 0 else {
			perror("Sentlu Dev instance lock")
			exit(EXIT_FAILURE)
		}
		guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
			if errno == EWOULDBLOCK { exit(EXIT_SUCCESS) }
			perror("Sentlu Dev instance lock")
			exit(EXIT_FAILURE)
		}
		// Keep the lock open until this process exits.
	}
	#endif
}
