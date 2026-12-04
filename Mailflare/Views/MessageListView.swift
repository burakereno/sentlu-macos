import SwiftUI
import MailflareCore

struct MessageListView: View {
	@Environment(MailStore.self) private var store
	@Environment(\.scenePhase) private var scenePhase
	@State private var isHoveringFilter = false
	@FocusState private var listFocused: Bool
	@AppStorage(LeftSwipeAction.key) private var leftSwipe = LeftSwipeAction.trash
	@State private var revealedID: String?
	@State private var swipeOffset: CGFloat = 0
	@State private var toggledSections: Set<String> = []

	private var listedMessages: [MessageSummary] { store.inboxConversations?.rows ?? store.messages }

	var body: some View {
		let search = store.isSearchActive ? SearchLayout(sections: store.searchResultSections, toggled: toggledSections, rowHeight: Self.rowHeight) : nil
		VStack(spacing: 0) {
			header(searchCount: search?.resultCount)
				// Above the list, so the filter button's tooltip is not covered by it.
				.zIndex(1)
			Rectangle().fill(AppTheme.cardStroke).frame(height: 1)
			list(search: search)
		}
		.background(AppTheme.mailBackground)
		.background(MailListFrame(store: store, revision: store.arrivalPresentation))
	}

	@ViewBuilder private func header(searchCount: Int?) -> some View {
		if let searchCount {
			HStack(spacing: 8) {
				Text("Search Results").font(.system(size: 15, weight: .semibold))
				Text(searchCount, format: .number).font(Typography.meta).foregroundStyle(.secondary)
				Spacer(minLength: 0)
			}
			.padding(.horizontal, 16)
			.frame(height: PaneHeader.height)
		} else {
			mailboxHeader
		}
	}

