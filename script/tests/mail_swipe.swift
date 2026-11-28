import AppKit

/// Real AppKit geometry with deterministic trackpad phases. These events stay in this process.
private final class Wheel: NSEvent {
	let hostWindow: NSWindow
	let point: CGPoint
	let dx: CGFloat
	let dy: CGFloat
	let eventPhase: NSEvent.Phase
	let momentum: NSEvent.Phase
	let natural: Bool
	init(_ window: NSWindow, _ point: CGPoint, _ phase: NSEvent.Phase, _ dx: CGFloat, _ dy: CGFloat,
		 momentum: NSEvent.Phase, natural: Bool) {
		(hostWindow, self.point, eventPhase, self.dx, self.dy, self.momentum, self.natural) = (window, point, phase, dx, dy, momentum, natural)
		super.init()
	}
	required init?(coder: NSCoder) { fatalError() }
	override var type: NSEvent.EventType { .scrollWheel }
	override var window: NSWindow? { hostWindow }
	override var locationInWindow: NSPoint { point }
	override var phase: NSEvent.Phase { eventPhase }
	override var momentumPhase: NSEvent.Phase { momentum }
	override var hasPreciseScrollingDeltas: Bool { true }
	override var scrollingDeltaX: CGFloat { dx }
	override var scrollingDeltaY: CGFloat { dy }
	override var isDirectionInvertedFromDevice: Bool { natural }
}

@main
private enum MailSwipeTests {
	@MainActor static func main() {
		_ = NSApplication.shared
		let bounds = NSRect(x: 0, y: 0, width: 360, height: 200)
		let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
		let scroll = NSScrollView(frame: bounds)
		window.contentView?.addSubview(scroll)
		let document = NSView(frame: bounds)
		scroll.documentView = document
		var updates: [CGFloat] = []
		var results: [MailSwipeGesture.Finish] = []
		var start: CGFloat = 0
		var canDelete = true
		let host = MessageSwipeReader.Host(MessageSwipeReader(target: { y in
			guard (0..<80).contains(y) else { return nil }
			return .init(id: "1", account: "fixture", allowsLeft: canDelete, startingOffset: start)
		}, update: { _, x in updates.append(x) }, finish: { _, _, result in results.append(result) }))
		host.frame = bounds
		document.addSubview(host)
		let point = host.convert(NSPoint(x: 45, y: 20), to: nil)
		@discardableResult func wheel(_ phase: NSEvent.Phase, _ dx: CGFloat = 0, _ dy: CGFloat = 0,
									  momentum: NSEvent.Phase = [], natural: Bool = true, at location: CGPoint? = nil) -> Bool {
			host.handle(Wheel(window, location ?? point, phase, dx, dy, momentum: momentum, natural: natural))
		}

		wheel(.began); precondition(wheel(.changed, -60, 1)); wheel(.ended)
		precondition(results == [.reveal(-88)])
		precondition(wheel([], -340, momentum: .began))
		precondition(results.count == 1 && updates.last == -60)
		start = -88
		wheel(.began); wheel(.changed, 76); wheel(.ended)
		precondition(results.last == .close)
		start = 0
		wheel(.began); wheel(.changed, -250); wheel(.ended)
		precondition(results.last == .perform)
		wheel(.began); wheel(.changed, 70); wheel(.ended)
		precondition(results.last == .reveal(88))
		wheel(.began); wheel(.changed, -330, natural: false); wheel(.cancelled)
		precondition(updates.last == 330 && results.last == .close)
		let beforeScroll = results.count
		wheel(.began); precondition(!wheel(.changed, 2, 15)); precondition(!wheel(.changed, -300, 4)); wheel(.ended)
		precondition(!wheel([], momentum: .began) && results.count == beforeScroll)
		let outside = host.convert(NSPoint(x: 40, y: 130), to: nil)
		wheel(.began, at: outside); precondition(!wheel(.changed, -330, at: outside)); wheel(.ended, at: outside)
		precondition(results.count == beforeScroll)
		let beforeDisabled = updates.count
		canDelete = false
		wheel(.began); wheel(.changed, -320); wheel(.ended)
		precondition(updates.count == beforeDisabled && results.last == .close)
		print("Verified partial and full swipes, direction, reversal, cancellation, vertical scrolling, momentum and row bounds.")
	}
}
