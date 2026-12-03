import SwiftUI

// MARK: Window metrics

/// The height of a pane's top row. The message list's header and the reader's top row share it, so
/// their hairlines line up across the card.
enum PaneHeader {
	static let height: CGFloat = 52
}

enum WindowChromeMetrics {
	static let titlebarInset: CGFloat = 8
	static let searchHeight: CGFloat = 28
	static let titlebarHeight = searchHeight + 2 * titlebarInset
	static let cardInset: CGFloat = 6
	static let cardCornerRadius: CGFloat = 12
	/// Where the sidebar toggle starts: just past the traffic lights.
	static let sidebarToggleLeading: CGFloat = 84
}

/// Behind the titlebar controls, so only the empty band moves or resizes the window.
struct TitlebarDragRegion: NSViewRepresentable {
	func makeNSView(context: Context) -> Surface { Surface() }
	func updateNSView(_ view: Surface, context: Context) {}

	final class Surface: NSView {
		private var fillRestoration: (filledFrame: NSRect, previousFrame: NSRect)?

		override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

		override func mouseDown(with event: NSEvent) {
			guard let window, !window.styleMask.contains(.fullScreen) else { return }
			switch event.clickCount {
			case 1: window.performDrag(with: event)
			case 2: handleDoubleClick(in: window)
			default: break
			}
		}

		private func handleDoubleClick(in window: NSWindow) {
			switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
			case "None": break
			case "Minimize": window.performMiniaturize(nil)
			case "Fill": toggleFill(in: window)
			default: window.performZoom(nil)
			}
		}

		private func toggleFill(in window: NSWindow) {
			guard let screen = window.screen else { return }
			if let fillRestoration, window.frame == fillRestoration.filledFrame {
				self.fillRestoration = nil
				let restoredFrame = window.constrainFrameRect(fillRestoration.previousFrame, to: screen)
				window.setFrame(restoredFrame, display: true, animate: true)
			} else {
				let filledFrame = screen.visibleFrame
				guard window.frame != filledFrame else { return }
				fillRestoration = (filledFrame, window.frame)
				window.setFrame(filledFrame, display: true, animate: true)
			}
		}
	}
}

enum RailMetrics {
	/// The glyph size shared by the titlebar's buttons.
	static let iconSize: CGFloat = 17
}

// MARK: Buttons

/// The soft grey pill used for actions ("Discard", "Summarize"); `prominent` is the filled one.
struct PillButtonStyle: ButtonStyle {
	var prominent = false
	@Environment(\.isEnabled) private var isEnabled

	func makeBody(configuration: Configuration) -> some View {
		configuration.label
			.font(.system(size: 13, weight: .medium))
			.foregroundStyle(prominent ? AppTheme.prominentPillText : Color.primary)
			.padding(.horizontal, 14)
			.padding(.vertical, 7)
			.background(
				RoundedRectangle(cornerRadius: 10, style: .continuous)
					.fill(prominent ? AppTheme.prominentPillFill : AppTheme.railSelection.opacity(0.7))
			)
			.opacity(!isEnabled ? 0.45 : configuration.isPressed ? 0.7 : 1)
	}
}

extension ButtonStyle where Self == PillButtonStyle {
	static var pill: PillButtonStyle { PillButtonStyle() }
	static var pillProminent: PillButtonStyle { PillButtonStyle(prominent: true) }
}

/// A button drawn entirely by SwiftUI, dimmed while pressed. Used for rows and links.
struct LightButtonStyle: ButtonStyle {
	func makeBody(configuration: Configuration) -> some View {
		configuration.label.opacity(configuration.isPressed ? 0.5 : 1).contentShape(Rectangle())
	}
}

extension ButtonStyle where Self == LightButtonStyle {
	static var light: LightButtonStyle { LightButtonStyle() }
}

// MARK: Surfaces and fields

/// The surface for everything beside the message itself: summaries, chips, notices.
struct NoticeSurface: ViewModifier {
	var radius: CGFloat = 16
	func body(content: Content) -> some View {
		content
			.padding(.horizontal, 14)
			.padding(.vertical, 10)
			.background(AppTheme.composerContextFill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
	}
}

extension View {
	func noticeSurface(radius: CGFloat = 16) -> some View { modifier(NoticeSurface(radius: radius)) }
}

/// An input drawn as a soft rounded field.
struct CardFieldStyle: TextFieldStyle {
	func _body(configuration: TextField<Self._Label>) -> some View {
		configuration
			.textFieldStyle(.plain)
			.font(Typography.body)
			.padding(.horizontal, 12)
			.padding(.vertical, 10)
			.background(AppTheme.composerContextFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
			.overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppTheme.composerStroke, lineWidth: 1))
	}
}

