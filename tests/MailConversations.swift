import AppKit
import MailflareCore
import SQLite3
import SwiftUI
import WebKit
@testable import Sentlu

private final class FixtureCredentials: CredentialStore, @unchecked Sendable {
	func load(accountId: String) -> String? { "isolated-test-credential" }
	func save(accountId: String, secret: String) -> Bool { true }
	func delete(accountId: String) {}
}

@main @MainActor
enum MailConversationTests {
	static func main() async throws {
		guard Bundle.main.bundleIdentifier?.hasPrefix("com.sentlu.tests.") == true,
			  let directory = ProcessInfo.processInfo.environment["SENTLU_DATA_DIR"] else { fatalError("Use an isolated test profile") }
		_ = NSApplication.shared
		NSApp.setActivationPolicy(.prohibited)
		try await verifyPlaceholderDelay()
		let store = MailStore(credentials: FixtureCredentials())
		var db: OpaquePointer?
		precondition(sqlite3_open_v2(directory + "/mailflare.sqlite", &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
		defer { sqlite3_close(db) }
		let seed = """
			INSERT INTO accounts (id,email,display_name,server_url,session_url,api_url,download_url,jmap_account_id,created_at)
			SELECT id,id||'@example.invalid',id,'http://127.0.0.1:1','','','','a',0 FROM (SELECT 'A' AS id UNION ALL SELECT 'B');
			INSERT INTO mailboxes(account_id,id,name,parent_id,role)
			SELECT accounts.id,f.id,f.id,f.parent,f.role FROM accounts CROSS JOIN
			(SELECT 'work' id,NULL parent,NULL role UNION ALL SELECT 'in','work','inbox'
			UNION ALL SELECT 'out','work','sent' UNION ALL SELECT 'bin','work','trash'
			UNION ALL SELECT 'personal',NULL,NULL UNION ALL SELECT 'private','personal','inbox') f;
			INSERT INTO messages(account_id,id,thread_id,mailbox_id,from_name,preview,received_at,seen,rfc_message_id) VALUES
			('A','first','root','in','Crewdone','deneme mesaj',1,1,'root@example.invalid'),
			('A','second','root','in','Creweld','test 2',2,1,'second@example.invalid'),
			('A','last','root','out','Creweld','hop hop',4,1,'last@example.invalid'),
			('A','other','other-thread','in','Creweld','another subjectless message',3,1,NULL),
			('A','hidden','root','bin','Trash','deleted',5,1,NULL),
			('A','private','root','private','Personal','another address',6,1,NULL),
			('B','first','root','in','Another account','another account',7,1,NULL);
			UPDATE messages SET from_email='crew@example.invalid' WHERE account_id='A' AND id='first';
			UPDATE messages SET from_email='last@example.invalid' WHERE account_id='A' AND id='last';
			INSERT INTO bodies(account_id,id,html,message_id,references_json,fetched_at)
			SELECT account_id,id,preview,rfc_message_id,'[]',0 FROM messages WHERE id = 'first';
			UPDATE bodies SET to_json='[{"name":"Creweld","email":"reader@example.invalid"}]', cc_json='[{"name":"Editor","email":"editor@example.invalid"}]'
			WHERE account_id='A' AND id='first';
			INSERT INTO bodies(account_id,id,html,references_json,fetched_at) VALUES
			('A','last','hop hop<div>Signature</div><div class="mailflare-quote"><p>On Thursday, Crewdone wrote:</p><blockquote>deneme mesaj</blockquote></div>','["root@example.invalid"]',0);
			"""
		precondition(sqlite3_exec(db, seed, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(db)))
		store.accountList = try store.mailCore!.accounts()
		store.account = store.accountList.first { $0.id == "A" }
		store.activeViewID = nil
		store.refreshMailboxes(updateDock: false)
		store.sidebar = .mailbox("in")
		store.reload()
		let index = store.inboxConversations!
		precondition(index.rows.map(\.id) == ["second", "other"])
		let thread = index.members(for: "second")
		precondition(thread.map(\.summary.id) == ["first", "second", "last"])
		precondition(Set(store.actionIDs(for: "second")) == ["first", "second"])
		store.openInboxRow(index.rows[0])
		precondition(store.selectedID == "last" && store.selectedListRowID == "second")
		precondition(store.selectedMessage?.id == "last" && store.detail?.references == ["root@example.invalid"])
		let moveTarget = store.readerMoveTarget(for: thread.last!.summary)
		precondition(moveTarget.anchor.id == "second" && Set(moveTarget.ids) == ["first", "second"])
		let parent = thread.first { $0.rfcId == store.detail?.references.last }!.summary
		precondition(parent.id == "first")
		store.select(parent.id, notification: parent)
		try await verifyMessageHeader(message: parent, store: store, directory: directory)
		store.select("last", notification: thread.last!.summary)
		let reader = NSHostingView(rootView: ReaderView().environment(store).environment(\.colorScheme, .light))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 550), styleMask: [.borderless], backing: .buffered, defer: false)
		window.contentView = reader
		window.setFrameOrigin(NSPoint(x: -5000, y: 0))
		window.orderBack(nil)
		let web = try await waitForWebView(in: reader, containing: "hop hop")
		let scrollView = try readerScrollView(containing: web)
		let hidden = try await web.evaluateJavaScript("const q=document.querySelector('details'); !!q && !q.open && q.innerText.includes('Show quoted text') && !document.body.innerText.includes('deneme mesaj')")
		precondition(hidden as? Bool == true, "Quoted history must start collapsed")
		_ = try await web.evaluateJavaScript("document.querySelector('summary').click()")
		let shown = try await web.evaluateJavaScript("document.querySelector('details').open && document.body.innerText.includes('deneme mesaj')")
		precondition(shown as? Bool == true, "The original must be readable")
		try await verifyInstantDisclosure(in: reader, window: window, store: store, directory: directory)
		precondition(store.selectedListRowID == "second")
		let firstBody = try await waitForWebView(in: reader, containing: "deneme mesaj", excluding: "hop hop")
		let firstScrollView = try readerScrollView(containing: firstBody)
		precondition(firstScrollView === scrollView, "Opening another member must preserve the reader scroll view")
		store.select("last", notification: thread.last!.summary)
		reader.layoutSubtreeIfNeeded()
		precondition(mountedWebView(in: reader) === web && !web.isLoading, "The previous document must return on the first layout")
		let quotesStillOpen = try await web.evaluateJavaScript("document.querySelector('details').open")
		precondition(quotesStillOpen as? Bool == true, "Reopening must retain the rendered content")
		let lastScrollView = try readerScrollView(containing: web)
		precondition(lastScrollView === scrollView, "Reopening a member must preserve the reader scroll view")

		// Leave the entire conversation and return in dark mode.
		let darkReader = NSHostingView(rootView: ReaderView().environment(store).environment(\.colorScheme, .dark))
		window.contentView = darkReader
		let darkPage = try await waitForWebView(in: darkReader, containing: "hop hop")
		store.select("first", notification: parent)
		_ = try await waitForWebView(in: darkReader, containing: "deneme mesaj", excluding: "hop hop")
		store.select("other")
		darkReader.layoutSubtreeIfNeeded()
		store.select("last", notification: thread.last!.summary)
		darkReader.layoutSubtreeIfNeeded()
		precondition(mountedWebView(in: darkReader) === darkPage && !darkPage.isLoading, "A recent conversation must open immediately, including its dark appearance")
		let uncached = thread[1].summary
		store.select(uncached.id, notification: uncached)
		for _ in 0..<100 where store.detailLoadError == nil {
			try await Task.sleep(for: .milliseconds(20))
		}
		precondition(store.detailLoadError != nil && store.detail == nil, "A failed body must surface a retry (selection: \(store.selectedID ?? "none"))")
		precondition(sqlite3_exec(db, "INSERT INTO bodies(account_id,id,html,references_json,fetched_at) VALUES('A','second','recovered body','[]',0)", nil, nil, nil) == SQLITE_OK)
		store.select(uncached.id, notification: uncached)
		precondition(store.detail?.summary.id == uncached.id && store.detailLoadError == nil, "Reopening must retry the same failed message")
		store.select("last", notification: thread.last!.summary)
		darkReader.layoutSubtreeIfNeeded()
		let lastHeight = darkPage.frame.height
		for index in 1...7 {
			let id = "older-\(index)"
			let insert = """
				INSERT INTO messages(account_id,id,thread_id,mailbox_id,preview,received_at,seen) VALUES('A','\(id)','\(id)','private','\(id)',0,1);
				INSERT INTO bodies(account_id,id,html,references_json,fetched_at) VALUES('A','\(id)','\(id)','[]',0);
				"""
			precondition(sqlite3_exec(db, insert, nil, nil, nil) == SQLITE_OK)
			let summary = try store.mailCore!.messageSummary(accountId: "A", messageId: id)
			store.select(id, notification: summary)
			_ = try await waitForWebView(in: darkReader, containing: id)
		}
		store.select("last", notification: thread.last!.summary)
		darkReader.layoutSubtreeIfNeeded()
		guard let redrawn = mountedWebView(in: darkReader) else { fatalError("An older message must start drawing immediately") }
		precondition(redrawn !== darkPage && redrawn.frame.height == lastHeight, "Expected a new view at height \(lastHeight), got \(redrawn.frame) (reused \(redrawn === darkPage))")
		_ = try await waitForWebView(in: darkReader, containing: "hop hop")
		window.contentView = nil

		let inline = "<div>My answers</div><blockquote>First question</blockquote><p>First answer</p><blockquote>Second question</blockquote><p>Second answer</p>"
		let plain = "<div style='white-space: pre-wrap'>New reply\n\nOn Thursday, Crewdone wrote:\n&gt; Original\n&gt; signature</div>"
		for (html, shouldFold) in [(inline, false), (plain, true), ("<p>Favorite line</p><blockquote>A literary quotation</blockquote>", false)] {
			let host = NSHostingView(rootView: MessageWebView(html: html, mode: .asIs, foldsQuotes: true, contentHeight: .constant(100)))
			window.contentView = host
			let body = try await waitForWebView(in: host, containing: "")
			let folded = try await body.evaluateJavaScript("!!document.querySelector('details')")
			precondition(folded as? Bool == shouldFold, "Incorrect quote boundary")
		}
		store.selectAllAccounts()
		store.reload()
		for account in ["A", "B"] {
			let id = ViewMessageID.make(account: account, message: "first")
			let scoped = store.inboxConversations!.members(for: id)
			precondition(scoped.count == (account == "A" ? 3 : 0))
			precondition(scoped.allSatisfy { ViewMessageID.split($0.summary.id).account == account })
		}
		print("Verified conversation rows, scoped folder actions, latest sent reply, parent selection, centered dates, header disclosure, right-aligned message actions, reply recipients and forwarding, sender pictures, stable reader scrolling, the 250 ms skeleton delay, immediate light/dark reopens, and quote disclosure in the native reader.")
	}