	/// The mailbox in view and how many messages it holds, on one row, with the unread filter.
	private var mailboxHeader: some View {
		HStack(alignment: .center, spacing: 8) {
			// One run of text, so the title and the count share a baseline and the pair is centred.
			(Text(store.title).font(.system(size: 15, weight: .semibold))
				+ Text("   ")
				+ Text(store.subtitle).font(Typography.meta).foregroundStyle(.secondary))
				.lineLimit(1)
			Spacer(minLength: 4)
			emptyFolderButton
			Button { store.unreadOnly.toggle() } label: {
				HIcon(.filter, size: 15)
					.frame(width: 26, height: 26)
					.foregroundStyle(store.unreadOnly ? Color.accentColor : Color.secondary)
					.background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(store.unreadOnly ? AppTheme.railSelection : .clear))
					.contentShape(Rectangle())
			}
			.buttonStyle(.plain)
			.onHover { isHoveringFilter = $0 }
			.titlebarTooltip(store.unreadOnly ? "Showing unread only" : "Filter unread messages", isHovering: isHoveringFilter)
			.accessibilityLabel(store.unreadOnly ? "Showing unread only" : "Filter unread messages")
		}
		.padding(.horizontal, 16)
		.frame(height: PaneHeader.height)
	}

	@ViewBuilder private var emptyFolderButton: some View {
		let folders = store.cleanupFolders
		if let first = folders.first {
			if folders.count == 1 || store.cleanupBusy {
				TitlebarIconButton(icon: .trash, help: first.role.emptyLabel, isEnabled: !store.cleanupBusy, isLoading: store.cleanupBusy) {
					store.prepareFolderCleanup([first])
				}
			} else {
				TitlebarMenu(icon: .trash, help: first.role.emptyLabel) {
					Button(first.role.emptyAllLabel) { store.prepareFolderCleanup(folders) }
					Divider()
					ForEach(folders) { folder in
						Button(folder.name) { store.prepareFolderCleanup([folder]) }
					}
				}
			}
		}
	}

	static let rowHeight: CGFloat = 76
	/// The space above the first row and below the last.
	static let listInset: CGFloat = 4
	@AppStorage(ReadingSettings.showAvatarsKey) private var showAvatars = true
	/// Rows are kept for the visible page plus this many pages above and below it.
	private static let bufferPages = 2

	@State private var firstVisibleRow = 0
	@State private var viewportHeight: CGFloat = 600
	@State private var menuTarget: String?
	/// The scroll offset, kept off `@State` so scrolling does not redraw the list for it.
	@State private var scrollPosition = ScrollPosition()

	private struct PrefetchWindow: Equatable {
		let context: String?
		let ids: [String]
	}

	private final class ScrollPosition { var offset: CGFloat = 0 }
	private enum ListPosition { case top }

	/// The same fixed heights drive rendering, keyboard navigation, and pointer targeting.
	private struct SearchLayout {
		struct Entry: Identifiable {
			enum ID: Hashable { case folder(String), message(String) }
			enum Content {
				case folder(MailStore.SearchResultSection, expanded: Bool)
				case message(MessageSummary)
			}

			let id: ID
			let content: Content
			let offset: CGFloat
			let height: CGFloat
			var end: CGFloat { offset + height }
			var message: MessageSummary? {
				if case .message(let message) = content { return message }
				return nil
			}
		}

		var entries: [Entry] = []
		var messages: [MessageSummary] = []
		var height: CGFloat = 0
		let resultCount: Int

		init(sections: [MailStore.SearchResultSection], toggled: Set<String>, rowHeight: CGFloat) {
			resultCount = sections.reduce(0) { $0 + $1.messages.count }
			let headerHeight: CGFloat = 32
			for section in sections {
				let expanded = toggled.contains(section.id) ? section.initiallyCollapsed : !section.initiallyCollapsed
				entries.append(Entry(id: .folder(section.id), content: .folder(section, expanded: expanded), offset: height, height: headerHeight))
				height += headerHeight
				if expanded {
					for message in section.messages {
						entries.append(Entry(id: .message(message.id), content: .message(message), offset: height, height: rowHeight))
						height += rowHeight
					}
					messages += section.messages
				}
			}
		}

		func index(at offset: CGFloat) -> Int {
			var lower = 0, upper = entries.count
			while lower < upper {
				let middle = (lower + upper) / 2
				if entries[middle].end > offset { upper = middle } else { lower = middle + 1 }
			}
			return lower
		}

		func message(at offset: CGFloat) -> MessageSummary? {
			guard offset >= 0, offset < height else { return nil }
			return entries[index(at: offset)].message
		}
	}

	private static func rowIndex(at offset: CGFloat) -> Int {
		max(0, Int(offset / rowHeight))
	}

	/// Only the rows near the viewport exist as views; the rest are replaced by spacers of the same
	/// height, so scrolling a long mailbox never builds (or keeps) thousands of rows.
	private func list(search: SearchLayout?) -> some View {
		let messages = search?.messages ?? listedMessages
		return ScrollViewReader { proxy in
			ScrollView {
				VStack(spacing: 0) {
					Color.clear.frame(height: 0).id(ListPosition.top)
					if let search { groupedRows(search) } else { rows }
				}
			}
			.focusable()
			.focused($listFocused)
			.focusEffectDisabled()
			.onKeyPress(keys: [.delete, KeyEquivalent("\u{7f}")], phases: .down) { key in
				guard listFocused, key.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
				let selected = store.multiSelection.isEmpty ? store.selectedListRowID.map { [$0] } ?? [] : Array(store.multiSelection)
				let ids = search == nil ? selected : selected.filter { id in messages.contains { $0.id == id } }
				guard !ids.isEmpty else { return .ignored }
				closeSwipe()
				store.moveToTrash(ids: store.listActionIDs(for: Set(ids)))
				return .handled
			}
			.onMoveCommand { direction in
				guard let i = messages.firstIndex(where: { $0.id == store.selectedListRowID }) else {
					if let first = messages.first {
						store.openInboxRow(first)
						if search != nil { proxy.scrollTo(ListPosition.top) }
					}
					return
				}
				let next = direction == .down ? i + 1 : (direction == .up ? i - 1 : i)
				guard messages.indices.contains(next) else { return }
				store.openInboxRow(messages[next])
				proxy.scrollTo(messages[next].id)
			}
			.onExitCommand { closeSwipe() }
			.onChange(of: store.searchText) {
				if store.isSearchActive { proxy.scrollTo(ListPosition.top, anchor: .top) }
			}
		}
		.overlay {
			RightClickCatcher { point, event, view in
				let offset = scrollPosition.offset + point.y - Self.listInset
				guard let message = message(at: offset, search: search) else { return }
				openMenu(for: message, event: event, view: view)
			}
		}
		.onChange(of: store.messages) {
			if let revealedID, !store.messages.contains(where: { $0.id == revealedID }) { closeSwipe() }
			loadMoreIfNearEnd()
		}
		.onChange(of: store.sidebar) { closeSwipe() }
		.onChange(of: store.account?.id) { closeSwipe() }
		.onChange(of: store.activeViewID) { closeSwipe() }
		.onChange(of: store.focus) { closeSwipe() }
		.onChange(of: store.searchText) { closeSwipe() }
		.onChange(of: store.isSearchActive) { _, searching in
			if !searching { toggledSections = [] }
		}
		.onChange(of: leftSwipe) { closeSwipe() }
		// Older mail stored by the server fetch, which may not change the rows listed yet.
		.onChange(of: store.total) { _, _ in loadMoreIfNearEnd() }
		.overlay {
			if store.isAwaitingMail {
				MessageListSkeleton()
			} else if store.messages.isEmpty, store.loadMoreFailed, !store.isSearchActive {
				VStack(spacing: 10) {
					EmptyStateView(icon: .inbox, title: "Couldn’t Load Messages", message: "The server couldn’t be reached.")
						.fixedSize(horizontal: false, vertical: true)
					Button("Retry") { store.retryLoadMore() }.buttonStyle(.pill)
				}
			} else if let search {
				if search.resultCount == 0, !store.isSearchingServer {
					EmptyStateView(icon: .search, title: "No Results", message: "Nothing matches “\(store.searchText)”.")
				}
			} else if store.messages.isEmpty {
				VStack(spacing: 10) {
					EmptyStateView(icon: .inbox, title: "No Messages").fixedSize(horizontal: false, vertical: true)
					if store.needsManualOlder { Button("Check Older Mail") { store.retryLoadMore() }.buttonStyle(.pill) }
				}
			}
		}
	}

	/// Called by the scroll observer whenever the list scrolls or is resized; moves the window of
	/// built rows so a row is a real view by the time it scrolls into sight.
	private func scrolled(offset: CGFloat, viewport: CGFloat, search: SearchLayout?) {
		if abs(offset - scrollPosition.offset) > 0.5 {
			if revealedID != nil { closeSwipe() }
		}
		scrollPosition.offset = offset
		let visibleTop = offset - Self.listInset
		let row = search?.index(at: visibleTop) ?? Self.rowIndex(at: visibleTop)
		if row != firstVisibleRow { firstVisibleRow = row }
		if abs(viewport - viewportHeight) > 1 { viewportHeight = viewport }
		loadMoreIfNearEnd()
	}

	/// Tells the store where the reader is, after a scroll and after the list changes (a short list
	/// that does not fill the pane never scrolls); it decides what to load ahead.
	private struct GroupedPagePosition: Equatable {
		let lastRow: String
		let lastVisible: Int
	}
	@State private var groupedPagePosition: GroupedPagePosition?

	private func loadMoreIfNearEnd(manual: Bool = false) {
		guard !store.isSearchActive, store.canLoadMore else { return }
		let count = listedMessages.count
		let lastVisible = min(Self.rowIndex(at: scrollPosition.offset + viewportHeight - Self.listInset), count - 1)
		let remaining = count - 1 - lastVisible
		let screen = max(1, Int((viewportHeight / Self.rowHeight).rounded(.up)))
		if count < store.messages.count, let last = listedMessages.last, remaining < 4 * screen {
			// An older page can consist entirely of replies already represented on screen.
			// One automatic request at this position is enough. The footer can request another.
			let position = GroupedPagePosition(lastRow: store.qualifiedID(last.id), lastVisible: lastVisible)
			guard manual || groupedPagePosition != position else { return }
			groupedPagePosition = position
		} else { groupedPagePosition = nil }
		store.loadMore(rowsBelow: remaining, screenRows: screen)
	}

	/// Below the last row: a spinner while older mail comes in, or a way to try again after it failed.
	@ViewBuilder
	private var footer: some View {
		if store.isLoadingMore {
			ProgressView().controlSize(.small).frame(maxWidth: .infinity).frame(height: 44)
		} else if store.loadMoreFailed {
			HStack(spacing: 8) {
				Text("Couldn’t load older messages.").font(Typography.meta).foregroundStyle(.secondary)
				Button("Retry") { store.retryLoadMore() }.buttonStyle(.link).font(Typography.meta)
			}
			.frame(maxWidth: .infinity).frame(height: 44)
		} else if store.needsManualOlder && !store.messages.isEmpty {
			Button("Check Older Mail") { store.retryLoadMore() }.buttonStyle(.pill).frame(height: 44)
		} else if groupedPagePosition != nil && store.canLoadMore {
			Button("Load older messages") { loadMoreIfNearEnd(manual: true) }.buttonStyle(.pill).frame(height: 44)
		}
	}

	private var rows: some View {
		let messages = listedMessages
		let count = messages.count
		let pageRows = max(1, Int((viewportHeight / Self.rowHeight).rounded(.up)))
		// Redraw at row boundaries. Use the same offset for both ends of the visible range.
		_ = firstVisibleRow
		let visibleTop = scrollPosition.offset - Self.listInset
		let first = min(Self.rowIndex(at: visibleTop), max(count - 1, 0))
		let start = max(0, first - Self.bufferPages * pageRows)
		let end = min(count, first + (Self.bufferPages + 1) * pageRows)
		let lastVisible = min(Self.rowIndex(at: visibleTop + viewportHeight), count - 1)
		let visible = messages[first..<(lastVisible + 1)]
		return observedRows(visible: visible) {
			Color.clear.frame(height: CGFloat(start) * Self.rowHeight)
			if start < end {
				ForEach(Array(messages[start..<end].enumerated()), id: \.element.id) { offset, message in
					let index = start + offset
					let nextIsSelected = messages.indices.contains(index + 1) && isSelected(messages[index + 1])
					let selected = isSelected(message)
					row(message, selected: selected, showsDivider: index < count - 1 && !selected && !nextIsSelected,
								isVisible: index >= first && index <= lastVisible)
						.id(message.id)
				}
			}
			Color.clear.frame(height: CGFloat(count - end) * Self.rowHeight)
			if count > 0 { footer }
		}
	}

	private func groupedRows(_ search: SearchLayout) -> some View {
		_ = firstVisibleRow
		let visibleTop = scrollPosition.offset - Self.listInset
		let visibleBottom = visibleTop + viewportHeight
		let buffer = viewportHeight * CGFloat(Self.bufferPages)
		let start = search.index(at: visibleTop - buffer)
		let end = search.index(at: visibleBottom + buffer)
		let entries = search.entries[start..<end]
		let visible = entries.filter { $0.end > visibleTop && $0.offset < visibleBottom }.compactMap(\.message)
		return observedRows(visible: visible, search: search) {
			Color.clear.frame(height: entries.first?.offset ?? search.height)
			ForEach(Array(entries.enumerated()), id: \.element.id) { offset, entry in
				switch entry.content {
				case .folder(let section, let expanded):
					searchSectionHeader(section, expanded: expanded)
						.frame(height: entry.height)
				case .message(let message):
					let selected = isSelected(message)
					let next = start + offset + 1
					let following = search.entries.indices.contains(next) ? search.entries[next].message : nil
					let showsDivider = following.map { !selected && !isSelected($0) } ?? false
					row(message, selected: selected, showsDivider: showsDivider,
						isVisible: entry.end > visibleTop && entry.offset < visibleBottom, selectionOrder: search.messages)
						.id(message.id)
				}
			}
			Color.clear.frame(height: search.height - (entries.last?.end ?? search.height))
		}
	}

	private func searchSectionHeader(_ section: MailStore.SearchResultSection, expanded: Bool) -> some View {
		Button {
			closeSwipe()
			if expanded { clearSelection(in: section) }
			if toggledSections.remove(section.id) == nil { toggledSections.insert(section.id) }
		} label: {
			HStack(spacing: 8) {
				Image(systemName: expanded ? "chevron.down" : "chevron.right")
					.font(.system(size: 9, weight: .semibold)).frame(width: 12)
					.foregroundStyle(.secondary).accessibilityHidden(true)
				Text(section.title).font(Typography.body).fontWeight(.semibold).lineLimit(1)
				Spacer(minLength: 4)
				Text(section.messages.count, format: .number).font(Typography.meta).foregroundStyle(.secondary)
			}
			.padding(.horizontal, 16)
			.frame(maxWidth: .infinity, maxHeight: .infinity)
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.background(AppTheme.elevated)
		.accessibilityValue(expanded ? "Expanded" : "Collapsed")
	}

	private func clearSelection(in section: MailStore.SearchResultSection) {
		let hidden = Set(section.messages.map(\.id))
		let remaining = store.multiSelection.subtracting(hidden)
		if let selected = store.selectedID, hidden.contains(selected) {
			let next = store.messages.first { remaining.contains($0.id) }
			store.select(next?.id)
			if remaining.count > 1 { store.multiSelection = remaining }
		} else if remaining != store.multiSelection {
			if remaining.count == 1 { store.select(remaining.first) }
			else { store.multiSelection = remaining }
		}
	}

	private func observedRows<Rows: View, Visible: Collection>(
		visible: Visible,
		search: SearchLayout? = nil,
		@ViewBuilder rows: () -> Rows
	) -> some View where Visible.Element == MessageSummary {
		let prefetch = PrefetchWindow(context: store.bodyPrefetchContext, ids: visible.map(\.id))
		let brandKeys: [IMAPSenderBrands.Key] = showAvatars && scenePhase == .active ? visible.compactMap { row in
			let displayed = search == nil ? store.inboxConversations?.latest(row) ?? row : row
			return store.imapBrandKey(for: displayed, role: store.role(of: displayed))
		} : []
		let brands = store.imapSenderBrands
		let lookupKeys = brands.online ? brandKeys : []
		let deadline = brands.nextDisplayDeadline(for: brandKeys)
		return VStack(spacing: 0, content: rows)
			.background(ScrollObserver { offset, viewport in scrolled(offset: offset, viewport: viewport, search: search) })
			.background(MessageSwipeReader(
				target: { swipeTarget(at: $0, search: search) }, update: updateSwipe,
				finish: { finishSwipe($0, offset: $1, result: $2, search: search) }
			))
			.padding(.vertical, Self.listInset)
			.task(id: lookupKeys, priority: .utility) {
				store.setVisibleIMAPBrands([])
				guard !lookupKeys.isEmpty else { return }
				do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
				store.setVisibleIMAPBrands(lookupKeys)
			}
			.task(id: deadline, priority: .utility) { if let deadline { await brands.maintainDisplay(deadline) } }
			.onDisappear { store.setVisibleIMAPBrands([]) }
			.task(id: prefetch, priority: .utility) { await store.prefetchBodies(prefetch.ids, in: prefetch.context) }
	}

	private func isSelected(_ message: MessageSummary) -> Bool {
		store.multiSelection.isEmpty ? message.id == store.selectedListRowID : store.multiSelection.contains(message.id)
	}

	private func extendSelection(to id: String, in messages: [MessageSummary]?) {
		let messages = messages ?? listedMessages
		guard let anchor = messages.firstIndex(where: { $0.id == store.selectedListRowID }),
			  let target = messages.firstIndex(where: { $0.id == id }), anchor != target else {
			store.select(id)
			return
		}
		store.multiSelection = Set(messages[min(anchor, target)...max(anchor, target)].map(\.id))
	}

	private func row(_ message: MessageSummary, selected: Bool, showsDivider: Bool, isVisible: Bool,
					 selectionOrder: [MessageSummary]? = nil) -> some View {
		let role = store.role(of: message)
		let offset = revealedID == message.id ? swipeOffset : 0
		let leftAllowed = leftSwipe == .archive ? role != "archive" : role != "trash"
		let leftTitle = leftSwipe == .archive ? "Archive" : "Delete"
		let thread = store.inboxConversations?.threads[message.id] ?? []
		var displayed = thread.last?.summary ?? message
		let displayedRole = store.role(of: displayed)
		let inboxMembers = thread.filter { $0.summary.mailboxId == message.mailboxId }
		if !inboxMembers.isEmpty {
			displayed.seen = inboxMembers.allSatisfy { $0.summary.seen }
			displayed.subject = thread.conversationSubject
		}
		let readTitle = displayed.seen ? "Mark as Unread" : "Mark as Read"
		return ZStack {
			if offset != 0 {
				let trailing = offset < 0
				Button {
					performSwipe(on: message, trailing: trailing)
				} label: {
					VStack(spacing: 2) {
						HIcon(trailing ? (leftSwipe == .archive ? .archive : .trash) : (displayed.seen ? .markUnread : .markRead), size: 15)
							.frame(minWidth: 0, maxWidth: .infinity, minHeight: 24, maxHeight: 24)
							.foregroundStyle(.white)
							.background(trailing && leftSwipe == .trash ? Color.red : Color.accentColor)
							.clipShape(Capsule())
							.padding(.horizontal, 8)
						Text(trailing ? leftTitle : (displayed.seen ? "Unread" : "Read")).font(.caption).fixedSize()
					}
					.frame(width: abs(offset), height: Self.rowHeight)
					.clipped()
					.contentShape(Rectangle())
				}
				.buttonStyle(.plain)
				.accessibilityLabel(trailing ? leftTitle : readTitle)
				.frame(maxWidth: .infinity, alignment: trailing ? .trailing : .leading)
			}
			MessageRow(message: displayed, conversationCount: thread.count, isDraft: role == "drafts", isSelected: selected, isMenuTarget: menuTarget == message.id,
					   showsDivider: showsDivider,
					   brandLookup: isVisible && showAvatars ? store.messageBrandLookup(for: displayed, role: displayedRole) : nil,
					   imapBrandImage: showAvatars ? store.cachedIMAPBrand(for: displayed, role: displayedRole) : nil)
				.background(AppTheme.mailBackground)
				.onTapGesture {
					listFocused = true
					if revealedID != nil { closeSwipe(); return }
					let flags = NSEvent.modifierFlags
					if flags.contains(.shift) { extendSelection(to: message.id, in: selectionOrder) }
					else if flags.contains(.command) { store.toggleSelection(of: message.id) }
					else { store.openInboxRow(message) }
				}
				.onDrag { store.dragProvider(for: message.id) }
				.accessibilityElement(children: .combine)
				.accessibilityActions {
					if leftAllowed { Button(leftTitle) { performSwipe(on: message, trailing: true) } }
					Button(readTitle) { performSwipe(on: message, trailing: false) }
				}
				.offset(x: offset)
		}
		.clipped()
	}

	private func message(at offset: CGFloat, search: SearchLayout?) -> MessageSummary? {
		if let search { return search.message(at: offset) }
		let index = Self.rowIndex(at: offset)
		return offset >= 0 && listedMessages.indices.contains(index) ? listedMessages[index] : nil
	}

	private func swipeTarget(at offset: CGFloat, search: SearchLayout?) -> MailSwipeTarget? {
		guard menuTarget == nil, let message = message(at: offset, search: search) else { return nil }
		let role = store.role(of: message)
		return MailSwipeTarget(id: message.id, account: store.accountID(of: message) ?? store.account?.id ?? "",
							   allowsLeft: leftSwipe == .archive ? role != "archive" : role != "trash",
							   startingOffset: revealedID == message.id ? swipeOffset : 0)
	}

	private func updateSwipe(_ target: MailSwipeTarget, offset: CGFloat) {
		revealedID = target.id
		swipeOffset = offset
	}

	private func finishSwipe(_ target: MailSwipeTarget, offset: CGFloat, result: MailSwipeGesture.Finish, search: SearchLayout?) {
		guard let message = (search?.messages ?? listedMessages).first(where: { $0.id == target.id }),
			  (store.accountID(of: message) ?? store.account?.id ?? "") == target.account else { closeSwipe(); return }
		switch result {
		case .close: closeSwipe()
		case .reveal(let offset):
			withAnimation(.snappy(duration: 0.18)) { updateSwipe(target, offset: offset) }
		case .perform: performSwipe(on: message, trailing: offset < 0)
		}
	}

	private func performSwipe(on message: MessageSummary, trailing: Bool) {
		closeSwipe()
		let ids = store.listActionIDs(for: [message.id])
		if !trailing { store.toggleRead(ids: ids) }
		else if leftSwipe == .archive { store.archive(ids: ids) }
		else { store.moveToTrash(ids: ids) }
	}

	private func closeSwipe() {
		guard revealedID != nil else { return }
		withAnimation(.snappy(duration: 0.18)) { revealedID = nil; swipeOffset = 0 }
	}

	// MARK: Right-click menu

	private func openMenu(for message: MessageSummary, event: NSEvent, view: NSView) {
		closeSwipe()
		if !store.multiSelection.isEmpty, !store.multiSelection.contains(message.id) { store.select(message.id) }
		menuTarget = message.id
		defer { menuTarget = nil }

		let ids = store.actionIDs(for: message.id)
		let idSet = Set(ids)
		let picked = store.actionSummaries(for: idSet)
		let replyTarget = store.inboxConversations?.latest(message) ?? message
		let singleRow = store.multiSelection.count < 2
		let trash = picked.count == ids.count && picked.allSatisfy { store.role(of: $0) == "trash" }
		let role = store.role(of: message)
		let menu = NSMenu()
		menu.autoenablesItems = false
		func add(_ title: String, _ icon: AppIcon, enabled: Bool = true, action: @escaping () -> Void) {
			let item = MessageMenuItem(title: title, action: action)
			item.image = icon.appKitImage
			item.isEnabled = enabled
			menu.addItem(item)
		}
		add("Reply", .reply, enabled: singleRow) { store.reply(to: replyTarget.id, all: false) }
		if role != "drafts" {
			add("Reply All", .replyAll, enabled: singleRow) { store.reply(to: replyTarget.id, all: true) }
		}
		add("Forward", .forward, enabled: singleRow) { store.forward(replyTarget.id) }
		menu.addItem(.separator())
		let flagged = picked.allSatisfy(\.flagged)
		add(flagged ? "Remove Flag" : "Flag", flagged ? .unflag : .flag) { store.toggleFlag(ids: ids) }
		let read = picked.allSatisfy(\.seen)
		add(read ? "Mark as Unread" : "Mark as Read", read ? .markUnread : .markRead) { store.toggleRead(ids: ids) }
		menu.addItem(.separator())
		add("Archive", .archive, enabled: role != "archive") { store.archive(ids: ids) }
		add("Move to Junk", .junk, enabled: role != "junk") { store.junk(ids: ids) }
		add(trash ? "Delete Permanently" : "Delete", .trash, enabled: !trash || !store.cleanupBusy) { store.trash(ids: ids) }
		NSMenu.popUpContextMenu(menu, with: event, for: view)
	}
}

