import SwiftUI
import MailflareCore

struct SidebarView: View {
	var onOpenItem: () -> Void = {}

	@Environment(MailStore.self) private var store
	@Environment(AppUpdater.self) private var updater
	@State private var switcherOpen = false
	@State private var editingInboxOrder = false
	@State private var headerHeight: CGFloat = 54
	#if DEBUG
	@State private var showingUpdatePreview = false
	#endif

	var body: some View {
		content.overlay(alignment: .top) {
			if store.settingsPage == nil {
				ZStack(alignment: .top) {
					if switcherOpen {
						Color.clear.contentShape(Rectangle()).onTapGesture { closeSwitcher() }
					}
					switcherCard
				}
			}
		}
	}

	private var content: some View {
		VStack(spacing: 0) {
			if store.settingsPage != nil {
				settingsMenu
			} else {
				mailMenu
			}
			footer
		}
	}

	/// Settings take the mailbox list's place: a way back to the inbox, then the pages.
	private var settingsMenu: some View {
		VStack(alignment: .leading, spacing: 2) {
			Button {
				store.settingsPage = nil
			} label: {
				HStack(spacing: 8) {
					HIcon(.arrowLeft, size: 15)
					Text("Back to Inbox").font(Typography.body)
					Spacer(minLength: 0)
				}
				.foregroundStyle(.primary)
				.padding(.horizontal, 12).padding(.vertical, 10)
				.contentShape(Rectangle())
			}
			.buttonStyle(.light)
			.keyboardShortcut(.escape, modifiers: [])
			.help("Back to Inbox (Esc)")
			.padding(.bottom, 6)
			ForEach(SettingsSection.allCases) { group in
				Text(group.title).font(Typography.meta.weight(.medium)).foregroundStyle(.secondary)
					.padding(.horizontal, 10).padding(.top, group == .general ? 6 : 14).padding(.bottom, 4)
				ForEach(group.pages) { page in
					SidebarRow(leading: .icon(page.icon), title: page.title, badge: 0, isSelected: store.settingsPage == page) {
						store.settingsPage = page
					}
				}
			}
			Spacer(minLength: 0)
		}
		.padding(.horizontal, Self.gutter)
		.frame(maxHeight: .infinity, alignment: .top)
	}

	private var mailMenu: some View {
		VStack(spacing: 0) {
			// The card floats above this column, so opening it doesn't push Compose down.
			Color.clear.frame(height: headerHeight).accessibilityHidden(true)
			composeButton
				.padding(.horizontal, Self.gutter)
				.padding(.vertical, 8)
			ScrollView {
				VStack(alignment: .leading, spacing: 2) {
					topList
					if editingInboxOrder || store.showsAllInboxes { inboxesSection } else { singleSections }
				}
				.padding(.horizontal, Self.gutter)
				.padding(.bottom, 12)
			}
		}
		.onDisappear { editingInboxOrder = false }
		.onChange(of: switcherOpen) { _, open in
			if open { editingInboxOrder = false }
		}
	}

	// MARK: Switcher header

	/// The same gutter on the left and the right of the sidebar.
	static let gutter: CGFloat = 10

