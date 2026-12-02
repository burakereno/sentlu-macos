import SwiftUI

/// Owns the native window and lets the editor decide when a user close can proceed.
@MainActor
@Observable
final class ComposeWindow: NSObject, NSWindowDelegate {
	static let identifier = NSUserInterfaceItemIdentifier("sentlu.compose")
	private(set) var closeRequest = 0
	@ObservationIgnored private var window: NSWindow?
	@ObservationIgnored private var exitDecision: CheckedContinuation<Bool, Never>?
	var waitingForExit: Bool { exitDecision != nil }

	/// Wait for an outstanding queue write, or ask the editor to use its normal close flow.
	func prepareForExit(store: MailStore) async -> Bool {
		guard !waitingForExit else { return false }
		if let pending = store.composerWrite, !(await pending.value) { return false }
		if store.compose != nil {
			guard window != nil else { return false }
			let shouldClose = await withCheckedContinuation { continuation in
				exitDecision = continuation
				focus()
				closeRequest += 1
			}
			guard shouldClose else { return false }
		}
		if let pending = store.composerWrite, !(await pending.value) { return false }
		return store.compose == nil && store.persistHeldDrafts()
	}

	func finishExit(_ proceed: Bool) {
		let continuation = exitDecision
		exitDecision = nil
		continuation?.resume(returning: proceed)
	}


	func show(_ draft: ComposeDraft?, store: MailStore) {
		let anchoredTo = window ?? NSApp.keyWindow ?? NSApp.mainWindow
		if let window {
			window.delegate = nil
			window.close()
			window.contentViewController = nil
			self.window = nil
		}
		guard let draft else { finishExit(true); return }

		let visible = (anchoredTo?.screen ?? NSScreen.main)?.visibleFrame
		let width = min(680, max(540, (visible?.width ?? 728) - 48))
		let height = min(660, max(440, (visible?.height ?? 720) - 60))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
							  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
		window.title = draft.title
		window.identifier = Self.identifier
		window.contentMinSize = NSSize(width: 540, height: 440)
		window.tabbingMode = .disallowed
		window.isRestorable = false
		window.isReleasedWhenClosed = false
		window.delegate = self
		window.toolbarStyle = .unified
		window.titlebarSeparatorStyle = .line
		let host = NSHostingController(rootView: ComposeView(draft: draft, window: self).environment(store))
		host.sceneBridgingOptions = [.toolbars]
		window.contentViewController = host
		window.setContentSize(NSSize(width: width, height: height))
		if let screen = anchoredTo?.screen {
			let center = anchoredTo?.frame ?? screen.visibleFrame
			let size = window.frame.size
			let target = NSRect(x: center.midX - size.width / 2, y: center.midY - size.height / 2, width: size.width, height: size.height)
			window.setFrame(window.constrainFrameRect(target, to: screen), display: false)
		} else {
			window.center()
		}
		self.window = window
		focus()
	}

	func focus() {
		if window?.isMiniaturized == true { window?.deminiaturize(nil) }
		window?.makeKeyAndOrderFront(nil)
	}

	func windowShouldClose(_ sender: NSWindow) -> Bool {
		closeRequest += 1
		return false
	}
}

/// Defer quitting while a message still needs a decision or a durable local write.
@MainActor
final class ComposeQuitDelegate: NSObject, NSApplicationDelegate {
	let composer = ComposeWindow()
	weak var store: MailStore?
	private var checkingQuit = false

	func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
		guard let store else { return .terminateNow }
		if store.compose == nil && store.composerWrite == nil {
			return store.persistHeldDrafts() ? .terminateNow : .terminateCancel
		}
		guard !checkingQuit else { return .terminateCancel }
		checkingQuit = true
		// Keep the regular event loop running so WebKit can snapshot the body and SwiftUI
		// can present its sheet. Re-enter termination once the editor has closed.
		Task {
			let shouldQuit = await composer.prepareForExit(store: store)
			checkingQuit = false
			if shouldQuit { sender.terminate(nil) }
		}
		return .terminateCancel
	}
}