/// Stands in for the list while the first page of mail is on its way: ten rows of grey bars.
struct MessageListSkeleton: View {
	/// Sender, subject and preview bar widths, varied so the rows do not look stamped.
	private static let widths: [(sender: CGFloat, subject: CGFloat, preview: CGFloat)] = [
		(110, 190, 0.9), (84, 150, 0.7), (130, 210, 0.95), (96, 170, 0.6), (120, 140, 0.85),
	]

	var body: some View {
		VStack(spacing: 0) {
			ForEach(0..<10, id: \.self) { index in
				let w = Self.widths[index % Self.widths.count]
				VStack(alignment: .leading, spacing: 8) {
					HStack {
						SkeletonBar(width: w.sender, height: 11)
						Spacer(minLength: 4)
						SkeletonBar(width: 34, height: 9)
					}
					SkeletonBar(width: w.subject, height: 10)
					GeometryReader { proxy in SkeletonBar(width: proxy.size.width * w.preview, height: 9) }.frame(height: 9)
				}
				.padding(.leading, MessageRow.textInset)
				.padding(.trailing, 16)
				.frame(height: MessageListView.rowHeight)
				.overlay(alignment: .bottom) {
					Rectangle().fill(AppTheme.cardStroke.opacity(0.7)).frame(height: 1).padding(.leading, MessageRow.textInset).padding(.trailing, 16)
				}
			}
			Spacer(minLength: 0)
		}
		.padding(.vertical, MessageListView.listInset)
		.background(AppTheme.mailBackground)
		.allowsHitTesting(false)
		.accessibilityLabel("Loading messages")
	}
}