extension TextFieldStyle where Self == CardFieldStyle {
	static var card: CardFieldStyle { CardFieldStyle() }
}

/// A secure field in the same soft box.
struct CardSecureField: View {
	var title: String
	@Binding var text: String

	var body: some View {
		SecureField(title, text: $text)
			.textFieldStyle(.plain)
			.font(Typography.body)
			.padding(.horizontal, 12)
			.padding(.vertical, 10)
			.background(AppTheme.composerContextFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
			.overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppTheme.composerStroke, lineWidth: 1))
	}
}

// MARK: Banner and empty state

struct BannerView: View {
	var title: String
	var onDismiss: () -> Void

	var body: some View {
		HStack(alignment: .top, spacing: 10) {
			HIcon(.junk, size: 15).foregroundStyle(.red).padding(.top, 1)
			Text(title)
				.font(Typography.notice)
				.fixedSize(horizontal: false, vertical: true)
				.textSelection(.enabled)
			Spacer(minLength: 8)
			Button(action: onDismiss) { HIcon(.close, size: 13) }
				.buttonStyle(.light).foregroundStyle(.secondary).help("Dismiss")
		}
		.padding(.horizontal, 16)
		.padding(.vertical, 12)
		.background(AppTheme.composerContextFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(AppTheme.cardStroke, lineWidth: 1))
		.frame(maxWidth: 520)
	}
}

/// A short confirmation card: an icon (or spinner), a title and the message it is about.
struct ToastView: View {
	var toast: Toast

	var body: some View {
		HStack(spacing: 10) {
			if toast.isProgress {
				ProgressView().controlSize(.small)
			} else {
				HIcon(toast.icon, size: 15).foregroundStyle(.green)
			}
			VStack(alignment: .leading, spacing: 1) {
				Text(toast.title).font(Typography.bodySemibold)
				if !toast.detail.isEmpty {
					Text(toast.detail).font(Typography.meta).foregroundStyle(.secondary).lineLimit(1)
				}
			}
		}
		.padding(.horizontal, 14)
		.padding(.vertical, 10)
		.frame(maxWidth: 320, alignment: .leading)
		.fixedSize(horizontal: true, vertical: false)
		.background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(AppTheme.cardStroke, lineWidth: 1))
	}
}

struct EmptyStateView: View {
	var icon: AppIcon
	var title: String
	var message: String?

	var body: some View {
		VStack(spacing: 10) {
			HIcon(icon, size: 34).foregroundStyle(.tertiary)
			Text(title).font(.system(size: 16, weight: .regular)).multilineTextAlignment(.center)
			if let message {
				Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
					.fixedSize(horizontal: false, vertical: true).frame(maxWidth: 380)
			}
		}
		.padding(28)
		.frame(maxWidth: .infinity, maxHeight: .infinity)
	}
}


// MARK: Window visibility

/// Shows or hides the window this view sits in, without closing its scene. SwiftUI opens every
/// scene at launch, so the app decides what is on screen from the sign-in state instead.
struct WindowVisibility: NSViewRepresentable {
	var isVisible: Bool

	final class Host: NSView {
		var isVisible = false { didSet { apply() } }
		override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); apply() }

		/// SwiftUI may order a scene's window front a moment after its view is attached, so the check
		/// repeats briefly instead of running once.
		func apply() {
			for delay in [0.0, 0.2, 0.6] {
				DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
					guard let self, let window else { return }
					if isVisible {
						if !window.isVisible {
							window.makeKeyAndOrderFront(nil)
							NSApp.activate(ignoringOtherApps: true)
						}
					} else if window.isVisible {
						window.orderOut(nil)
					}
				}
			}
		}
	}

	func makeNSView(context: Context) -> Host { Host() }
	func updateNSView(_ view: Host, context: Context) { view.isVisible = isVisible }
}


// MARK: Loader bar

/// A thin indeterminate bar for loading states: a short accent segment sweeping left to right
/// along a hairline. It always occupies its 2pt of height, so showing it never shifts the layout.
struct LoaderBar: View {
	var isActive: Bool
	/// Waits a moment before showing, so a load that finishes at once never flashes the bar (and
	/// never starts the animation, which redraws at the display's rate).
	@State private var isShown = false

	var body: some View {
		ZStack {
			if isActive && isShown {
				TimelineView(.animation) { timeline in
					GeometryReader { geo in
						let t = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.3) / 1.3
						let segment = geo.size.width * 0.35
						Capsule()
							.fill(Color.accentColor)
							.frame(width: segment)
							.offset(x: -segment + (geo.size.width + segment) * t)
					}
				}
			}
		}
		.frame(height: 2)
		.frame(maxWidth: .infinity)
		.task(id: isActive) {
			guard isActive else { isShown = false; return }
			try? await Task.sleep(for: .milliseconds(250))
			if !Task.isCancelled { isShown = true }
		}
		.background(isActive ? AppTheme.cardStroke : Color.clear)
		.clipped()
		.animation(.easeInOut(duration: 0.15), value: isActive)
		.accessibilityHidden(true)
	}
}


