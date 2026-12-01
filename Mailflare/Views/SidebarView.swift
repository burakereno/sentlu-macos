import SwiftUI
import MailflareCore

struct SidebarView: View {
	@Environment(MailStore.self) private var store
	@Environment(AppUpdater.self) private var updater
	@State private var switcherOpen = false
	#if DEBUG
	@State private var showingUpdatePreview = false
	#endif

	var body: some View {
		content.overlay(alignment: .top) {
			// The dropdown covers the header's place, its top edge level with the main body's.
			if switcherOpen, store.settingsPage == nil {
				dropdown.transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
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
					SidebarRow(icon: page.icon, title: page.title, badge: 0, tint: nil, isSelected: store.settingsPage == page) {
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
			header
				.opacity(switcherOpen ? 0 : 1)
				.allowsHitTesting(!switcherOpen)
			composeButton
				.padding(.horizontal, Self.gutter)
				.padding(.vertical, 8)
			ScrollView {
				VStack(alignment: .leading, spacing: 2) {
					topList
					if store.showsAllInboxes { accountsSection } else { singleSections }
				}
				.padding(.horizontal, Self.gutter)
				.padding(.bottom, 12)
			}
		}
		.overlay {
			if switcherOpen { Color.clear.contentShape(Rectangle()).onTapGesture { closeSwitcher() } }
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
			withAnimation(.snappy(duration: 0.22)) { switcherOpen.toggle() }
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
			}
			.padding(.horizontal, Self.gutter)
			.padding(.vertical, 10)
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.help("Inboxes, accounts and sign-out")
	}

	/// The header is always a bordered card, its top edge level with the main body's; opening the
	/// dropdown grows this same card downward.
	private var header: some View {
		headerButton
			.background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
			.overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppTheme.outline, lineWidth: 1))
			.padding(.horizontal, Self.gutter)
	}