private final class MessageMenuItem: NSMenuItem {
	private let performAction: () -> Void

	init(title: String, action: @escaping () -> Void) {
		performAction = action
		super.init(title: title, action: #selector(invoke), keyEquivalent: "")
		target = self
	}

	required init(coder: NSCoder) {
		performAction = {}
		super.init(coder: coder)
	}

	@objc private func invoke() { performAction() }
}

/// Reports right clicks (and control-clicks) on the view it covers, as a point from that view's top-left
/// corner. It is only hit by those clicks; hovers, scrolls and ordinary clicks fall through to what is under it.
struct RightClickCatcher: NSViewRepresentable {
	var onRightClick: (CGPoint, NSEvent, NSView) -> Void

	func makeNSView(context: Context) -> CatcherView {
		let view = CatcherView()
		view.onRightClick = onRightClick
		return view
	}

	func updateNSView(_ view: CatcherView, context: Context) { view.onRightClick = onRightClick }

	final class CatcherView: NSView {
		var onRightClick: ((CGPoint, NSEvent, NSView) -> Void)?

		override var isFlipped: Bool { true }

		override func hitTest(_ point: NSPoint) -> NSView? {
			guard let event = NSApp.currentEvent else { return nil }
			let isRightClick = event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
			return isRightClick ? super.hitTest(point) : nil
		}