// MARK: Titlebar controls

/// A titlebar glyph button: the rail's glyph size in a 26pt square that lifts on hover.
struct TitlebarIconButton: View {
	static let size: CGFloat = 26

	var icon: AppIcon
	var help: String
	var tint: Color?
	var isActive = false
	var isEnabled = true
	/// Looks disabled but keeps its tooltip, to say why the button does nothing.
	var isDimmed = false
	/// For buttons at the window's right edge: the tooltip ends at the button instead of centring on it.
	var tooltipTrailing = false
	var tooltipAbove = false
	var iconSize: CGFloat = RailMetrics.iconSize
	/// Shows a spinner in place of the icon while work is under way.
	var isLoading = false
	var action: () -> Void

	@State private var isHovering = false

	var body: some View {
		Button(action: action) {
			Group {
				if isLoading { ProgressView().controlSize(.small).scaleEffect(0.7) } else { HIcon(icon, size: iconSize) }
			}
				.frame(width: Self.size, height: Self.size)
				.background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isHovering ? AppTheme.railSelection.opacity(0.6) : .clear))
				.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.disabled(!isEnabled)
		.opacity(isEnabled && !isDimmed ? 1 : 0.35)
		.foregroundStyle(tint ?? ((isActive || isHovering) && !isDimmed ? Color.primary : Color.secondary))
		.onHover { isHovering = $0 && isEnabled }
		.titlebarTooltip(help, isHovering: isHovering, trailing: tooltipTrailing, above: tooltipAbove)
		.accessibilityLabel(help)
	}
}

/// A titlebar menu drawn like `TitlebarIconButton`; with `primaryAction` it is a split button.
struct TitlebarMenu<Content: View>: View {
	var icon: AppIcon
	var help: String
	var tint: Color?
	var isEnabled = true
	var primaryAction: (() -> Void)?
	@ViewBuilder var content: Content

	@State private var isHovering = false

	var body: some View {
		let label = HIcon(icon, size: RailMetrics.iconSize)
			.frame(width: TitlebarIconButton.size, height: TitlebarIconButton.size)
			.background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isHovering ? AppTheme.railSelection.opacity(0.6) : .clear))
			.contentShape(Rectangle())
		Group {
			if let primaryAction {
				Menu { content } label: { label } primaryAction: { primaryAction() }
			} else {
				Menu { content } label: { label }
			}
		}
		.menuStyle(.button)
		.buttonStyle(.plain)
		.menuIndicator(.hidden)
		.fixedSize()
		.disabled(!isEnabled)
		.opacity(isEnabled ? 1 : 0.35)
		.foregroundStyle(tint ?? (isHovering ? Color.primary : Color.secondary))
		.onHover { isHovering = $0 && isEnabled }
		.titlebarTooltip(help, isHovering: isHovering)
		.accessibilityLabel(help)
	}
}

/// Shows help as soon as the pointer enters a titlebar control.
struct TitlebarTooltip: ViewModifier {
	var text: String
	var isHovering: Bool
	var trailing = false
	/// Opens above the control and starts at its leading edge, to stay inside a panel's bottom-left corner.
	var above = false

	func body(content: Content) -> some View {
		content
			.overlay(alignment: above ? .topLeading : trailing ? .topTrailing : .top) {
				if isHovering {
					Text(text)
						.font(.system(size: 11))
						.foregroundStyle(.primary)
						.fixedSize()
						.padding(.horizontal, 7)
						.padding(.vertical, 3)
						.background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
						.overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(AppTheme.cardStroke, lineWidth: 1))
						.offset(y: above ? -(TitlebarIconButton.size + 2) : TitlebarIconButton.size + 6)
						.allowsHitTesting(false)
				}
			}
			.zIndex(isHovering ? 1000 : 0)
	}
}

extension View {
	func titlebarTooltip(_ text: String, isHovering: Bool, trailing: Bool = false, above: Bool = false) -> some View {
		modifier(TitlebarTooltip(text: text, isHovering: isHovering, trailing: trailing, above: above))
	}
}

extension ClosedRange where Bound == CGFloat {
	func clamping(_ value: CGFloat) -> CGFloat { Swift.min(upperBound, Swift.max(lowerBound, value)) }
}

/// A transparent AppKit grab area. Mouse positions stay in window coordinates while the handle moves.
struct PaneResizeHandle: NSViewRepresentable {
	static let ruleWidth: CGFloat = 1
	static let grabWidth: CGFloat = 12
	let label: String
	let width: CGFloat
	let limits: ClosedRange<CGFloat>
	let preview: (CGFloat) -> Void
	/// A nil width ends the preview without replacing a preference constrained by the window.
	let commit: (CGFloat?) -> Void

