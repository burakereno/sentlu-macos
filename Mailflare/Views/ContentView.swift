import SwiftUI
import MailflareCore

struct RootView: View {
	@Environment(MailStore.self) private var store
	@Environment(\.openWindow) private var openWindow

	var body: some View {
		Group {
			switch store.phase {
			case .ready: ContentView()
			// No account: the sign-in form sits alone in the middle of the window, with no popup.
			case .signedOut:
				ZStack {
					AppTheme.background
					if !store.unavailableKeychains.isEmpty && store.reauthenticationAccount == nil {
						VStack(spacing: 14) {
							HIcon(.lock, size: 26)
							Text("Unlock your keychain to open your mail.")
							Button("Try Again") { store.retryKeychainAccess() }
						}
					} else {
						SignInView(isPopup: false)
							.id(store.reauthenticationAccount?.id)
					}
				}
				.ignoresSafeArea()
			case .connecting: AppTheme.background
			}
		}
		// A background notification can mark mail read without bringing up a window.
		.background(WindowVisibility(isVisible: store.phase != .connecting && !store.backgroundNotificationLaunch))
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.willBecomeActiveNotification)) { _ in
			store.backgroundNotificationLaunch = false
		}
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
			store.retryKeychainAccess(onActivation: true)
		}
		.background(MovableByBackground(isOn: store.phase == .signedOut))
		.onAppear {
			store.presentMailWindow = { [openWindow] in
				NSApp.activate(ignoringOtherApps: true)
				if let window = NSApp.windows.first(where: {
					$0.canBecomeMain && $0.sheetParent == nil && !($0 is NSPanel) && $0.identifier != ComposeWindow.identifier
				}) {
					if window.isMiniaturized { window.deminiaturize(nil) }
					window.makeKeyAndOrderFront(nil)
				} else {
					openWindow(id: "main")
				}
			}
		}
	}
}

/// Lets the window be dragged by its empty background, for the sign-in screen, which has no titlebar to grab.
private struct MovableByBackground: NSViewRepresentable {
	var isOn: Bool

	final class Host: NSView {
		var isOn = false { didSet { window?.isMovableByWindowBackground = isOn } }
		override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.isMovableByWindowBackground = isOn }
	}

	func makeNSView(context: Context) -> Host { Host() }
	func updateNSView(_ view: Host, context: Context) { view.isOn = isOn }
}

/// The window: a translucent chrome holding the titlebar band and the sidebar, with
/// one rounded card set into it for the message list and the reader.
struct ContentView: View {
	@Environment(MailStore.self) private var store

	var body: some View {
		GeometryReader { proxy in
			MailPanes(windowWidth: proxy.size.width)
				.frame(width: proxy.size.width, height: proxy.size.height)
		}
		.environment(\.messageAvatars, store.settingsPage == nil ? store.messageAvatarDirectory : MessageAvatarDirectory())
	}
}

private struct MailPanes: View {
	let windowWidth: CGFloat
	@Environment(MailStore.self) private var store
	@State private var isSidebarVisible = true
	/// Whether the sidebar was showing when the assistant expanded, so shrinking it brings it back.
	@State private var sidebarBeforeExpand: Bool?
	/// The sidebar shown over the content, when the window is too narrow to dock it.
	@State private var drawerOpen = false
	@AppStorage("listWidth") private var listWidth: Double = 330
	@AppStorage("sidebarWidth") private var sidebarWidth: Double = 264
	@AppStorage(NotificationSettings.enabledKey) private var notificationsOn = true
	@State private var liveListWidth: CGFloat?
	@State private var liveSidebarWidth: CGFloat?
	@FocusState private var searchFocused: Bool
	@Environment(\.undoManager) private var undoManager
	@Environment(\.colorScheme) private var colorScheme
	@AppStorage(AppAppearance.key) private var appearance = AppAppearance.system.rawValue

	/// Dark Glass: the columns stay light inside the dark window.
	private var columnScheme: ColorScheme? { (AppAppearance(rawValue: appearance) ?? .system).lightColumns ? .light : nil }

