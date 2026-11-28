import SwiftUI

enum LeftSwipeAction: String {
	case trash, archive
	static let key = "mailListLeftSwipeAction"
}

/// Lock the gesture to one axis. Momentum must never move a second row or complete an action.
struct MailSwipeGesture {
	enum Axis { case undecided, horizontal, vertical }

	static let revealWidth: CGFloat = 88
	private(set) var axis: Axis = .undecided
	private var x: CGFloat = 0
	private var y: CGFloat = 0
	let startingOffset: CGFloat

	init(startingOffset: CGFloat) {
		self.startingOffset = startingOffset
	}

	mutating func advance(dx: CGFloat, dy: CGFloat, width: CGFloat, allowsLeft: Bool) -> CGFloat? {
		x += dx
		y += dy
		if axis == .undecided, max(abs(x), abs(y)) >= 5 {
			axis = abs(x) > 1.4 * abs(y) ? .horizontal : .vertical
		}
		guard axis == .horizontal else { return nil }
		let lower = allowsLeft && startingOffset <= 0 ? -width : 0
		let upper = startingOffset >= 0 ? width : 0
		return min(max(startingOffset + x, lower), upper)
	}

	enum Finish: Equatable { case close, reveal(CGFloat), perform }

	static func finish(offset: CGFloat, width: CGFloat) -> Finish {
		if abs(offset) >= max(revealWidth + 32, width * 0.55) { return .perform }
		if abs(offset) >= revealWidth / 2 { return .reveal(offset > 0 ? revealWidth : -revealWidth) }
		return .close
	}
}

struct MailSwipeTarget: Equatable {
	let id: String
	let account: String
	let allowsLeft: Bool
	let startingOffset: CGFloat
}

/// A SwiftUI ScrollView doesn't expose phased trackpad scrolls. Observe the list's NSScrollView
/// before it handles a wheel event, so native vertical scrolling and ordinary dragging stay intact.
struct MessageSwipeReader: NSViewRepresentable {
	var target: (CGFloat) -> MailSwipeTarget?
	var update: (MailSwipeTarget, CGFloat) -> Void
	var finish: (MailSwipeTarget, CGFloat, MailSwipeGesture.Finish) -> Void

	func makeNSView(context: Context) -> Host { Host(self) }
	func updateNSView(_ view: Host, context: Context) { view.reader = self }
	static func dismantleNSView(_ view: Host, coordinator: ()) { view.detach() }

	final class Host: NSView {
		var reader: MessageSwipeReader
		private var monitor: Any?
		private var target: MailSwipeTarget?
		private var gesture = MailSwipeGesture(startingOffset: 0)
		private var displacement: CGFloat = 0
		private var swallowMomentum = false

		init(_ reader: MessageSwipeReader) {
			self.reader = reader
			super.init(frame: .zero)
		}
		required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
		override var isFlipped: Bool { true }
		override func hitTest(_ point: NSPoint) -> NSView? { nil }

		override func viewDidMoveToWindow() {
			super.viewDidMoveToWindow()
			detach()
			guard window != nil else { return }
			monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
				self?.handle(event) == true ? nil : event
			}
		}

		func detach() {
			if let monitor { NSEvent.removeMonitor(monitor) }
			monitor = nil
			target = nil
			swallowMomentum = false
		}

		func handle(_ event: NSEvent) -> Bool {
			guard event.window === window, event.hasPreciseScrollingDeltas else { return false }
			if !event.momentumPhase.isEmpty { return swallowMomentum }
			if event.phase.contains(.began) {
				target = nil
				swallowMomentum = false
				guard let scroll = enclosingScrollView, let content = window?.contentView else { return false }
				let point = content.convert(event.locationInWindow, from: nil)
				guard let hit = content.hitTest(point), hit === scroll || hit.isDescendant(of: scroll),
					  let row = reader.target(convert(event.locationInWindow, from: nil).y) else { return false }
				target = row
				gesture = MailSwipeGesture(startingOffset: row.startingOffset)
				displacement = row.startingOffset
			}
			guard let row = target, !event.phase.isEmpty else { return false }
			let width = bounds.width
			if !event.phase.contains(.cancelled) {
				// Keep the row under the fingers even when natural scrolling is turned off.
				let dx = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
				if let offset = gesture.advance(dx: dx, dy: event.scrollingDeltaY, width: width, allowsLeft: row.allowsLeft),
				   displacement != offset {
					displacement = offset
					reader.update(row, offset)
				}
			}
			let handled = gesture.axis == .horizontal
			if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
				if handled {
					let result: MailSwipeGesture.Finish = event.phase.contains(.cancelled) ? .close : MailSwipeGesture.finish(offset: displacement, width: width)
					reader.finish(row, displacement, result)
				}
				swallowMomentum = handled
				target = nil
			}
			return handled
		}
	}
}