	func makeNSView(context: Context) -> Handle { Handle(self) }
	func updateNSView(_ view: Handle, context: Context) { view.control = self }

	final class Handle: NSView {
		var control: PaneResizeHandle
		private var drag: (x: CGFloat, width: CGFloat)?
		private var lastWidth: CGFloat?

		init(_ control: PaneResizeHandle) {
			self.control = control
			super.init(frame: .zero)
			setAccessibilityElement(true)
			setAccessibilityRole(.splitter)
			setAccessibilityOrientation(.vertical)
			setAccessibilityLabel(control.label)
		}

		required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

		override var mouseDownCanMoveWindow: Bool { false }
		override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
		override func resetCursorRects() {
			super.resetCursorRects()
			addCursorRect(bounds, cursor: .resizeLeftRight)
		}

		override func mouseDown(with event: NSEvent) {
			drag = (event.locationInWindow.x, control.width)
			lastWidth = control.width
		}

		private func width(at event: NSEvent) -> CGFloat? {
			guard let drag else { return nil }
			return control.limits.clamping(drag.width + (event.locationInWindow.x - drag.x))
		}

		override func mouseDragged(with event: NSEvent) {
			guard let width = width(at: event), width != lastWidth else { return }
			lastWidth = width
			control.preview(width)
		}

		override func mouseUp(with event: NSEvent) {
			guard let width = width(at: event), let drag else { return }
			self.drag = nil
			lastWidth = nil
			control.commit(width == drag.width ? nil : width)
		}

		override func accessibilityValue() -> Any? { control.width }
		override func accessibilityPerformIncrement() -> Bool { adjust(by: 10) }
		override func accessibilityPerformDecrement() -> Bool { adjust(by: -10) }
		private func adjust(by delta: CGFloat) -> Bool {
			let width = control.limits.clamping(control.width + delta)
			guard width != control.width else { return false }
			control.commit(width)
			return true
		}
	}
}

/// Reports the enclosing scroll view's offset (points scrolled from the top) and visible height
/// every time it scrolls or resizes. It watches the scroll view's own clip view, which updates
/// during scrolling, unlike a layout preference.
struct ScrollObserver: NSViewRepresentable {
	var onChange: (_ offset: CGFloat, _ viewport: CGFloat) -> Void

	func makeNSView(context: Context) -> Host { Host(onChange: onChange) }
	func updateNSView(_ view: Host, context: Context) { view.onChange = onChange }

	final class Host: NSView {
		var onChange: (CGFloat, CGFloat) -> Void
		private var observers: [NSObjectProtocol] = []
		private var lastPosition: (offset: CGFloat, height: CGFloat)?

		init(onChange: @escaping (CGFloat, CGFloat) -> Void) {
			self.onChange = onChange
			super.init(frame: .zero)
		}

		required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

		override func viewDidMoveToWindow() {
			super.viewDidMoveToWindow()
			for token in observers { NotificationCenter.default.removeObserver(token) }
			observers.removeAll()
			lastPosition = nil
			guard window != nil else { return }
			// SwiftUI attaches the enclosing scroll view after it attaches the host.
			DispatchQueue.main.async { [weak self] in self?.attach() }
		}

		private func attach() {
			guard window != nil, observers.isEmpty, let clip = enclosingScrollView?.contentView else { return }
			clip.postsBoundsChangedNotifications = true
			clip.postsFrameChangedNotifications = true
			observers = [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification].map { name in
				NotificationCenter.default.addObserver(forName: name, object: clip, queue: .main) { [weak self] _ in self?.report() }
			}
			report()
		}

		private func report() {
			guard let scrollView = enclosingScrollView, let document = scrollView.documentView else { return }
			let clip = scrollView.contentView
			let offset = max(0, document.isFlipped ? clip.bounds.minY : document.frame.height - clip.bounds.maxY)
			let height = clip.bounds.height
			guard lastPosition?.offset != offset || lastPosition?.height != height else { return }
			lastPosition = (offset, height)
			onChange(offset, height)
		}

		deinit { for token in observers { NotificationCenter.default.removeObserver(token) } }
	}
}


// MARK: Skeleton

/// A grey placeholder bar that breathes while content loads.
struct SkeletonBar: View {
	var width: CGFloat?
	var height: CGFloat = 12
	@State private var isDim = false

	var body: some View {
		RoundedRectangle(cornerRadius: height / 2, style: .continuous)
			.fill(AppTheme.railSelection)
			.frame(width: width, height: height)
			.frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
			.opacity(isDim ? 0.35 : 0.8)
			.onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { isDim = true } }
	}
}