	/// The account/inbox in view: pictures, name and address, with a chevron that opens the switcher.
	private var headerButton: some View {
		let activeView = store.activeView
		let inboxes = store.inboxAddresses
		let multipleInboxes = inboxes.count > 1
		let inbox = activeView != nil ? nil : (store.currentInbox ?? (multipleInboxes ? nil : inboxes.first))
		let accountSubtitle = multipleInboxes ? inboxCountText(inboxes.count) : (store.account?.email ?? "")
		return Button {
			switcherOpen.toggle()
		} label: {
			HStack(spacing: 10) {
				if let activeView {
					accountStack(activeView.accountIDs, size: 28, step: 15)
				} else if let inbox, let account = store.account {
					ProfileAvatar(key: AvatarCache.key(account: account.id, mailbox: inbox.id), name: store.label(inbox), size: 34)
				} else if !multipleInboxes, let account = store.account {
					// A single-inbox account (Gmail and the like): the account itself.
					ProfileAvatar(key: AvatarCache.key(account: account.id), name: store.accountName(account), size: 34)
				} else {
					avatarStack(inboxes, accountID: store.account?.id ?? "", size: 28, step: 15)
				}
				VStack(alignment: .leading, spacing: 1) {
					Text(store.scopeTitle).font(.system(size: 15, weight: .semibold)).lineLimit(1)
					Text(activeView.map(viewSummary) ?? inbox?.inboxEmail ?? accountSubtitle)
						.font(Typography.meta).foregroundStyle(.secondary).lineLimit(1)
				}
				Spacer(minLength: 0)
				HIcon(.chevronDown, size: 13).foregroundStyle(.secondary)
					.rotationEffect(.degrees(switcherOpen ? 180 : 0))
					.animation(.snappy(duration: 0.22), value: switcherOpen)
			}
			.padding(.horizontal, Self.gutter)
			.padding(.vertical, 10)
			.contentShape(Rectangle())
		}
		.buttonStyle(SwitcherHeaderButtonStyle())
		.help("Inboxes, accounts and sign-out")
	}