	private static func verifyPlaceholderDelay() async throws {
		let clock = ContinuousClock()
		var firstShown: ContinuousClock.Instant?
		func placeholder(_ pending: Bool) -> some View {
			ZStack {
				Color.clear
				if pending {
					DelayedReaderPlaceholder { Color.gray.onAppear { firstShown = clock.now } }
				}
			}
		}
		let host = NSHostingView(rootView: placeholder(false))
		let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 180, height: 30), styleMask: [.borderless], backing: .buffered, defer: false)
		window.contentView = host
		window.orderBack(nil)
		host.rootView = placeholder(true)
		host.layoutSubtreeIfNeeded()
		try await Task.sleep(for: .milliseconds(80))
		host.rootView = placeholder(false)
		host.layoutSubtreeIfNeeded()
		try await Task.sleep(for: .milliseconds(300))
		precondition(firstShown == nil, "Fast loads must never mount the skeleton")
		let opened = clock.now
		host.rootView = placeholder(true)
		host.layoutSubtreeIfNeeded()
		while firstShown == nil && clock.now < opened + .seconds(2) {
			try await Task.sleep(for: .milliseconds(10))
		}
		guard let firstShown else { fatalError("A slow first load must show the skeleton") }
		precondition(firstShown - opened >= .milliseconds(250), "The skeleton appeared before 250 ms")
		window.orderOut(nil)
	}

	/// Track a lower sender's distinctive picture while clicking the first message in the real reader.
	private static func verifyInstantDisclosure(in reader: NSView, window: NSWindow, store: MailStore, directory: String) async throws {
		let fixture = ImageRenderer(content: Color(red: 1, green: 0, blue: 1).frame(width: 16, height: 16)).cgImage!
		let url = URL(fileURLWithPath: directory).appendingPathComponent("last-sender.png")
		try NSBitmapImageRep(cgImage: fixture).representation(using: .png, properties: [:])!.write(to: url)
		let saved = await store.avatars.setLocal(key: AvatarCache.contactKey("last@example.invalid"), from: url)
		precondition(saved)
		try await Task.sleep(for: .milliseconds(200))

		var headerInk: [Bool: Set<Int>] = [:]
		func visibleSenderY(expanded: Bool) -> Int? {
			reader.layoutSubtreeIfNeeded()
			window.displayIfNeeded()
			let image = reader.bitmapImageRepForCachingDisplay(in: reader.bounds)!
			reader.cacheDisplay(in: reader.bounds, to: image)
			let scale = CGFloat(image.pixelsWide) / reader.bounds.width
			// Sample the same area of the header on the first frame and once its body is ready.
			let headerTop = PaneHeader.height + 1
			let textTop = Int((headerTop + PaneHeader.height / 2) * scale)
			let textBottom = Int((headerTop + PaneHeader.height - 4) * scale)
			var ink = Set<Int>()
			for y in stride(from: textTop, to: textBottom, by: 2) {
				let background = image.colorAt(x: Int(62 * scale), y: y)!.usingColorSpace(.sRGB)!.redComponent
				for x in stride(from: Int(67 * scale), to: Int(165 * scale), by: 2) {
					let pixel = image.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!.redComponent
					if abs(pixel - background) > 0.1 { ink.insert(y * image.pixelsWide + x) }
				}
			}
			precondition(ink.count > 20, "The header's second line must be visible on the first frame")
			if let expected = headerInk[expanded] {
				precondition(ink.symmetricDifference(expected).count <= expected.count / 25, "The header changed after the disclosure click")
			} else {
				if let otherState = headerInk[!expanded] {
					precondition(ink.symmetricDifference(otherState).count > 30, "Opening must immediately replace the preview with the recipients")
				}
				headerInk[expanded] = ink
			}
			let x = Int(38 * scale)
			var first: Int?, last = 0
			for y in Int(2 * PaneHeader.height * scale)..<image.pixelsHigh {
				guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
					  min(c.redComponent, c.blueComponent) - c.greenComponent > 0.12 else { continue }
				if first == nil { first = y }
				last = y
			}
			return first.map { ($0 + last) / 2 }
		}

		func click(at x: CGFloat, top: CGFloat = 1.5 * PaneHeader.height + 1) {
			let point = reader.convert(NSPoint(x: x, y: reader.isFlipped ? top : reader.bounds.height - top), to: nil)
			for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
				window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
					timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
					context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
			}
		}

		let collapsed = visibleSenderY(expanded: false)!
		click(at: 160)
		precondition(store.selectedID == "first", "Selection must update in the click handler")
		precondition(visibleSenderY(expanded: true)! > collapsed + 5, "The message must expand on the first layout after the click")
		let firstPage = try await waitForWebView(in: reader, containing: "deneme mesaj", excluding: "hop hop")
		_ = visibleSenderY(expanded: true)
		let measured = firstPage.frame.height
		let bodyRect = reader.convert(firstPage.bounds, from: firstPage)
		let bodyTop = reader.isFlipped ? bodyRect.minY : reader.bounds.height - bodyRect.maxY
		let headerBottom = 2 * PaneHeader.height + 1
		let barHeight = bodyTop - headerBottom
		precondition(abs(barHeight - 24) <= 1, "The slim action bar must fit between the header and message body")
		let textInset = try await firstPage.evaluateJavaScript("getComputedStyle(document.getElementById('c')).paddingTop")
		precondition(textInset as? String == "6px", "Leave a compact gap before the text")
		let barRight = reader.bounds.maxX - 20
		for (title, inset): (String, CGFloat) in [("Reply", 226), ("Reply All", 156), ("Forward", 81)] {
			click(at: barRight - inset, top: headerBottom + barHeight / 2)
			let deadline = ContinuousClock.now + .seconds(4)
			while store.compose == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
			guard let draft = store.compose else { fatalError("Clicking \(title) above the message must open its composer") }
			precondition(draft.title == title && draft.quotedHTML.contains("deneme mesaj"))
			let to = Addresses.parse(draft.to).map(\.email), cc = Addresses.parse(draft.cc).map(\.email)
			switch title {
			case "Reply":
				precondition(draft.inReplyTo == "root@example.invalid" && to == ["crew@example.invalid"] && cc.isEmpty)
			case "Reply All":
				precondition(draft.inReplyTo == "root@example.invalid" && to == ["crew@example.invalid", "reader@example.invalid"] && cc == ["editor@example.invalid"])
			default:
				precondition(draft.inReplyTo == nil && to.isEmpty && cc.isEmpty && draft.subject.hasPrefix("Fwd:"))
			}
			precondition(mountedWebView(in: reader) === firstPage, "Using the action bar must leave its message open")
			store.closeComposer(draft.id)
		}
		// The date is the rightmost item in either state and also toggles the row.
		click(at: reader.bounds.width - 32)
		precondition(visibleSenderY(expanded: false)! == collapsed, "The message must collapse on the first layout after the click")
		click(at: reader.bounds.width - 32)
		precondition(store.compose == nil)
		precondition(visibleSenderY(expanded: true)! > collapsed + 5, "A second click must reopen the message immediately")
		precondition(mountedWebView(in: reader) === firstPage && firstPage.frame.height == measured && !firstPage.isLoading,
					 "A collapsed message must reuse its rendered page and measured height on the first layout")
	}

	private static func readerScrollView(containing web: WKWebView) throws -> NSScrollView {
		var ancestor = web.superview
		while let view = ancestor {
			if let scroll = view as? NSScrollView { return scroll }
			ancestor = view.superview
		}
		throw CocoaError(.fileReadUnknown)
	}

	private static func verifyMessageHeader(message: MessageSummary, store: MailStore, directory: String) async throws {
		let picture = ImageRenderer(content: Color.green.frame(width: 16, height: 16)).cgImage!
		let url = URL(fileURLWithPath: directory).appendingPathComponent("sender.png")
		try NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:])!.write(to: url)
		let saved = await store.avatars.setLocal(key: AvatarCache.contactKey(message.fromEmail), from: url)
		precondition(saved)
		func render(_ summary: MessageSummary, expanded: Bool, width: CGFloat) -> NSBitmapImageRep {
			let header = ReaderMessageHeader(message: summary, expanded: expanded, toggle: {})
				.environment(store).frame(width: width)
			return NSBitmapImageRep(cgImage: ImageRenderer(content: header).cgImage!)
		}
		var empty = message
		empty.preview = ""
		for width: CGFloat in [360, 650] {
			let closed = render(message, expanded: false, width: width), open = render(message, expanded: true, width: width)
			let closedWithoutPreview = render(empty, expanded: false, width: width)
			let openWithoutPreview = render(empty, expanded: true, width: width)
			precondition(closed.pixelsHigh == open.pixelsHigh && closed.pixelsWide == open.pixelsWide)
			// The right end of the timestamp stays centered on the same pixels in both states.
			var dateRows: [Int] = []
			for y in 0..<closed.pixelsHigh {
				for x in (closed.pixelsWide - 49)..<(closed.pixelsWide - 20) {
					let pixel = closed.colorAt(x: x, y: y)!
					precondition(pixel == open.colorAt(x: x, y: y), "The timestamp moved on disclosure")
					if pixel.alphaComponent > 0.2 { dateRows.append(y); break }
				}
			}
			guard let top = dateRows.first, let bottom = dateRows.last else { fatalError("Missing timestamp") }
			precondition(abs((top + bottom) / 2 - closed.pixelsHigh / 2) <= 2, "The timestamp must be vertically centered")
			var avatarPixels = 0, previewPixels = 0, changedMetadataPixels = 0
			for y in 0..<closed.pixelsHigh {
				for x in 0..<(closed.pixelsWide - 74) {
					let pixel = closed.colorAt(x: x, y: y)
					let expandedPixel = open.colorAt(x: x, y: y)
					precondition(expandedPixel == openWithoutPreview.colorAt(x: x, y: y), "The preview must disappear from the open header")
					if x < 60 {
						precondition(pixel == expandedPixel, "The sender photo must stay in place")
						if let c = pixel?.usingColorSpace(.sRGB), c.alphaComponent > 0.9 && c.greenComponent > 0.5 && c.redComponent < 0.3 {
							avatarPixels += 1
						}
					} else if y >= closed.pixelsHigh / 2 {
						if pixel != closedWithoutPreview.colorAt(x: x, y: y) { previewPixels += 1 }
						if pixel != expandedPixel { changedMetadataPixels += 1 }
					}
				}
			}
			precondition(avatarPixels > 800 && previewPixels > 50 && changedMetadataPixels > 50, "Expected an avatar, a collapsed preview and an expanded recipient line")
		}
	}

	private static func mountedWebView(in view: NSView) -> WKWebView? {
		if let web = view as? WKWebView { return web }
		return view.subviews.lazy.compactMap { mountedWebView(in: $0) }.first
	}

	private static func waitForWebView(in host: NSView, containing text: String, excluding: String? = nil) async throws -> WKWebView {
		let deadline = ContinuousClock.now + .seconds(10)
		repeat {
			host.layoutSubtreeIfNeeded()
			if let web = mountedWebView(in: host), !web.isLoading,
			   let body = try? await web.evaluateJavaScript("document.getElementById('c')?.innerText") as? String,
			   (text.isEmpty || body.contains(text)), !(excluding.map { body.contains($0) } ?? false) { return web }
			try await Task.sleep(for: .milliseconds(50))
		} while ContinuousClock.now < deadline
		throw NSError(domain: "MailConversations.WaitForWebView", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for rendered text ‘\(text)’"])
	}
}