		override func rightMouseDown(with event: NSEvent) { report(event) }

		override func mouseDown(with event: NSEvent) {
			if event.modifierFlags.contains(.control) { report(event) } else { super.mouseDown(with: event) }
		}

		private func report(_ event: NSEvent) { onRightClick?(convert(event.locationInWindow, from: nil), event, self) }
	}
}

/// One message. Its text is inset `textInset` from the left, the unread dot sits in that margin,
/// and a hairline closes it off from the next row.
struct MessageRow: View {
	/// The avatar column starts as far from the left edge as the text ends from the right.
	static let avatarInset: CGFloat = 16
	static let avatarSize: CGFloat = 32
	static let avatarTop: CGFloat = 10
	/// Where a row's text starts: after the avatar column, or past the unread dot's margin without one.
	static var textInset: CGFloat { ReadingSettings.showAvatars ? avatarInset + avatarSize + 10 : 30 }

	@Environment(MailStore.self) private var store
	@AppStorage(ReadingSettings.showAvatarsKey) private var showAvatars = true

	let message: MessageSummary
	var conversationCount = 0
	let isDraft: Bool
	let isSelected: Bool
	/// The row a right-click menu is open on, drawn as if hovered.
	var isMenuTarget = false
	@Environment(\.messageAvatars) private var messageAvatars
	let showsDivider: Bool
	var brandLookup: MessageBrandCache.Lookup?
	var imapBrandImage: NSImage?