	private var columns: some View {
		let inset = WindowChromeMetrics.cardInset
		let total = windowWidth
		let expanded = store.chatFillsWindow && layout.chatDocked
		// Expanded, the sidebar can stay beside the assistant; the toggle shows and hides it.
		let sideDocked = sidebarDocked
		let sideW = dockedSidebarW
		let keptSidebar = expanded && sideDocked
		// The mail columns' own width: the window less the assistant's usual column.
		let mailWidth = max(0, total - (store.chatVisible && layout.chatDocked ? AIChatPanel.width + inset : 0))
		// Expanded, the assistant takes the whole window, less the same inset on its left as on its right.
		let chatWidth = expanded ? max(AIChatPanel.width, total - inset * 2 - (keptSidebar ? sideW : 0)) : AIChatPanel.width
		return HStack(spacing: 0) {
			HStack(spacing: 0) {
				if sideDocked {
					SidebarView()
						.frame(width: sideW)
						// A grab handle on the sidebar's trailing edge, over its empty gutter.
						.overlay(alignment: .trailing) {
							resizeHandle("Sidebar", $sidebarWidth, live: $liveSidebarWidth, limits: sidebarLimits)
								.frame(width: PaneResizeHandle.grabWidth)
						}
						.transition(.move(edge: .leading).combined(with: .opacity))
				}
				card
					.padding(.leading, sideDocked ? 0 : inset)
					.padding(.trailing, inset)
					.padding(.bottom, inset)
			}
			// Laid out at its own width and anchored to the trailing edge, so when the assistant expands
			// the columns slide out to the left as it grows, instead of squeezing.
			.frame(width: mailWidth)
			.frame(width: expanded ? (keptSidebar ? sideW : 0) : mailWidth, alignment: keptSidebar ? .leading : .trailing)
			.clipped()
			.allowsHitTesting(!expanded || keptSidebar)
			if store.ai.isConfigured && layout.chatDocked {
				// Always mounted so closing can play out: the column's width animates and clips the panel.
				AIChatPanel(panelWidth: chatWidth)
					.environment(\.colorScheme, columnScheme ?? colorScheme)
					.padding(.bottom, inset)
					.padding(.leading, expanded ? inset : 0)
					.frame(width: chatWidth + inset + (expanded ? inset : 0), alignment: .leading)
					.frame(width: store.chatVisible ? chatWidth + inset + (expanded ? inset : 0) : 0, alignment: .leading)
					.clipped()
					.allowsHitTesting(store.chatVisible)
			}
		}
		.padding(.top, WindowChromeMetrics.titlebarHeight)
		.frame(maxWidth: .infinity, maxHeight: .infinity)
	}

	private var windowChrome: some View {
		columns
		.background { ZStack { WindowVibrancy(); AppTheme.chrome } }
		.overlay(alignment: .topLeading) { sidebarDrawer }
		.overlay(alignment: .topTrailing) { floatingChat }
		.overlay(alignment: .top) {
			TitlebarDragRegion()
				.frame(height: WindowChromeMetrics.titlebarHeight)
				.accessibilityHidden(true)
		}
		.overlay(alignment: .topLeading) { titlebarLeading }
		.overlay(alignment: .topTrailing) {
			HStack(spacing: 8) {
				if showsMailControls && store.selectedMessage != nil && store.multiSelection.isEmpty { messageActions }
				if store.ai.isConfigured { assistantToggle }
				if showsMailControls { titlebarSearch }
			}
			.padding(.trailing, WindowChromeMetrics.titlebarInset)
			.frame(height: WindowChromeMetrics.titlebarHeight)
		}
		.animation(.easeInOut(duration: 0.2), value: store.chatOpen)
		.animation(.easeInOut(duration: 0.28), value: store.chatExpanded)
		.animation(.easeInOut(duration: 0.2), value: isSidebarVisible)

	}