	/// The open dropdown: the header card extended with the accounts, inboxes and account actions.
	private var dropdown: some View {
		let rows = switcher
		return VStack(spacing: 0) {
			headerButton
				.fixedSize(horizontal: false, vertical: true)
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
		.background(AppTheme.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppTheme.cardStroke, lineWidth: 1))
		.padding(.horizontal, Self.gutter)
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
				Image(systemName: "lock").foregroundStyle(.secondary).frame(width: 32)
			} else if showInboxes {
				avatarStack(inboxes, accountID: account.id, size: 26, step: 14)
			} else {
				ProfileAvatar(key: AvatarCache.key(account: account.id), name: store.accountName(account), size: 32)
			}
		} text: {
			Text(locked ? MailProviders.name(for: account) : (showInboxes ? MailStore.allInboxesTitle : store.switcherName(account)))
				.font(.system(size: 14, weight: .semibold)).lineLimit(1)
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

	private func closeSwitcher() { withAnimation(.snappy(duration: 0.22)) { switcherOpen = false } }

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

	/// Everything Organize has on, directly below Today, over the whole scope the dropdown chose. The
	/// custom tabs follow Today (or lead, when Today is turned off), each with its unread count.
	private var topList: some View {
		VStack(alignment: .leading, spacing: 2) {
			if !store.unifiedShows(.today) { customTabRows }
			ForEach(UnifiedViewKind.allCases.filter { store.unifiedShows($0) }) { kind in
				let title = kind == .inbox ? (store.showsAllInboxes ? "Inboxes" : "Inbox") : kind.title
				let badge = kind == .inbox || kind == .today ? store.unreadCount(for: kind.item) : 0
				SidebarRow(icon: kind.icon, title: title, badge: badge, tint: nil,
						   isSelected: store.settingsPage == nil && store.focus == nil && store.sidebar == kind.item) {
					store.openTopItem(kind.item)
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
			SidebarRow(icon: tab.appIcon, title: tab.name, badge: store.unreadCount(for: item), tint: nil,
					   isSelected: store.settingsPage == nil && store.focus == nil && store.sidebar == item) {
				store.openTopItem(item)
			}
		}
	}

	/// The views Organize has off, as rows of one group or of the one inbox in view.
	@ViewBuilder
	private func offRows(group: MailStore.SidebarGroup?) -> some View {
		let accountID = group?.account.id ?? store.account?.id ?? ""
		let inbox = group != nil ? group?.inbox : store.scopeInbox
		let selectedFocus = group?.focus
		ForEach(UnifiedViewKind.allCases.filter { !store.unifiedShows($0) || ($0 == .inbox && group != nil) }) { kind in
			if kind != .archive || store.hasRole("archive", accountID: accountID, inbox: inbox) {
				SidebarRow(
					icon: kind.icon, title: kind == .inbox ? "Inbox" : kind.title,
					badge: kind == .inbox ? store.unreadCount(accountID: accountID, inbox: inbox) : 0, tint: nil,
					isSelected: store.settingsPage == nil && store.focus == selectedFocus && store.sidebar == kind.item
				) {
					if let group { store.openGroupItem(kind.item, in: group) } else { store.openTopItem(kind.item) }
				}
				.modifier(SidebarMailDrop(target: kind == .archive ? .archive(account: accountID, inbox: inbox?.id) : nil))
			}
		}
	}

	/// A folder or label row: of a group (any account in view) or of the one inbox in view.
	private func folderRow(_ box: Mailbox, group: MailStore.SidebarGroup?) -> some View {
		let item: SidebarItem = group != nil && store.activeViewID != nil
			? .mailbox(ViewMessageID.make(account: group!.account.id, message: box.id)) : .mailbox(box.id)
		let gmail = (group?.account ?? store.account).map(store.isGmailAccount) ?? false
		return SidebarRow(
			icon: gmail ? .label : .folder, title: box.name, badge: Int(box.unreadEmails), tint: nil,
			isSelected: store.settingsPage == nil && store.focus == group?.focus && store.sidebar == item
		) {
			if let group { store.openGroupItem(item, in: group) } else { store.openTopItem(item) }
		}
		.modifier(SidebarMailDrop(target: MailStore.isPending(box) ? nil : .folder(box)))
		// Shown before the server has made it.
		.opacity(MailStore.isPending(box) ? 0.5 : 1)
		.contextMenu {
			if !MailStore.isPending(box), let account = group?.account ?? store.account, let support = store.folderSupport(accountID: account.id) {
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
			heading(id, store.scopeTitle)
			if !collapsed(id) { offRows(group: nil) }
		}
		let canCreate = store.account.map { store.canCreateFolders(accountID: $0.id) } ?? false
		if folders.isEmpty && canCreate {
			// Nothing to list yet: a button stands in for the section until one is made.
			let noun = store.isGmail ? "Label" : "Folder"
			SidebarRow(icon: .add, title: "Add \(noun)", badge: 0, tint: nil, isSelected: false) {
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
			if open { ForEach(folders) { box in folderRow(box, group: nil) } }
		}
	}

	/// Several inboxes in view: one level of groups, each an account or an inbox of one.
	private var accountsSection: some View {
		VStack(alignment: .leading, spacing: 2) {
			// One account's own inboxes are just "Inboxes"; across accounts they are "Accounts".
			let own = store.activeViewID == nil
			heading(own ? "inboxes" : "accounts", own ? "Inboxes" : "Accounts")
			if !collapsed(own ? "inboxes" : "accounts") {
				ForEach(store.sidebarGroups) { group in groupView(group) }
			}
		}
	}

	private func groupView(_ group: MailStore.SidebarGroup) -> some View {
		let id = "grp:" + group.id
		return VStack(alignment: .leading, spacing: 2) {
			groupHeader(id, avatarKey: group.avatarKey, name: group.title, help: group.help,
						unread: store.unreadCount(accountID: group.account.id, inbox: group.inbox))
			if !collapsed(id) {
				// Rows line up under the avatar: chevron column (12) + gap (8) past the header's inset.
				VStack(alignment: .leading, spacing: 2) {
					offRows(group: group)
					let folders = store.customFolders(of: group.account.id, inbox: group.inbox)
					let canCreate = store.canCreateFolders(accountID: group.account.id)
					if folders.isEmpty && canCreate {
						SidebarRow(icon: .add, title: store.isGmailAccount(group.account) ? "Add Label" : "Add Folder", badge: 0, tint: nil, isSelected: false) {
							let parent = group.inbox ?? store.inboxAddresses(of: group.account.id).first
							store.folderRequest = .init(accountID: group.account.id, kind: .create(parentID: parent?.id))
						}
					} else if !folders.isEmpty {
						let subID = "open:" + id + "-folders"
						let open = store.collapsedSections.contains(subID)
						subHeading(store.isGmailAccount(group.account) ? "Labels" : "Folders", isOpen: open, onAdd: canCreate ? {
							let parent = group.inbox ?? store.inboxAddresses(of: group.account.id).first
							store.folderRequest = .init(accountID: group.account.id, kind: .create(parentID: parent?.id))
						} : nil) { store.toggleSection(subID) }
						if open { ForEach(folders) { box in folderRow(box, group: group) } }
					}
				}
				.padding(.leading, 20)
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

	/// A folded sub-section heading inside a group; the group keeps its state under an `open:` key,
	/// so it starts closed.
	private func subHeading(_ title: String, isOpen: Bool, onAdd: (() -> Void)? = nil, toggle: @escaping () -> Void) -> some View {
		HStack(spacing: 0) {
			Button {
				withAnimation(.snappy(duration: 0.2)) { toggle() }
			} label: {
				HStack(spacing: 8) {
					HIcon(.chevronRight, size: 10).rotationEffect(.degrees(isOpen ? 90 : 0)).frame(width: 16)
					Text(title).font(Typography.meta.weight(.medium))
					Spacer(minLength: 0)
				}
				.foregroundStyle(.secondary)
				.contentShape(Rectangle())
			}
			.buttonStyle(.plain)
			.help(isOpen ? "Hide \(title)" : "Show \(title)")
			if let onAdd { addButton(title: title, action: onAdd) }
		}
		.padding(.horizontal, 10).padding(.vertical, 6)
	}

	private func addButton(title: String, action: @escaping () -> Void) -> some View {
		let noun = title.hasSuffix("s") ? String(title.dropLast()) : title
		return Button(action: action) {
			HIcon(.add, size: 12).foregroundStyle(.secondary).frame(width: 22, height: 18).contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.help("New \(noun)")
	}

	/// A collapsible heading for an account, or for one of its inboxes.
	private func groupHeader(_ id: String, avatarKey: String, name: String, help: String, unread: Int, size: CGFloat = 20) -> some View {
		Button {
			withAnimation(.snappy(duration: 0.2)) { store.toggleSection(id) }
		} label: {
			HStack(spacing: 8) {
				HIcon(.chevronRight, size: 10).rotationEffect(.degrees(collapsed(id) ? 0 : 90)).frame(width: 12)
				ProfileAvatar(key: avatarKey, name: name, size: size)
				Text(name).font(Typography.body.weight(.medium)).lineLimit(1)
				Spacer(minLength: 4)
				if collapsed(id) && unread > 0 { CountBadge(count: unread) }
			}
			.foregroundStyle(.primary.opacity(0.94))
			.padding(.horizontal, 10).padding(.vertical, 7)
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.help(help)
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
					Image(systemName: "doc.on.doc")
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
			Label(title, systemImage: "arrow.down.circle")
				.font(Typography.meta.weight(.semibold))
				.foregroundStyle(Color(white: 0.08))
				.frame(maxWidth: .infinity)
		}
		.buttonStyle(.borderedProminent)
		.buttonBorderShape(.roundedRectangle(radius: 8))
		.tint(.green)
	}
}

/// One sidebar line: glyph, name, unread count. Selected rows fill like PiCode's, hovered rows lift faintly.
private struct SidebarRow: View {
	var icon: AppIcon
	var title: String
	var badge: Int
	var tint: Color?
	var isSelected: Bool
	var action: () -> Void

	@State private var isHovering = false

	var body: some View {
		Button(action: action) {
			HStack(spacing: 10) {
				HIcon(icon, size: 16).foregroundStyle(tint ?? (isSelected ? Color.primary : Color.secondary))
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

/// A round profile picture, or the initials on a hashed-color circle when there is none (the cache
/// tries the server's picture, then Gravatar, before this).
struct ProfileAvatar: View {
	@Environment(MailStore.self) private var store
	var key: String
	var name: String
	var size: CGFloat

	var body: some View {
		Group {
			if let image = store.avatars.images[key] {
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
