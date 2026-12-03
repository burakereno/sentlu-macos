import AppKit
import SwiftUI
import WebKit
import MailflareCore
@testable import Sentlu

@main
@MainActor
struct PaneResizingTests {
	static func main() async throws {
		guard Bundle.main.bundleIdentifier?.hasPrefix("com.sentlu.tests.") == true,
			  ProcessInfo.processInfo.environment["SENTLU_DATA_DIR"] != nil else { fatalError("Isolated test profile required") }
		_ = NSApplication.shared
		NSApp.setActivationPolicy(.prohibited)
		let defaults = UserDefaults.standard
		defaults.set(264, forKey: "sidebarWidth")
		defaults.set(330, forKey: "listWidth")
		let store = MailStore()
		let row = MessageSummary(id: "resize", threadId: "t", mailboxId: "inbox", fromName: "Sender",
								 fromEmail: "sender@example.invalid", toDisplay: "", subject: "Resize", preview: "Preview",
								 receivedAt: 0, seen: true, flagged: false, hasAttachment: false)
		let html = "<table width='850'><tr><td>" + String(repeating: "Wrapped text ", count: 800) + "</td></tr></table>"
		store.messages = (0..<160).map { i in
			var message = row
			if i > 0 { message.id += String(i) }
			return message
		}
		store.selectedID = row.id
		store.detail = MessageDetail(summary: row, to: [], cc: [], replyTo: [], html: html,
									 hasRemoteContent: false, attachments: [], messageId: nil, references: [])
		let host = NSHostingView(rootView: ContentView().environment(store).environment(AppUpdater()))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1250, height: 700),
							  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
		window.contentView = host
		window.orderBack(nil)
		defer { window.orderOut(nil); window.contentView = nil }

		func settle() async throws {
			host.layoutSubtreeIfNeeded()
			try await Task.sleep(for: .milliseconds(40))
			host.layoutSubtreeIfNeeded()
		}
		func handles(in view: NSView) -> [PaneResizeHandle.Handle] {
			if let handle = view as? PaneResizeHandle.Handle { return [handle] }
			return view.subviews.flatMap { handles(in: $0) }
		}
		func handle(_ name: String) -> PaneResizeHandle.Handle {
			guard let found = handles(in: host).first(where: { $0.control.label == name }) else { fatalError("Missing \(name)") }
			return found
		}
		func exercise(_ label: String, _ key: String) async throws {
			let grip = handle(label)
			let start = grip.control.width
			let position = grip.convert(NSPoint(x: grip.bounds.midX, y: grip.bounds.midY), to: nil)
			for dx: CGFloat in [-5, 0, 5] {
				let point = host.convert(NSPoint(x: position.x + dx, y: position.y), from: nil)
				precondition(host.hitTest(point) === grip, "Grab area missed \(label) at \(dx)")
			}
			func event(_ type: NSEvent.EventType, _ dx: CGFloat) {
				let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: position.x + dx, y: position.y),
											   modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
											   windowNumber: window.windowNumber, context: nil, eventNumber: 1,
											   clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
				window.sendEvent(event)
			}
			let saved = defaults.double(forKey: key)
			event(.leftMouseDown, 0)
			for dx: CGFloat in [1, 74, -16, -120, 8, 700, 23] {
				event(.leftMouseDragged, dx)
				try await settle()
				let expected = grip.control.limits.clamping(start + dx)
				precondition(abs(grip.control.width - expected) < 0.1, "\(label) did not follow a drag to \(dx): \(grip.control.width), expected \(expected)")
				let current = grip.convert(NSPoint(x: grip.bounds.midX, y: grip.bounds.midY), to: nil)
				precondition(abs(current.x - position.x - (expected - start)) < 1, "Divider did not move with pane")
				precondition(defaults.double(forKey: key) == saved, "Saved an intermediate width")
			}
			event(.leftMouseUp, 23)
			try await settle()
			let final = grip.control.limits.clamping(start + 23)
			precondition(defaults.double(forKey: key) == (final == start ? saved : final))
		}

		func webView(in view: NSView) -> WKWebView? {
			if let web = view as? WKWebView { return web }
			return view.subviews.lazy.compactMap { webView(in: $0) }.first
		}

		func verifyReaderHeight() async throws {
			let deadline = ContinuousClock.now + .seconds(6)
			repeat {
				try await settle()
				if let web = webView(in: host), !web.isLoading,
				   let size = try await web.evaluateJavaScript("document.querySelector('#c')?.getBoundingClientRect().height ?? 0") as? Double,
				   size > 40, abs(web.frame.height - ceil(size)) <= 1 { return }
			} while ContinuousClock.now < deadline
			preconditionFailure("The HTML body did not settle at its rendered height")
		}

		try await verifyReaderHeight()
		let openedReader = webView(in: host)!
		try await settle()
		try await exercise("Sidebar", "sidebarWidth")
		try await exercise("Messages", "listWidth")
		window.setContentSize(NSSize(width: 925, height: 610))
		try await settle()
		let constrained = handle("Messages")
		precondition(constrained.control.width < defaults.double(forKey: "listWidth"))
		let old = defaults.double(forKey: "listWidth")
		try await exercise("Messages", "listWidth")
		precondition(defaults.double(forKey: "listWidth") == old, "A drag past the available width replaced the wider preference")
		window.setContentSize(NSSize(width: 550, height: 570))
		try await settle()
		precondition(handles(in: host).isEmpty && webView(in: host) === openedReader)
		window.setContentSize(NSSize(width: 1250, height: 710))
		try await settle()
		precondition(handle("Messages").control.width == old && webView(in: host) === openedReader)
		try await verifyReaderHeight()

		let composer = ComposeWindow()
		var draft = ComposeDraft()
		draft.body = "<p>Keep this text.</p>"
		composer.show(draft, store: store)
		defer { composer.show(nil, store: store) }
		guard let editorWindow = NSApp.windows.first(where: { $0.identifier == ComposeWindow.identifier }),
			  let content = editorWindow.contentView else { fatalError("Missing compose window") }
		let deadline = ContinuousClock.now + .seconds(6)
		while webView(in: content)?.isLoading != false || webView(in: content)?.frame.width == 0 {
			try await settle()
			precondition(ContinuousClock.now < deadline, "The editor did not finish loading")
		}
		guard let editor = webView(in: content) else { fatalError("Missing editor") }
		for size in [NSSize(width: 820, height: 680), NSSize(width: 550, height: 450), NSSize(width: 750, height: 585)] {
			editorWindow.setContentSize(size)
			content.layoutSubtreeIfNeeded()
			try await settle()
			let body = try await editor.evaluateJavaScript("document.querySelector('#ed')?.textContent")
			precondition(body as? String == "Keep this text." && abs(editor.frame.width - size.width) < 2)
		}
		print("Both dividers track in both directions; hit targets, limits, persistence, HTML layout, compact transitions and compose resizing passed.")
	}
}