	private var navigation: some View {
		windowChrome
		.onChange(of: undoManager, initial: true) { _, manager in store.mailUndoManager = manager }
		.onChange(of: store.chatFillsWindow) { _, fills in
			// Expanding pushes every column aside, the sidebar too; the toggle can bring it back.
			if fills {
				sidebarBeforeExpand = isSidebarVisible
				isSidebarVisible = false
				drawerOpen = false
			} else if let before = sidebarBeforeExpand {
				isSidebarVisible = before
				sidebarBeforeExpand = nil
			}
		}
		.onChange(of: layout.showSidebar) { _, docked in if docked { drawerOpen = false } }
		.onChange(of: store.sidebar) { _, _ in drawerOpen = false }
		.onChange(of: store.settingsPage) { _, _ in drawerOpen = false }
		.background {
			if showsMailControls {
				Button("") {
					if layout.single && store.selectedID != nil { store.select(nil) }
					searchFocused = true
				}
				.keyboardShortcut("f", modifiers: [.command, .option])
				.frame(width: 0, height: 0)
				.opacity(0)
				.accessibilityHidden(true)
			}
		}
		.ignoresSafeArea()
		// Keep the window buttons aligned with our controls in the unified toolbar.
		.toolbar {
			if #available(macOS 26.0, *) {
				ToolbarSpacer(.fixed, placement: .navigation)
			} else {
				ToolbarItem(placement: .navigation) { Color.clear.frame(width: 1, height: 1) }
			}
		}
		.toolbarBackground(.hidden, for: .windowToolbar)
	}

	private var sheets: some View {
		@Bindable var store = store
		return navigation
		.overlay { if let session = store.imageEditor { ImageEditorView(session: session) { store.imageEditor = nil }.id(session.id).transition(.opacity) } }
		.sheet(isPresented: $store.showAddAccount, onDismiss: { store.reauthenticationAccount = nil }) {
			SignInView(isPopup: true).id(store.reauthenticationAccount?.id)
		}
		.sheet(item: $store.original) { message in OriginalMessageView(message: message) }
		.sheet(item: $store.inboxViewEditor) { view in
			InboxViewEditor(view: view, isNew: !store.inboxViews.contains { $0.id == view.id })
		}
		.sheet(item: $store.folderRequest) { request in FolderEditor(request: request) }
		.sheet(item: $store.customTabEditor) { tab in
			CustomTabEditor(tab: tab, isNew: !store.customTabs.contains { $0.id == tab.id })
		}
	}

	private var cleanupDialog: some View {
		let pending = store.cleanupConfirmation
		let title: String = pending.map { $0.action.label + "?" } ?? ""
		let isPresented = Binding<Bool>(
			get: { store.cleanupConfirmation != nil },
			set: { if !$0 { store.cleanupConfirmation = nil } }
		)
		return sheets.alert(Text(verbatim: title), isPresented: isPresented, presenting: pending) { confirmation in
			Button("Cancel", role: .cancel) {}
			Button(confirmation.confirmationLabel, role: .destructive) {
				store.confirmFolderCleanup(confirmation)
			}
		} message: { confirmation in
			Text("\(confirmation.folderNames)\n\n\(confirmation.explanation)")
		}
	}

	var body: some View {
		cleanupDialog
		.onChange(of: store.sidebar) { _, _ in store.sidebarChanged() }
		.onChange(of: store.unreadOnly) { _, _ in store.reload() }
		.onChange(of: store.searchText) { _, text in
			if layout.single && searchFocused && !text.isEmpty && store.selectedID != nil { store.select(nil) }
			store.searchChanged()
		}
		.overlay(alignment: .top) {
			if let banner = store.banner {
				BannerView(title: banner) { store.banner = nil }
					.padding(.top, WindowChromeMetrics.titlebarHeight + 8)
					.transition(.move(edge: .top).combined(with: .opacity))
			}
		}
		.overlay(alignment: .topTrailing) {
			if let toast = store.toast {
				ToastView(toast: toast)
					.padding(.top, WindowChromeMetrics.titlebarHeight + 8)
					.padding(.trailing, WindowChromeMetrics.cardInset + 12)
					.transition(.move(edge: .trailing).combined(with: .opacity))
			}
		}
		.animation(.easeInOut(duration: 0.2), value: store.banner)
		.animation(.easeInOut(duration: 0.2), value: store.toast)
	}

	// MARK: Layout

	/// Which columns fit, and how wide. The window never overflows: columns first squeeze to their
	/// minimum widths, then close in this order: sidebar, message list. With only the reader left,
	/// the assistant floats over it instead of docking.
	struct PaneLayout {
		var showSidebar: Bool
		var sidebarW: CGFloat
		var showList: Bool
		var listW: CGFloat
		var chatDocked: Bool
		/// One column at a time: the list, or the open message.
		var single: Bool { !showList }
	}

	/// Below this width, with the assistant open, the window holds the assistant and one other column.
	private static let chatSingleBelow: CGFloat = 1008

	private static let sidebarMin: CGFloat = 220
	private static let sidebarMax: CGFloat = 380
	private static let listMin: CGFloat = 280
	private static let readerMin: CGFloat = 320

	private var layout: PaneLayout { computeLayout(sidebar: isSidebarVisible) }

	private var mailPaneWidth: CGFloat {
		let width = windowWidth
		let chat = store.chatVisible ? AIChatPanel.width + WindowChromeMetrics.cardInset : 0
		return width - chat
	}

	/// With the sidebar docked, the mail card has only its trailing inset.
	private var sidebarAndListSpace: CGFloat {
		mailPaneWidth - WindowChromeMetrics.cardInset - PaneResizeHandle.ruleWidth - Self.readerMin
	}

	private func computeLayout(sidebar wantSidebar: Bool) -> PaneLayout {
		let width = windowWidth
		let space = sidebarAndListSpace
		let s = dockedSidebarW, l = liveListWidth ?? listWidth
		// Too narrow for the list and the message beside the assistant: one column, then the assistant.
		// Where even that column would be squeezed, the assistant floats over it as before.
		if store.chatVisible && width < Self.chatSingleBelow {
			let column = mailPaneWidth - WindowChromeMetrics.cardInset * 2
			return PaneLayout(showSidebar: false, sidebarW: s, showList: false, listW: 0, chatDocked: column >= Self.readerMin)
		}
		if wantSidebar, space >= Self.sidebarMin + Self.listMin {
			let sidebar = min(s, space - Self.listMin)
			return PaneLayout(showSidebar: true, sidebarW: sidebar, showList: true, listW: listLimits(available: space - sidebar).clamping(l), chatDocked: true)
		}
		let listSpace = space - WindowChromeMetrics.cardInset
		if listSpace >= Self.listMin {
			return PaneLayout(showSidebar: false, sidebarW: s, showList: true, listW: listLimits(available: listSpace).clamping(l), chatDocked: true)
		}
		return PaneLayout(showSidebar: false, sidebarW: s, showList: false, listW: 0, chatDocked: false)
	}

	private static let expandedSidebarMin: CGFloat = 760

	/// Whether the sidebar is docked right now: beside the columns, or, with the assistant expanded,
	/// beside the assistant.
	private var sidebarDocked: Bool {
		if store.chatFillsWindow && layout.chatDocked { return isSidebarVisible && windowWidth >= Self.expandedSidebarMin }
		return layout.showSidebar
	}

	private var sidebarLimits: ClosedRange<CGFloat> {
		let available = store.chatFillsWindow ? Self.sidebarMax : sidebarAndListSpace - Self.listMin
		return Self.sidebarMin...min(Self.sidebarMax, max(Self.sidebarMin, available))
	}

	private var dockedSidebarW: CGFloat { sidebarLimits.clamping(liveSidebarWidth ?? sidebarWidth) }

	private func listLimits(available: CGFloat) -> ClosedRange<CGFloat> {
		Self.listMin...min(520, max(Self.listMin, available))
	}

	private func resizeHandle(_ label: String, _ preference: Binding<Double>, live: Binding<CGFloat?>, limits: ClosedRange<CGFloat>) -> some View {
		PaneResizeHandle(label: label, width: limits.clamping(live.wrappedValue ?? preference.wrappedValue),
						 limits: limits, preview: { live.wrappedValue = $0 }) { width in
			if let width { preference.wrappedValue = width }
			live.wrappedValue = nil
		}
		.onDisappear { live.wrappedValue = nil }
	}

	/// Docks or undocks the sidebar when it fits; otherwise slides it over the content and back.
	private func toggleSidebar() {
		withAnimation(.easeInOut(duration: 0.2)) {
			if store.chatFillsWindow && layout.chatDocked {
				// The assistant fills the window: the sidebar sits beside it, or is hidden.
				if isSidebarVisible { isSidebarVisible = false; drawerOpen = false }
				else if windowWidth >= Self.expandedSidebarMin { isSidebarVisible = true }
				else { drawerOpen.toggle() }
			}
			else if drawerOpen { drawerOpen = false }
			else if isSidebarVisible && layout.showSidebar { isSidebarVisible = false }
			else if !isSidebarVisible && computeLayout(sidebar: true).showSidebar { isSidebarVisible = true }
			else { drawerOpen = true }
		}
	}

	/// The sidebar over the content, for windows too narrow to dock it. A click outside closes it.
	@ViewBuilder
	private var sidebarDrawer: some View {
		if drawerOpen && !sidebarDocked {
			ZStack(alignment: .topLeading) {
				Color.black.opacity(0.001).contentShape(Rectangle())
					.onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { drawerOpen = false } }
				SidebarView(onOpenItem: { drawerOpen = false })
					.frame(width: min(CGFloat(sidebarWidth), max(200, windowWidth - 60)))
					.frame(maxHeight: .infinity)
					.background { ZStack { Rectangle().fill(.regularMaterial); AppTheme.chrome } }
					.overlay(alignment: .trailing) { Rectangle().fill(AppTheme.cardStroke).frame(width: 1) }
					.padding(.top, WindowChromeMetrics.titlebarHeight)
					.transition(.move(edge: .leading))
			}
		}
	}

	/// The assistant over the reader, when only one column fits.
	@ViewBuilder
	private var floatingChat: some View {
		if store.ai.isConfigured && store.chatVisible && !layout.chatDocked {
			AIChatPanel(panelWidth: store.chatExpanded ? max(AIChatPanel.width, windowWidth - WindowChromeMetrics.cardInset * 2) : AIChatPanel.width)
				.environment(\.colorScheme, columnScheme ?? colorScheme)
				.padding(.top, WindowChromeMetrics.titlebarHeight)
				.padding(.trailing, WindowChromeMetrics.cardInset)
				.padding(.bottom, WindowChromeMetrics.cardInset)
				.transition(.move(edge: .trailing).combined(with: .opacity))
		}
	}

	// MARK: Card

	private var card: some View {
		Group {
			if let page = store.settingsPage {
				SettingsView(page: page)
			} else {
				let panes = layout
				HStack(spacing: 0) {
					// Keep the surviving column mounted when live window resize crosses a breakpoint.
					if !panes.single || store.selectedID == nil {
						MessageListView()
							.frame(width: panes.single ? nil : panes.listW)
					}
					if !panes.single {
						Rectangle().fill(AppTheme.cardStroke).frame(width: PaneResizeHandle.ruleWidth)
					}
					if !panes.single || store.selectedID != nil {
						ReaderView()
							.frame(minWidth: Self.readerMin, maxWidth: .infinity)
					}
				}
				.overlay(alignment: .leading) {
					if !panes.single {
						let available = sidebarAndListSpace - (panes.showSidebar ? panes.sidebarW : WindowChromeMetrics.cardInset)
						resizeHandle("Messages", $listWidth, live: $liveListWidth, limits: listLimits(available: available))
							.frame(width: PaneResizeHandle.grabWidth)
							.offset(x: panes.listW + (PaneResizeHandle.ruleWidth - PaneResizeHandle.grabWidth) / 2)
					}
				}
			}
		}
		.environment(\.colorScheme, columnScheme ?? colorScheme)
		.background(store.settingsPage == nil ? AppTheme.mailBackground : AppTheme.background)
		// One loader bar along the top of the card: syncing, or a message body loading.
		.overlay(alignment: .top) {
			LoaderBar(isActive: store.isSyncing || store.isSearchingServer || (store.selectedID != nil && store.detail == nil))
		}
		.clipShape(RoundedRectangle(cornerRadius: WindowChromeMetrics.cardCornerRadius, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: WindowChromeMetrics.cardCornerRadius, style: .continuous).stroke(AppTheme.outline, lineWidth: 1))
	}

	// MARK: Titlebar

	/// macOS has notifications off for Mailflare.
	private var blockedBySystem: Bool { store.notifier.authorization == .denied }

	private var titlebarLeading: some View {
		// With the sidebar docked the toggle ends where the account dropdown does, and the
		// notification warning sits to its left. Otherwise the toggle starts past the traffic lights.
		let docked = sidebarDocked
		let toggle = TitlebarIconButton(icon: .sidebar, help: "Toggle sidebar (⌃⌘S)") { toggleSidebar() }
			.keyboardShortcut("s", modifiers: [.control, .command])
		let warning = TitlebarIconButton(icon: .notificationOff, help: "Notification is off", tint: .orange) {
			// macOS blocks it: only System Settings can lift that. Otherwise it is Mailflare's own switch.
			if blockedBySystem { MailNotifier.openSystemSettings() } else { store.settingsPage = .notifications }
		}
		let warns = blockedBySystem || !notificationsOn
		// Each button has a place of its own, so docking and undocking moves them instead of rebuilding them.
		let size = TitlebarIconButton.size, step = TitlebarIconButton.size + 3.5
		let toggleX = docked ? max(0, dockedSidebarW - SidebarView.gutter - size) : WindowChromeMetrics.sidebarToggleLeading
		let warningX = docked ? toggleX - step : toggleX + step
		return ZStack(alignment: .topLeading) {
			if warns { warning.offset(x: warningX) }
			toggle.offset(x: toggleX)
			// Narrow windows show one column at a time; this goes from the message back to the list.
			if layout.single && store.selectedID != nil && store.settingsPage == nil && !store.chatFillsWindow {
				TitlebarIconButton(icon: .arrowLeft, help: "Back to messages") { store.select(nil) }
					.offset(x: compactBackLeading)
			}
		}
		.animation(.easeInOut(duration: 0.2), value: docked)
		.frame(height: WindowChromeMetrics.titlebarHeight)
	}

	private var showsMailControls: Bool { store.settingsPage == nil && !store.chatFillsWindow }

	private var searchWidth: CGFloat { min(330, max(205, windowWidth * 0.26)) }

	private var titlebarSearch: some View {
		@Bindable var store = store
		let scope = store.searchScopeLabel
		return HStack(spacing: 6) {
			HIcon(.search, size: 14).foregroundStyle(.secondary).accessibilityHidden(true)
			TextField("Search Messages", text: $store.searchText)
				.textFieldStyle(.plain).font(Typography.body)
				.focused($searchFocused)
				.accessibilityHint(Text(scope))
				.onExitCommand { store.searchText = ""; searchFocused = false }
			Text(scope)
				.font(Typography.meta)
				.foregroundStyle(.secondary)
				.lineLimit(1)
				.truncationMode(.middle)
				.frame(maxWidth: searchWidth * 0.4, alignment: .trailing)
				.help(store.searchScopeHelp)
			if !store.searchText.isEmpty {
				Button { store.searchText = "" } label: { HIcon(.close, size: 12) }
					.buttonStyle(.light).foregroundStyle(.secondary)
					.accessibilityLabel("Clear Search")
			}
		}
		.padding(.horizontal, 10)
		.frame(width: searchWidth, height: WindowChromeMetrics.searchHeight)
		.background(AppTheme.composerContextFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
		.contentShape(Rectangle())
		.onTapGesture { searchFocused = true }
	}

	/// The Back button follows the sidebar toggle and any notification warning in single-column windows.
	private var compactBackLeading: CGFloat {
		let step = TitlebarIconButton.size + 3.5
		return WindowChromeMetrics.sidebarToggleLeading + step * (blockedBySystem || !notificationsOn ? 2 : 1)
	}

	/// Message actions in the order they leave the header as it narrows (first to go, first listed
	/// in `hideOrder`); the ones that go move into the More menu. Flag and More always stay.
	private enum HeaderAction: CaseIterable {
		case reply, replyAll, forward, archive, trash, junk, summarize, colors
		static let hideOrder: [HeaderAction] = [.colors, .summarize, .junk, .forward, .replyAll, .archive, .trash, .reply]
	}

	/// The header actions that apply to this message.
	private func applicableActions(_ message: MessageSummary, role: String?) -> Set<HeaderAction> {
		var set: Set<HeaderAction> = [.trash]
		guard role != "drafts" else { return set }
		set.formUnion([.reply, .replyAll, .forward])
		if role != "archive" { set.insert(.archive) }
		if role != "junk" && role != "sent" { set.insert(.junk) }
		if store.ai.isConfigured { set.insert(.summarize) }
		// Only where the body has no dark styles of its own to defer to.
		if colorScheme == .dark, columnScheme == nil, let html = store.detail.flatMap({ $0.summary.id == message.id ? $0.html : nil }),
		   store.readerPalette.choice(for: html) == true {
			set.insert(.colors)
		}
		return set
	}

	/// The action group fits between the navigation buttons and the search field.
	private var headerActionsSpace: CGFloat {
		let leading = sidebarDocked ? dockedSidebarW : compactBackLeading + TitlebarIconButton.size + 8
		let assistantWidth = store.ai.isConfigured ? TitlebarIconButton.size + 8 : 0
		return max(0, windowWidth - leading - WindowChromeMetrics.titlebarInset - assistantWidth - searchWidth - 8)
	}

	/// How wide the header row is with `shown` actions: buttons, separators and the 8pt gaps.
	private func headerActionsWidth(_ shown: Set<HeaderAction>, isDraft: Bool) -> CGFloat {
		func count(_ actions: [HeaderAction]) -> Int { actions.filter(shown.contains).count }
		let first = count([.reply, .replyAll, .forward]), second = count([.archive, .trash, .junk])
		let buttons = first + second + count([.summarize, .colors]) + (isDraft ? 0 : 2)
		let separators = (first > 0 ? 1 : 0) + (second > 0 && !isDraft ? 1 : 0)
		let items = buttons + separators
		return CGFloat(buttons) * TitlebarIconButton.size + CGFloat(separators) * 17 + CGFloat(max(items - 1, 0)) * 8
	}

	private func perform(_ action: HeaderAction, on message: MessageSummary) {
		switch action {
		case .reply: store.reply(to: message.id, all: false)
		case .replyAll: store.reply(to: message.id, all: true)
		case .forward: store.forward(message.id)
		case .archive: store.archive(ids: store.readerMoveTarget(for: message).ids)
		case .trash: store.trash(ids: store.readerMoveTarget(for: message).ids)
		case .junk: store.junk(ids: store.readerMoveTarget(for: message).ids)
		case .summarize: store.summarizeSelected()
		case .colors: store.toggleAdaptColors()
		}
	}

	/// Keeps a hidden action's keyboard shortcut working.
	@ViewBuilder
	private func hiddenShortcut(_ action: HeaderAction, message: MessageSummary) -> some View {
		let button = Button("") { perform(action, on: message) }
		switch action {
		case .reply: button.keyboardShortcut("r")
		case .replyAll: button.keyboardShortcut("r", modifiers: [.command, .shift])
		case .forward: button.keyboardShortcut("f", modifiers: [.command, .shift])
		case .archive: button.keyboardShortcut("a", modifiers: [.command, .control])
		case .trash: button.keyboardShortcut(.delete, modifiers: .command)
		case .junk: button.keyboardShortcut("j", modifiers: [.command, .shift])
		case .summarize, .colors: EmptyView()
		}
	}

	/// The actions that apply to the selected message, on the card's trailing edge, grouped by
	/// separators. Nothing shows without a selection. As the reader narrows they leave one at a time
	/// into the More menu, and come back as it widens.
	private var messageActions: some View {
		let message = store.multiSelection.isEmpty ? store.selectedMessage : nil
		let role = message.flatMap { store.role(of: store.readerMoveTarget(for: $0).anchor) }
		let isDraft = role == "drafts"
		var shown = message.map { applicableActions($0, role: role) } ?? []
		let applicable = shown
		for action in HeaderAction.hideOrder where headerActionsWidth(shown, isDraft: isDraft) > headerActionsSpace {
			shown.remove(action)
		}
		let hidden = HeaderAction.allCases.filter { applicable.contains($0) && !shown.contains($0) }
		return HStack(spacing: 8) {
			if let message {
				if !isDraft {
					if shown.contains(.reply) {
						TitlebarIconButton(icon: .reply, help: "Reply (⌘R)") { store.reply(to: message.id, all: false) }
							.keyboardShortcut("r")
					}
					if shown.contains(.replyAll) {
						TitlebarIconButton(icon: .replyAll, help: "Reply All (⇧⌘R)") { store.reply(to: message.id, all: true) }
							.keyboardShortcut("r", modifiers: [.command, .shift])
					}
					if shown.contains(.forward) {
						TitlebarIconButton(icon: .forward, help: "Forward (⇧⌘F)") { store.forward(message.id) }
							.keyboardShortcut("f", modifiers: [.command, .shift])
					}
					if shown.contains(.reply) || shown.contains(.replyAll) || shown.contains(.forward) { separator }
				}
				if shown.contains(.archive) {
					TitlebarIconButton(icon: .archive, help: "Archive (⌃⌘A)") { store.archive(ids: store.readerMoveTarget(for: message).ids) }
						.keyboardShortcut("a", modifiers: [.command, .control])
				}
				if shown.contains(.trash) {
					TitlebarIconButton(icon: .trash, help: role == "trash" ? "Delete Permanently (⌘⌫)" : "Move to Trash (⌘⌫)",
									   isEnabled: role != "trash" || !store.cleanupBusy) { store.trash(ids: store.readerMoveTarget(for: message).ids) }
						.keyboardShortcut(.delete, modifiers: .command)
				}
				if shown.contains(.junk) {
					TitlebarIconButton(icon: .junk, help: "Move to Junk (⇧⌘J)") { store.junk(ids: store.readerMoveTarget(for: message).ids) }
						.keyboardShortcut("j", modifiers: [.command, .shift])
				}
				if !isDraft {
					if shown.contains(.archive) || shown.contains(.trash) || shown.contains(.junk) { separator }
					if shown.contains(.summarize) {
						TitlebarIconButton(icon: .aiContent, help: store.summarizingID == message.id ? "Summarizing…" : "Summarize with AI",
										   isEnabled: store.detail?.summary.id == message.id, isLoading: store.summarizingID == message.id) { store.summarizeSelected() }
					}
					if shown.contains(.colors) {
						TitlebarIconButton(
							icon: .colors,
							help: store.adaptColors ? "Show Original Colors" : "Adapt Colors to Dark Mode",
							isActive: !store.adaptColors
						) { store.toggleAdaptColors() }
					}
					flagMenu(message)
					moreMenu(message, role: role, hidden: hidden)
				}
			}
		}
		.background {
			if let message { ForEach(hidden, id: \.self) { hiddenShortcut($0, message: message) }.opacity(0).frame(width: 0, height: 0) }
		}
		.animation(.snappy(duration: 0.2), value: hidden)
	}

	/// Opens and closes the assistant.
	private var assistantToggle: some View {
		TitlebarIconButton(icon: .sparkles, help: store.chatOpen ? "Close Assistant" : "Assistant", isActive: store.chatOpen, tooltipTrailing: true) {
			withAnimation(.easeInOut(duration: 0.2)) { store.chatOpen.toggle() }
		}
	}

	private var separator: some View {
		Rectangle().fill(AppTheme.cardStroke).frame(width: 1, height: 16).padding(.horizontal, 8)
	}

	private func moreMenu(_ message: MessageSummary, role: String?, hidden: [HeaderAction]) -> some View {
		let unsubscribe = store.detail.flatMap { $0.summary.id == message.id ? UnsubscribeLink.find(in: $0.html) : nil }
		let moved = hidden.filter { ![.archive, .trash, .junk].contains($0) }
		return TitlebarMenu(icon: .more, help: "More") {
			ForEach(moved, id: \.self) { action in
				switch action {
				case .reply: Button("Reply") { perform(action, on: message) }
				case .replyAll: Button("Reply All") { perform(action, on: message) }
				case .forward: Button("Forward") { perform(action, on: message) }
				case .summarize:
					Button("Summarize with AI") { perform(action, on: message) }
						.disabled(store.detail?.summary.id != message.id || store.summarizingID == message.id)
				case .colors:
					Button(store.adaptColors ? "Show Original Colors" : "Adapt Colors to Dark Mode") { perform(action, on: message) }
				case .archive, .trash, .junk: EmptyView()
				}
			}
			if !moved.isEmpty { Divider() }
			Button("Unsubscribe") { if let unsubscribe { NSWorkspace.shared.open(unsubscribe) } }
				.disabled(unsubscribe == nil)
			Button("Block Contact") { store.block(message.sender, messageID: message.id) }
			Button("Show Original") { store.original = message }
			if role == "trash" {
				Button("Delete Permanently", role: .destructive) { store.trash(ids: store.readerMoveTarget(for: message).ids) }.disabled(store.cleanupBusy)
			}
			Section("Move to") {
				Button("Archive") { store.archive(ids: store.readerMoveTarget(for: message).ids) }.disabled(role == "archive")
				Button("Spam") { store.junk(ids: store.readerMoveTarget(for: message).ids) }.disabled(role == "junk")
				if role != "trash" { Button("Trash") { store.trash(ids: store.readerMoveTarget(for: message).ids) } }
			}
		}
	}

	private func flagMenu(_ message: MessageSummary?) -> some View {
		let isFlagged = message?.flagged == true
		return TitlebarMenu(
			icon: .flag, help: isFlagged ? "Remove Flag" : "Flag",
			tint: isFlagged ? .orange : nil, isEnabled: message != nil,
			primaryAction: { if let message { store.toggleFlag(message.id) } }
		) {
			Button(isFlagged ? "Remove Flag" : "Flag") { if let message { store.toggleFlag(message.id) } }
			Button(message?.seen == true ? "Mark as Unread" : "Mark as Read") {
				if let message { store.setRead(message.id, !message.seen) }
			}
			if store.supportsReminders {
				Divider()
				Button("Remind Me Tomorrow") {
					if let message { store.remind(message.id, at: Calendar.current.date(byAdding: .day, value: 1, to: .now)) }
				}
				if let message, store.reminders[message.id] != nil {
					Button("Clear Reminder") { store.remind(message.id, at: nil) }
				}
			}
			if store.supportsVIPs {
				Divider()
				Button(store.isVIP(message?.sender) ? "Remove Sender from VIPs" : "Add Sender to VIPs") {
					if let sender = message?.sender { store.toggleVIP(sender) }
				}
				.disabled(message == nil)
			}
		}
	}
}