	/// The same header stays on screen while the account rows appear underneath it.
	private var switcherCard: some View {
		VStack(spacing: 0) {
			headerButton
				.fixedSize(horizontal: false, vertical: true)
				.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
			if switcherOpen { dropdown }
		}
		.background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
			.stroke(switcherOpen ? AppTheme.cardStroke : AppTheme.outline, lineWidth: 1))
		.padding(.horizontal, Self.gutter)
	}

	// The plain macOS button style dims the whole avatar stack on mouse-down.
	private struct SwitcherHeaderButtonStyle: ButtonStyle {
		func makeBody(configuration: Configuration) -> some View { configuration.label }
	}

	private var dropdown: some View {
		let rows = switcher
		return VStack(spacing: 0) {
			Rectangle().fill(AppTheme.cardStroke).frame(height: 1).padding(.horizontal, 10)
			ViewThatFits(in: .vertical) {
				rows.frame(minHeight: 280, alignment: .top)
				rows
				ScrollView { rows }.scrollBounceBehavior(.basedOnSize)
			}
			actionRow(.settings, "Manage Account") { closeSwitcher(); store.settingsPage = .accounts }
				.padding(.vertical, 6)
				.fixedSize(horizontal: false, vertical: true)
		}
	}

	private func inboxCountText(_ count: Int) -> String {
		count == 1 ? "1 inbox" : "\(count) inboxes"
	}

	private func accountCountText(_ count: Int) -> String {
		count == 1 ? "1 account" : "\(count) accounts"
	}

	/// Up to three account pictures, overlapped.
	private func accountStack(_ ids: [String], size: CGFloat, step: CGFloat) -> some View {
		let shown = Array(store.inAccountDisplayOrder(ids, by: \.self).prefix(3))
		return ZStack(alignment: .leading) {
			ForEach(Array(shown.enumerated()), id: \.element) { index, id in
				let account = store.accountList.first { $0.id == id }
				ProfileAvatar(key: AvatarCache.key(account: id), name: account.map(store.accountName) ?? "?", size: size)
					.overlay(Circle().stroke(AppTheme.elevated, lineWidth: 2))
					.offset(x: CGFloat(index) * step)
					.zIndex(Double(shown.count - index))
			}
		}
		.frame(width: size + step * CGFloat(max(shown.count - 1, 0)), height: size + 6, alignment: .leading)
	}

	/// "2 inboxes · 2 accounts" under a view's name.
	private func viewSummary(_ view: InboxView) -> String {
		let accounts = accountCountText(view.accountIDs.count)
		if view.id == MailStore.allAccountsID { return accounts }
		return "\(inboxCountText(view.members.count)) · \(accounts)"
	}

	/// Up to three pictures, overlapped.
	private func avatarStack(_ inboxes: [Mailbox], accountID: String, size: CGFloat, step: CGFloat) -> some View {
		let shown = Array(inboxes.prefix(3))
		return ZStack(alignment: .leading) {
			ForEach(Array(shown.enumerated()), id: \.element.id) { index, inbox in
				ProfileAvatar(key: AvatarCache.key(account: accountID, mailbox: inbox.id), name: store.label(inbox), size: size)
					.overlay(Circle().stroke(AppTheme.elevated, lineWidth: 2))
					.offset(x: CGFloat(index) * step)
					.zIndex(Double(shown.count - index))
			}
		}
		.frame(width: size + step * CGFloat(max(shown.count - 1, 0)), height: size + 6, alignment: .leading)
	}

	/// Each saved account: all of its inboxes, then each inbox on its own.
	private var switcher: some View {
		VStack(alignment: .leading, spacing: 2) {
			if store.accountList.count > 1 {
				allAccountsRow
				Rectangle().fill(AppTheme.cardStroke).frame(height: 1).padding(.vertical, 6).padding(.horizontal, 6)
			}
			ForEach(Array(store.displayedAccounts.enumerated()), id: \.element.id) { index, account in
				if index > 0 { Rectangle().fill(AppTheme.cardStroke).frame(height: 1).padding(.vertical, 6).padding(.horizontal, 6) }
				accountRows(account)
			}
			if !store.inboxViews.isEmpty {
				Rectangle().fill(AppTheme.cardStroke).frame(height: 1).padding(.vertical, 6).padding(.horizontal, 6)
				ForEach(store.inboxViews) { view in viewRow(view) }
			}
		}
		.padding(.vertical, 6)
	}

	/// The combined inbox for the accounts included in Settings.
	private var allAccountsRow: some View {
		let view = store.allAccountsView
		return SwitcherRow(
			isSelected: store.isAllAccounts,
			unread: store.unreadAllAccounts,
			action: { store.selectAllAccounts(); closeSwitcher() }
		) {
			accountStack(view.accountIDs, size: 24, step: 13)
		} text: {
			Text(view.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
			Text(accountCountText(view.accountIDs.count)).font(Typography.meta).foregroundStyle(.secondary).lineLimit(1)
		}
	}

	private func viewRow(_ view: InboxView) -> some View {
	SwitcherRow(
		isSelected: store.activeViewID == view.id,
		unread: store.unreadCount(of: view),
		action: { store.selectView(view.id); closeSwitcher() }
	) {
		accountStack(view.accountIDs, size: 24, step: 13)
	} text: {
		Text(view.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
		Text(viewSummary(view)).font(Typography.meta).foregroundStyle(.secondary).lineLimit(1)
	}
}

private func actionRow(_ icon: AppIcon, _ title: String, action: @escaping () -> Void) -> some View {
		SwitcherRow(isSelected: false, unread: 0, action: action) {
			HIcon(icon, size: 16).foregroundStyle(.secondary).frame(width: 26)
		} text: {
			Text(title).font(Typography.body)
		}
	}

	@ViewBuilder
	private func accountRows(_ account: Account) -> some View {
		let locked = store.lockedAccounts.contains(account.id)
		let inboxes = store.inboxAddresses(of: account.id)
		let isCurrent = account.id == store.account?.id
		let showInboxes = inboxes.count > 1
		let title = if locked {
			MailProviders.name(for: account)
		} else if showInboxes {
			MailStore.allInboxesTitle
		} else {
			inboxes.first.map(store.label) ?? store.accountName(account)
		}
		SwitcherRow(
			isSelected: store.activeViewID == nil && isCurrent && (store.currentInbox == nil || !showInboxes),
			unread: store.unreadCount(accountID: account.id, inbox: nil),
			action: {
				if locked { store.requestSignIn(for: account) }
				else { store.selectInbox(nil, accountID: account.id) }
				closeSwitcher()
			}
		) {
			if locked {
				HIcon(.lock).foregroundStyle(.secondary).frame(width: 32)
			} else if showInboxes {
				avatarStack(inboxes, accountID: account.id, size: 26, step: 14)
			} else {
				ProfileAvatar(key: AvatarCache.key(account: account.id), name: store.accountName(account), size: 32)
			}
		} text: {
			Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
			Text(locked ? (store.unavailableKeychains.contains(account.id) ? "Keychain unavailable" : "Sign in again") : (showInboxes ? inboxCountText(inboxes.count) : account.email))
				.font(Typography.meta).foregroundStyle(.secondary).lineLimit(1)
		}
		if showInboxes {
			ForEach(inboxes) { inbox in
				SwitcherRow(
					isSelected: store.activeViewID == nil && isCurrent && store.currentInbox?.id == inbox.id,
					unread: store.unreadCount(accountID: account.id, inbox: inbox),
					indent: true,
					action: { store.selectInbox(inbox, accountID: account.id); closeSwitcher() }
				) {
					ProfileAvatar(key: AvatarCache.key(account: account.id, mailbox: inbox.id), name: store.label(inbox), size: 28)
				} text: {
					Text(store.label(inbox)).font(.system(size: 13.5, weight: .medium)).lineLimit(1)
					Text(inbox.inboxEmail).font(Typography.meta).foregroundStyle(.secondary).lineLimit(1)
				}
			}
		}
	}

	private func closeSwitcher() { switcherOpen = false }

	// MARK: Items and sections

	private func collapsed(_ id: String) -> Bool { store.collapsedSections.contains(id) }

	/// A small collapsible heading shared by the sections.
	private func heading(_ id: String, _ title: String) -> some View {
		Button {
			withAnimation(.snappy(duration: 0.2)) { store.toggleSection(id) }
		} label: {
			HStack(spacing: 5) {
				Text(title).font(Typography.meta.weight(.medium)).lineLimit(1)
				HIcon(.chevronRight, size: 10).rotationEffect(.degrees(collapsed(id) ? 0 : 90))
				Spacer(minLength: 0)
			}
			.foregroundStyle(.secondary)
			.padding(.horizontal, 10).padding(.top, 14).padding(.bottom, 4)
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.help(collapsed(id) ? "Show \(title)" : "Hide \(title)")
	}

	private func openTopItem(_ item: SidebarItem) {
		store.openTopItem(item)
		onOpenItem()
	}

	/// Everything Organize has on, directly below Today, over the whole scope the dropdown chose. The
	/// custom tabs follow Today (or lead, when Today is turned off), each with its unread count.
	private var topList: some View {
		VStack(alignment: .leading, spacing: 2) {
			if !store.unifiedShows(.today) { customTabRows }
			ForEach(UnifiedViewKind.allCases.filter { store.unifiedShows($0) }) { kind in
				let badge = kind == .inbox || kind == .today || kind == .spam ? store.unreadCount(for: kind.item) : 0
				SidebarRow(leading: .icon(kind.icon), title: kind.title, badge: badge,
						   isSelected: store.settingsPage == nil && store.focus == nil && store.sidebar == kind.item) {
					openTopItem(kind.item)
				}
				.modifier(SidebarMailDrop(target: kind == .archive ? .archive(account: nil, inbox: nil) : nil))
				if kind == .today { customTabRows }
			}
		}
		.padding(.top, 4)
	}

	@ViewBuilder
	private var customTabRows: some View {
		ForEach(store.customTabs) { tab in
			let item = SidebarItem.customTab(tab.id)
			SidebarRow(leading: .icon(tab.appIcon), title: tab.name, badge: store.unreadCount(for: item),
					   isSelected: store.settingsPage == nil && store.focus == nil && store.sidebar == item) {
				openTopItem(item)
			}
		}
	}

	/// Views hidden in Organize are still available when the picker shows one inbox.
	@ViewBuilder
	private var offRows: some View {
		let accountID = store.account?.id ?? ""
		let inbox = store.scopeInbox
		ForEach(UnifiedViewKind.allCases.filter { !store.unifiedShows($0) }) { kind in
			if kind != .archive || store.hasRole("archive", accountID: accountID, inbox: inbox) {
				let badge = switch kind {
				case .inbox: store.unreadCount(accountID: accountID, inbox: inbox)
				case .spam: store.unreadCount(accountID: accountID, inbox: inbox, role: "junk")
				default: 0
				}
				SidebarRow(
					leading: .icon(kind.icon), title: kind.title,
					badge: badge,
					isSelected: store.settingsPage == nil && store.focus == nil && store.sidebar == kind.item
				) {
					openTopItem(kind.item)
				}
				.modifier(SidebarMailDrop(target: kind == .archive ? .archive(account: accountID, inbox: inbox?.id) : nil))
			}
		}
	}

	private func folderRow(_ box: Mailbox) -> some View {
		let item = SidebarItem.mailbox(box.id)
		return SidebarRow(
			leading: .icon(store.isGmail ? .label : .folder), title: box.name, badge: Int(box.unreadEmails),
			isSelected: store.settingsPage == nil && store.focus == nil && store.sidebar == item
		) {
			openTopItem(item)
		}
		.modifier(SidebarMailDrop(target: MailStore.isPending(box) ? nil : .folder(box)))
		// Shown before the server has made it.
		.opacity(MailStore.isPending(box) ? 0.5 : 1)
		.contextMenu {
			if !MailStore.isPending(box), let account = store.account, let support = store.folderSupport(accountID: account.id) {
				if support.canRename {
					Button("Rename \(support.noun.capitalized)…") { store.folderRequest = .init(accountID: account.id, kind: .rename(box)) }
				}
				if support.canDelete {
					Button("Delete \(support.noun.capitalized)…", role: .destructive) { store.folderRequest = .init(accountID: account.id, kind: .delete(box)) }
				}
			}
		}
	}

	/// One inbox in view: its own section with the views Organize has off, then its folders or labels.
	@ViewBuilder
	private var singleSections: some View {
		let hasOff = UnifiedViewKind.allCases.contains { !store.unifiedShows($0) }
		let folders = store.scopeFolders
		if hasOff {
			let id = "inbox-off"
			orderHeading(id, store.scopeTitle)
			if !collapsed(id) { offRows }
		} else if store.allSidebarGroups.count > 1 {
			orderHeading(nil, store.scopeTitle)
		}
		let canCreate = store.account.map { store.canCreateFolders(accountID: $0.id) } ?? false
		if folders.isEmpty && canCreate {
			// Nothing to list yet: a button stands in for the section until one is made.
			let noun = store.isGmail ? "Label" : "Folder"
			SidebarRow(leading: .icon(.add), title: "Add \(noun)", badge: 0, isSelected: false) {
				guard let account = store.account else { return }
				store.folderRequest = .init(accountID: account.id, kind: .create(parentID: (store.scopeInbox ?? store.inboxAddresses.first)?.id))
			}
			.padding(.top, 10)
		} else if !folders.isEmpty {
			let subID = "open:inbox-folders"
			let open = store.collapsedSections.contains(subID)
			let noun = store.isGmail ? "Label" : "Folder"
			foldHeading(noun + "s", isOpen: open, onAdd: canCreate ? {
				guard let account = store.account else { return }
				store.folderRequest = .init(accountID: account.id, kind: .create(parentID: (store.scopeInbox ?? store.inboxAddresses.first)?.id))
			} : nil) { store.toggleSection(subID) }
			if open { ForEach(folders) { box in folderRow(box) } }
		}
	}

	/// Inbox shortcuts within the scope selected in the account picker.
	private var inboxesSection: some View {
		VStack(alignment: .leading, spacing: 2) {
			let id = store.activeViewID == nil ? "inboxes" : "accounts"
			orderHeading(editingInboxOrder ? nil : id, "Inboxes")
			if editingInboxOrder {
				let rows = store.allSidebarGroups.map(OrderRow.init)
				AccountOrderList(accounts: rows, rowHeight: 36, showsSeparators: false,
								 name: \.title, move: store.moveSidebarGroup(_:relativeTo:before:)) { row in
					HStack(spacing: 8) {
						ProfileAvatar(key: row.avatarKey, name: row.title, size: 20)
						Text(row.title).font(Typography.body.weight(.medium)).lineLimit(1)
						Spacer(minLength: 0)
					}
					.padding(.trailing, 10)
					.help(row.address)
					.environment(store)
				}
			} else if !collapsed(id) {
				ForEach(store.sidebarGroups) { group in
					SidebarRow(leading: .avatar(group.avatarKey), title: group.title,
							   badge: store.unreadCount(accountID: group.account.id, inbox: group.inbox),
							   isSelected: store.focus == group.focus && store.sidebar == .allInboxes) {
						store.openGroupItem(.allInboxes, in: group)
						onOpenItem()
					}
					.help(group.help)
				}
			}
		}
	}

	private struct OrderRow: Identifiable, Equatable {
		let id: String
		let title: String
		let address: String
		let avatarKey: String

		init(_ group: MailStore.SidebarGroup) {
			id = group.id
			title = group.title
			address = group.help
			avatarKey = group.avatarKey
		}
	}

	private func orderHeading(_ id: String?, _ title: String) -> some View {
		HStack(spacing: 0) {
			if let id {
				heading(id, title)
			} else {
				Text(title).font(Typography.meta.weight(.medium)).foregroundStyle(.secondary)
					.padding(.leading, 10).padding(.top, 14).padding(.bottom, 4)
				Spacer(minLength: 4)
			}
			if editingInboxOrder {
				Button("Done") { editingInboxOrder = false }
					.buttonStyle(.plain)
					.font(Typography.meta.weight(.semibold))
					.foregroundStyle(Color.accentColor)
					.keyboardShortcut(.cancelAction)
					.padding(.top, 10).padding(.trailing, 10)
			} else if store.allSidebarGroups.count > 1 {
				Menu {
					Button("Edit Order") { editingInboxOrder = true }
				} label: {
					HIcon(.more, size: 15).frame(width: 24, height: 20).contentShape(Rectangle())
				}
				.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
				.fixedSize()
				.accessibilityLabel("Inbox options")
				.help("Inbox options")
				.padding(.top, 10).padding(.trailing, 6)
			}
		}
	}

	/// A section heading like `heading`, closed until opened (its state is kept under an `open:` key).
	/// `onAdd` puts a + at the right end.
	private func foldHeading(_ title: String, isOpen: Bool, onAdd: (() -> Void)? = nil, toggle: @escaping () -> Void) -> some View {
		HStack(spacing: 0) {
			Button {
				withAnimation(.snappy(duration: 0.2)) { toggle() }
			} label: {
				HStack(spacing: 5) {
					Text(title).font(Typography.meta.weight(.medium)).lineLimit(1)
					HIcon(.chevronRight, size: 10).rotationEffect(.degrees(isOpen ? 90 : 0))
					Spacer(minLength: 0)
				}
				.foregroundStyle(.secondary)
				.contentShape(Rectangle())
			}
			.buttonStyle(.plain)
			.help(isOpen ? "Hide \(title)" : "Show \(title)")
			if let onAdd { addButton(title: title, action: onAdd) }
		}
		.padding(.horizontal, 10).padding(.top, 14).padding(.bottom, 4)
	}

	private func addButton(title: String, action: @escaping () -> Void) -> some View {
		let noun = title.hasSuffix("s") ? String(title.dropLast()) : title
		return Button(action: action) {
			HIcon(.add, size: 12).foregroundStyle(.secondary).frame(width: 22, height: 18).contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.help("New \(noun)")
	}

	// MARK: Footer

	/// The brand and version as a footnote, with a connection note above it when offline.
	private var footer: some View {
		VStack(alignment: .leading, spacing: 4) {
			if let note = store.connectionNote {
				Text(note).font(.footnote).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
			}
			// Inside Settings the menu above is the way around, so this entry is only for the mail view.
			if store.settingsPage == nil {
				Button { store.settingsPage = .general } label: {
					HStack(spacing: 8) {
						HIcon(.settings, size: 15)
						Text("Settings").font(Typography.body)
						Spacer(minLength: 0)
					}
					.foregroundStyle(Color.secondary)
					.padding(.vertical, 6)
					.contentShape(Rectangle())
				}
				.buttonStyle(.plain)
				.help("Settings (⌘,)")
			}
			versionRow
		}
		.frame(maxWidth: .infinity, alignment: .leading)
		.padding(.horizontal, Self.gutter * 2).padding(.top, 8).padding(.bottom, 12)
	}

	private var composeButton: some View {
		let drafts = store.minimizedDrafts
		return HStack(spacing: 6) {
			Button { store.newMessage() } label: {
				HStack(spacing: 6) {
					HIcon(.compose, size: 15)
					Text("Compose")
				}
				.frame(maxWidth: .infinity)
				.padding(.vertical, 3)
			}
			.buttonStyle(.pillProminent)
			.help("New Message (⌘N)")
			if !drafts.isEmpty {
				Menu {
					Section("Local Drafts") {
						ForEach(drafts) { draft in
							Button(draft.subject.isEmpty ? "(No Subject)" : draft.subject) { store.resumeDraft(draft.id) }
						}
					}
					Menu("Discard Local Draft") {
						ForEach(drafts) { draft in
							Button(draft.subject.isEmpty ? "(No Subject)" : draft.subject, role: .destructive) {
								store.discardComposer(draft)
							}
							.disabled(store.compose?.id == draft.id)
						}
					}
				} label: {
					HIcon(.copy)
				}
				.fixedSize()
				.accessibilityLabel("Local Drafts")
				.help("Local Drafts")
			}
		}
	}

	@ViewBuilder private var versionRow: some View {
		if let release = updater.available {
			switch updater.phase {
			case .idle:
				updateButton { Task { await updater.install() } }
					.help("Install Sentlu \(release.version) and restart")
			case .downloading, .installing:
				HStack(spacing: 6) {
					ProgressView().controlSize(.mini)
					Text(updater.phase == .downloading ? "Downloading \(release.version)…" : "Installing…").font(.footnote)
				}
			case .failed(let message):
				Text(message).font(.footnote).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
				updateButton("Retry Update") { Task { await updater.install() } }
			}
		} else {
			#if DEBUG
			if ProcessInfo.processInfo.arguments.contains("--preview-sidebar-update") {
				updateButton { showingUpdatePreview = true }
					.alert("Update preview", isPresented: $showingUpdatePreview) {
						Button("OK") {}
					} message: {
						Text("In a release build, this button installs the update and restarts Sentlu.")
					}
			} else {
				installedVersion
			}
			#else
			installedVersion
			#endif
		}
	}

	private var installedVersion: some View {
		Text("\(store.displayBrandName) v\(MailStore.appVersion)")
			.font(Typography.meta.weight(.medium)).foregroundStyle(.tertiary).lineLimit(1)
	}

	private func updateButton(_ title: LocalizedStringKey = "Update and Restart", action: @escaping () -> Void) -> some View {
		Button(action: action) {
			Label {
				Text(title)
			} icon: {
				HIcon(.downloadCircle, size: 13)
			}
				.font(Typography.meta.weight(.semibold))
				.foregroundStyle(Color(white: 0.08))
				.frame(maxWidth: .infinity)
		}
		.buttonStyle(.borderedProminent)
		.buttonBorderShape(.roundedRectangle(radius: 8))
		.tint(.green)
	}
}

/// A selectable sidebar row with an icon or inbox avatar and an optional unread count.
private struct SidebarRow: View {
	enum Leading {
		case icon(AppIcon)
		case avatar(String)
	}

	var leading: Leading
	var title: String
	var badge: Int
	var isSelected: Bool
	var action: () -> Void

	@State private var isHovering = false

	var body: some View {
		Button(action: action) {
			HStack(spacing: 10) {
				switch leading {
				case .icon(let icon):
					HIcon(icon, size: 16).foregroundStyle(isSelected ? Color.primary : Color.secondary)
				case .avatar(let key):
					ProfileAvatar(key: key, name: title, size: 20).accessibilityHidden(true)
				}
				Text(title).font(Typography.body).lineLimit(1).foregroundStyle(.primary.opacity(0.94))
				Spacer(minLength: 4)
				if badge > 0 { CountBadge(count: badge) }
			}
			.padding(.horizontal, 10)
			.padding(.vertical, 7)
			.background(
				RoundedRectangle(cornerRadius: 8, style: .continuous)
					.fill(isSelected ? AppTheme.railSelection : (isHovering ? AppTheme.rowHighlight : .clear))
			)
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.accessibilityAddTraits(isSelected ? .isSelected : [])
		.onHover { isHovering = $0 }
	}
}


/// One line of the account switcher: pictures, name and address, unread count, and a check when chosen.
private struct SwitcherRow<Leading: View, Text_: View>: View {
	var isSelected: Bool
	var unread: Int
	var indent = false
	var action: () -> Void
	@ViewBuilder var leading: Leading
	@ViewBuilder var text: Text_

	@State private var isHovering = false

	var body: some View {
		Button(action: action) {
			HStack(spacing: 10) {
				leading
				VStack(alignment: .leading, spacing: 1) { text }
				Spacer(minLength: 4)
				if unread > 0 { CountBadge(count: unread) }
			}
			.padding(.leading, indent ? 22 : 10).padding(.trailing, 10).padding(.vertical, 6)
			.background(RoundedRectangle(cornerRadius: 9, style: .continuous)
				.fill(isSelected ? AppTheme.railSelection : (isHovering ? AppTheme.rowHighlight : .clear)))
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.padding(.horizontal, 4)
		.onHover { isHovering = $0 }
	}
}

/// A round profile picture with the Sentlu mark for Workspace accounts and initials elsewhere.
struct ProfileAvatar: View {
	@Environment(MailStore.self) private var store
	var key: String
	var name: String
	var size: CGFloat

	var body: some View {
		Group {
			if let image = store.avatars.displayImage(for: key, accounts: store.accountList) {
				Image(nsImage: image).resizable().scaledToFill()
			} else {
				Text(initials)
					.font(.system(size: size * 0.42, weight: .semibold))
					.foregroundStyle(AvatarStyle.text)
					.frame(maxWidth: .infinity, maxHeight: .infinity)
					.background(AvatarStyle.background(for: key))
			}
		}
		.frame(width: size, height: size)
		.clipShape(Circle())
	}

	private var initials: String {
		let letter = name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() }
		return letter ?? "?"
	}
}

/// An unread count in a fully rounded, softly filled pill.
struct CountBadge: View {
	var count: Int

	var body: some View {
		Text(count > 999 ? "999+" : "\(count)")
			.font(Typography.meta.weight(.medium))
			.foregroundStyle(.secondary)
			.padding(.horizontal, 7).padding(.vertical, 1)
			.frame(minWidth: 22)
			.background(Capsule().fill(AppTheme.rowHighlight))
	}
}