	@State private var isHovering = false

	/// The first line: the sender (or a draft's recipients).
	private var title: String {
		let name = isDraft ? message.toDisplay : (store.contacts.name(for: message.fromEmail) ?? message.senderDisplay)
		return name.trimmingCharacters(in: .whitespaces)
	}

	private var subject: String { message.subject.trimmingCharacters(in: .whitespaces) }

	/// "(No Subject)", dimmed and italic, where a subject should be.
	private var noSubject: some View {
		Text("(No Subject)").font(Typography.body.italic()).foregroundStyle(.tertiary).lineLimit(1)
	}

	/// Unread mail uses a heavier weight for the sender and subject.
	private var titleFont: Font { message.seen ? Typography.body.weight(.medium) : Typography.body.weight(.bold) }
	private var subjectFont: Font { message.seen ? Typography.body : Typography.body.weight(.semibold) }

	var body: some View {
		let showsSubjectInTitle = title.isEmpty && !isDraft
		let preview = PreviewText.forMessageList(message.preview, attachmentName: message.attachmentName)
		VStack(alignment: .leading, spacing: 2) {
			HStack {
				// With no sender, the subject (or its placeholder) takes the title's place.
				if showsSubjectInTitle {
					if subject.isEmpty { noSubject } else { Text(subject).font(titleFont).foregroundStyle(.primary).lineLimit(1) }
				} else {
					Text(title.isEmpty ? "Draft" : title).font(titleFont).foregroundStyle(.primary).lineLimit(1)
				}
				if conversationCount > 1 {
					Text(conversationCount, format: .number).font(Typography.meta).foregroundStyle(.secondary)
						.accessibilityLabel("\(conversationCount) messages")
				}
				Spacer(minLength: 4)
				if showsSubjectInTitle {
					if message.hasAttachment { HIcon(.attachment, size: 13).foregroundStyle(.secondary) }
					if message.flagged { HIcon(.flagged, size: 13).foregroundStyle(.orange) }
				}
				Text(MailDate.list(message.date))
					.font(Typography.meta).foregroundStyle(.secondary).lineLimit(1).fixedSize()
				if let account = store.accountID(of: message) ?? store.account?.id,
				   let badge = messageAvatars.destination(account: account, folder: message.mailboxId) {
					ProfileAvatar(key: badge.key, name: badge.name, size: 15)
						.help(badge.address)
						.accessibilityLabel(Text(verbatim: badge.address))
				}
			}
			if showsSubjectInTitle {
				Text(verbatim: " ").font(Typography.body).accessibilityHidden(true)
			} else {
				HStack(spacing: 4) {
					if subject.isEmpty { noSubject } else { Text(subject).font(subjectFont).foregroundStyle(.primary).lineLimit(1) }
					Spacer(minLength: 4)
					if message.hasAttachment { HIcon(.attachment, size: 13).foregroundStyle(.secondary) }
					if message.flagged { HIcon(.flagged, size: 13).foregroundStyle(.orange) }
				}
			}
			Text(verbatim: preview)
				.font(Typography.notice)
				.foregroundStyle(.secondary)
				.opacity(message.seen ? 0.8 : 1)
				.lineLimit(1, reservesSpace: true)
				.truncationMode(.tail)
				.accessibilityHidden(preview.isEmpty)
		}
		.padding(.leading, MessageRow.textInset)
		.padding(.trailing, 16)
		.padding(.vertical, 9)
		.frame(maxWidth: .infinity, alignment: .leading)
		.frame(height: MessageListView.rowHeight, alignment: .top)
		.background(
			RoundedRectangle(cornerRadius: 10, style: .continuous)
				.fill(isSelected ? AppTheme.railSelection : (isHovering || isMenuTarget ? AppTheme.rowHighlight : .clear))
				.overlay(alignment: .topLeading) {
					if !message.seen {
						Circle().fill(Color.accentColor).frame(width: 6, height: 6)
							.padding([.top, .leading], 6)
							.allowsHitTesting(false)
							.accessibilityHidden(true)
					}
				}
				.padding(.horizontal, 6)
		)
		.overlay(alignment: .topLeading) {
			if showAvatars {
				SenderAvatar(email: isDraft ? "" : message.fromEmail, name: title, size: MessageRow.avatarSize, usesProjectLogo: !isDraft, brandLookup: brandLookup, imapBrandImage: imapBrandImage)
					.padding(.leading, MessageRow.avatarInset).padding(.top, MessageRow.avatarTop)
			}
		}
		.overlay(alignment: .bottom) {
			if showsDivider {
				Rectangle().fill(AppTheme.cardStroke.opacity(0.7)).frame(height: 1).padding(.leading, MessageRow.textInset).padding(.trailing, 16)
			}
		}
		.contentShape(Rectangle())
		.onHover { isHovering = $0 }
	}
}

/// A sender's picture: their Gravatar when they have one, otherwise their initial on a color
/// picked from a hash of the address (the same palette and hash as the web app).
struct SenderAvatar: View {
	@AppStorage(ReadingSettings.useGravatarKey) private var useGravatar = false
	@Environment(MailStore.self) private var store

