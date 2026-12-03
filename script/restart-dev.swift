import AppKit

let bundleIdentifier = "com.sentlu.macos.dev"

func waitFor(_ condition: () -> Bool) -> Bool {
	let deadline = ProcessInfo.processInfo.systemUptime + 8
	while !condition() {
		guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
		RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
	}
	return true
}

let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
for app in running { app.terminate() }
guard waitFor({ running.allSatisfy(\.isTerminated) }) else {
	fputs("Sentlu Dev is still open. Finish closing it before running again.\n", stderr)
	exit(EXIT_FAILURE)
}

if let path = CommandLine.arguments.dropFirst().first {
	let launcher = Process()
	launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
	launcher.arguments = [path]
	try launcher.run()
	launcher.waitUntilExit()
	guard launcher.terminationStatus == 0 else { exit(EXIT_FAILURE) }

	let expectedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
	guard waitFor({
		let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
		return apps.count == 1 && apps[0].bundleURL?.resolvingSymlinksInPath().path == expectedPath
	}) else {
		fputs("The newly built Sentlu Dev did not open.\n", stderr)
		exit(EXIT_FAILURE)
	}
}