	@Environment(\.messageAvatars) private var messageAvatars
	let email: String
	let name: String
	var size: CGFloat = 32
	var usesProjectLogo = false
	var brandLookup: MessageBrandCache.Lookup?
	var imapBrandImage: NSImage?
	@State private var brand: (lookup: MessageBrandCache.Lookup, image: NSImage)?

	private var identity: String {
		let address = email.trimmingCharacters(in: .whitespaces).lowercased()
		return address.isEmpty ? name.trimmingCharacters(in: .whitespaces).lowercased() : address
	}

	private var initial: String {
		let source = (store.contacts.name(for: email) ?? name).trimmingCharacters(in: .whitespaces)
		return String((source.isEmpty ? email : source).prefix(1)).uppercased()
	}

	var body: some View {
		let projectImage = usesProjectLogo ? messageAvatars.senderKey(for: email).flatMap { store.avatars.images[$0] } : nil
		let workspaceBrand = brand.flatMap { $0.lookup == brandLookup ? $0.image : nil } ?? brandLookup.flatMap(store.cachedMessageBrand)
		Group {
			if let verifiedImage = workspaceBrand ?? imapBrandImage {
				Image(nsImage: verifiedImage).resizable().scaledToFit()
					.frame(width: size, height: size)
					.background(.white)
			} else if let image = projectImage ?? store.avatars.images[AvatarCache.contactKey(email)] {
				Image(nsImage: image).resizable().scaledToFill()
			} else {
				Text(initial.isEmpty ? "?" : initial)
					.font(.system(size: size * 0.42, weight: .semibold))
					.foregroundStyle(AvatarStyle.text)
					.frame(maxWidth: .infinity, maxHeight: .infinity)
					.background(AvatarStyle.background(for: identity))
			}
		}
		.frame(width: size, height: size)
		.clipShape(Circle())
		.task(id: brandLookup, priority: .utility) {
			guard let brandLookup else { brand = nil; return }
			// Skip rows swept past during a fast scroll.
			do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
			let image = await store.messageBrand(brandLookup)
			guard !Task.isCancelled else { return }
			brand = image.map { (brandLookup, $0) }
		}
		.task(id: projectImage == nil ? email + String(useGravatar) : nil) {
			if projectImage == nil { store.avatars.loadContact(email: email) }
		}
	}
}

/// Participates in the same SwiftUI update as the list rows. Window visibility
/// changes also release pending notifications when a mailbox is closed or minimized.
private struct MailListFrame: NSViewRepresentable {
	let store: MailStore
	let revision: Int

	final class Surface: NSView {
		weak var store: MailStore?

		override func viewDidMoveToWindow() {
			super.viewDidMoveToWindow()
			let name = NSWindow.didChangeOcclusionStateNotification
			NotificationCenter.default.removeObserver(self, name: name, object: nil)
			if let window {
				NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged), name: name, object: window)
			}
			visibilityChanged()
		}

		@objc private func visibilityChanged() { store?.checkMailListPresentation() }
		override func viewDidHide() { super.viewDidHide(); visibilityChanged() }
		override func hitTest(_ point: NSPoint) -> NSView? { nil }
	}

	func makeNSView(context: Context) -> Surface {
		let view = Surface()
		view.store = store
		return view
	}

	func updateNSView(_ view: Surface, context: Context) {
		store.mailListUpdated(view, revision: revision)
	}
}
