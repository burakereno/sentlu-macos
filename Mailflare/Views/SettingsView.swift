import SwiftUI
import MailflareCore
import UniformTypeIdentifiers

/// The Settings page in the main card, chosen from the sidebar's settings menu.
struct SettingsView: View {
	@Environment(MailStore.self) private var store
	var page: SettingsPage

	var body: some View {
		VStack(spacing: 0) {
			Text(page.title)
				.font(.system(size: 15, weight: .semibold))
				.frame(maxWidth: .infinity, alignment: .leading)
				.padding(.horizontal, 24)
				.frame(height: PaneHeader.height)
			Rectangle().fill(AppTheme.cardStroke).frame(height: 1)
			ScrollView {
				VStack(alignment: .leading, spacing: 22) {
					switch page {
					case .general: GeneralSettings()
					case .notifications: NotificationSettingsPage()
					case .accounts: AccountSettings()
					case .outbox: OutboxSettings()
					case .ai: AISettingsPage()
					case .mcp: MCPSettingsPage()
					case .license: LicenseSettings()
					case .support: SupportSettings()
					case .about: AboutSettings()
					}
				}
				.frame(maxWidth: 560, alignment: .leading)
				.padding(24)
				.frame(maxWidth: .infinity, alignment: .top)
			}
		}
		.background(AppTheme.background)
	}
}

// MARK: Building blocks

/// A titled card of rows. Rows are separated with `SettingsDivider`, and each brings its own
/// vertical padding, so a single row and a long list both sit evenly.
struct SettingsGroup<Content: View>: View {
	var title: String
	var footer: String?
	@ViewBuilder var content: Content

	var body: some View {
		VStack(alignment: .leading, spacing: 8) {
			Text(title).font(Typography.meta.weight(.medium)).foregroundStyle(.secondary)
			VStack(alignment: .leading, spacing: 0) { content }
				.frame(maxWidth: .infinity, alignment: .leading)
				.padding(.horizontal, 14)
				.background(AppTheme.composerContextFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
			if let footer {
				Text(footer).font(Typography.meta).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
			}
		}
	}
}

struct SettingsDivider: View {
	var body: some View { Rectangle().fill(AppTheme.cardStroke).frame(height: 1) }
}

/// One line of a group: content with the group's row padding.
struct SettingsRow<Content: View>: View {
	@ViewBuilder var content: Content

	var body: some View {
		HStack(spacing: 10) { content }
			.frame(maxWidth: .infinity, alignment: .leading)
			.padding(.vertical, 12)
	}
}

/// The label on the left, the switch on the right.
private struct SettingsToggle: View {
	var title: String
	var detail: String?
	@Binding var isOn: Bool

	var body: some View {
		SettingsRow {
			VStack(alignment: .leading, spacing: 2) {
				Text(title).font(Typography.body)
				if let detail {
					Text(detail).font(Typography.meta).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
				}
			}
			Spacer(minLength: 12)
			Toggle("", isOn: $isOn).labelsHidden().toggleStyle(.switch)
		}
	}
}

struct SettingsPicker<Value: Hashable>: View {
	var title: String
	var options: [(label: String, value: Value)]
	@Binding var selection: Value
	@State private var searching = false

	var body: some View {
		SettingsRow {
			Text(title).font(Typography.body)
			Spacer(minLength: 12)
			if options.count > 8 {
				Button { searching = true } label: { HIcon(.search, size: 14) }
					.buttonStyle(.borderless).accessibilityLabel("Search").help("Search \(title)")
			}
			Picker(title, selection: $selection) {
				ForEach(options, id: \.value) { option in
					Text(option.label).tag(option.value)
				}
			}
			.pickerStyle(.menu)
			.labelsHidden()
		}
		.sheet(isPresented: $searching) {
			ChoiceSearch(title: title, options: options) { selection = $0; searching = false }
		}
	}
}

private struct ChoiceSearch<Value: Hashable>: View {
	var title: String
	var options: [(label: String, value: Value)]
	var choose: (Value) -> Void

	@Environment(\.dismiss) private var dismiss
	@State private var query = ""
	@FocusState private var focused: Bool

	private var matches: [(label: String, value: Value)] {
		options.filter { query.isEmpty || $0.label.localizedCaseInsensitiveContains(query) }
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 10) {
			TextField("Search \(title)", text: $query)
				.focused($focused)
				.onSubmit { if let first = matches.first { choose(first.value) } }
			List(matches, id: \.value) { item in
				Button { choose(item.value) } label: {
					Text(item.label).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
				}
				.buttonStyle(.plain)
			}
			HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
		}
		.padding().frame(width: 380, height: 340)
		.onAppear { focused = true }
	}
}

struct ModelChoiceMenu: View {
	var title: String
	var providers: [AIProviderConfig]
	var selection: AISettings.ModelChoice?
	var defaultLabel: String?
	var manage: (() -> Void)?
	var onSelect: (AISettings.ModelChoice?) -> Void

	@State private var searching = false

	private var currentLabel: String {
		guard let selection else { return defaultLabel ?? title }
		guard providers.count > 1, let provider = providers.first(where: { $0.id == selection.providerID }) else { return selection.model }
		return "\(provider.name) · \(selection.model)"
	}

	var body: some View {
		Menu {
			if let defaultLabel {
				Toggle(defaultLabel, isOn: Binding(get: { selection == nil }, set: { _ in onSelect(nil) }))
				Divider()
			}
			ForEach(providers) { provider in
				if providers.count > 1 {
					Menu(provider.name) { models(provider) }
				} else {
					models(provider)
				}
			}
			if providers.count > 1 || (providers.first?.choices.count ?? 0) > 8 {
				Divider()
				Button("Search Models…") { searching = true }
			}
			if let manage {
				Divider()
				Button("Manage Providers…", action: manage)
			}
		} label: {
			Text(currentLabel).lineLimit(1).truncationMode(.middle)
		}
		.accessibilityLabel(title)
		.accessibilityValue(currentLabel)
		.sheet(isPresented: $searching) {
			let options = providers.flatMap { provider in
				provider.choices.map { model in
					(label: providers.count > 1 ? "\(provider.name) · \(model)" : model,
					 value: AISettings.ModelChoice(providerID: provider.id, model: model))
				}
			}
			ChoiceSearch(title: "Models", options: options) { onSelect($0); searching = false }
		}
	}

	private func models(_ provider: AIProviderConfig) -> some View {
		ForEach(provider.choices, id: \.self) { model in
			Toggle(model, isOn: Binding(
				get: { selection?.providerID == provider.id && selection?.model == model },
				set: { _ in select(provider, model) }))
		}
	}

	private func select(_ provider: AIProviderConfig, _ model: String) {
		onSelect(.init(providerID: provider.id, model: model))
	}
}

/// A button as wide as the page, outside any group.
struct WideButton: View {
	var title: String
	var icon: AppIcon?
	var prominent = false
	var action: () -> Void

	var body: some View {
		Button(action: action) {
			HStack(spacing: 6) {
				if let icon { HIcon(icon, size: 14) }
				Text(title)
			}
			.frame(maxWidth: .infinity)
			.padding(.vertical, 7)
		}
		.buttonStyle(PillButtonStyle(prominent: prominent))
	}
}

// MARK: Pages

private struct GeneralSettings: View {
	@AppStorage(ReadingSettings.autoCheckUpdatesKey) private var autoCheck = true
	@AppStorage(AppAppearance.key) private var appearance = AppAppearance.system.rawValue
	@AppStorage(MessageAppearance.adaptKey) private var adaptColors = MessageAppearance.defaultAdaptation
	@AppStorage(LeftSwipeAction.key) private var leftSwipe = LeftSwipeAction.trash
	@AppStorage(ReadingSettings.quickReplyAllKey) private var quickReplyAll = false
	@AppStorage(ReadingSettings.markReadDelayKey) private var markReadDelay = 0
	@AppStorage(ReadingSettings.loadRemoteContentKey) private var loadRemote = false
	@AppStorage(ReadingSettings.showAvatarsKey) private var showAvatars = true
	@AppStorage(ReadingSettings.useGravatarKey) private var useGravatar = false
	@State private var launchAtLogin = LaunchAtLogin.isEnabled

	var body: some View {
		SettingsGroup(title: "Startup & Updates") {
			SettingsToggle(title: "Open Sentlu at login", isOn: Binding(
				get: { launchAtLogin },
				set: { launchAtLogin = $0; if !LaunchAtLogin.set($0) { launchAtLogin = LaunchAtLogin.isEnabled } }
			))
			SettingsDivider()
			SettingsToggle(
				title: "Check for updates automatically",
				detail: "New versions come from the Sentlu releases on GitHub.",
				isOn: $autoCheck)
		}
		SettingsGroup(title: "Appearance") {
			SettingsPicker(
				title: "Theme",
				options: AppAppearance.allCases.map { ($0.title, $0.rawValue) },
				selection: $appearance)
			SettingsDivider()
			SettingsToggle(
				title: "Adapt message colors in dark mode",
				detail: "Re-colors mail that has no dark styles of its own. The reader's color button overrides it per sender.",
				isOn: $adaptColors)
		}
		SettingsGroup(title: "Emails") {
			SettingsPicker(title: "Default quick reply", options: [("Reply", false), ("Reply All", true)], selection: $quickReplyAll)
			SettingsDivider()
			SettingsPicker(title: "Swipe left", options: [("Move to Trash", LeftSwipeAction.trash), ("Archive", .archive)], selection: $leftSwipe)
			SettingsDivider()
			SettingsToggle(
				title: "Show avatars in the email list",
				detail: "Show a contact picture or the sender’s initial.",
				isOn: $showAvatars)
			SettingsDivider()
			SettingsToggle(title: "Look up pictures on Gravatar", detail: "Send a hash of each email address to Gravatar to find a picture.", isOn: $useGravatar)
			SettingsDivider()
			SettingsPicker(
				title: "Mark as read",
				options: [("Immediately", 0), ("After 3 seconds", 3), ("After 10 seconds", 10), ("Never", -1)],
				selection: $markReadDelay)
			SettingsDivider()
			SettingsToggle(
				title: "Load remote content",
				detail: "Load external images, styles and fonts automatically, except in Spam.",
				isOn: $loadRemote)
		}
		.onChange(of: appearance) { _, value in (AppAppearance(rawValue: value) ?? .system).apply() }
	}
}

private struct NotificationSettingsPage: View {
	@Environment(MailStore.self) private var store
	@AppStorage(NotificationSettings.enabledKey) private var enabled = true
	@AppStorage(NotificationSettings.previewsKey) private var previews = true
	@AppStorage(NotificationSettings.soundKey) private var sound = true
	@AppStorage(NotificationSettings.badgeKey) private var badge = true

	/// On means macOS allows Mailflare's notifications and the app has not muted them itself.
	private var allowSwitch: Binding<Bool> {
		Binding(
			get: { enabled && store.notifier.isAllowed },
			set: { on in
				enabled = on
				guard on else { return }
				switch store.notifier.authorization {
				case .notDetermined: Task { await store.notifier.requestAuthorization() }
				case .denied: MailNotifier.openSystemSettings()
				default: break
				}
			})
	}

	private var allowDetail: String {
		switch store.notifier.authorization {
		case .denied: "Turned off for Sentlu in System Settings. Turn it on there, then come back."
		case .notDetermined: "Sentlu will ask macOS for permission."
		default: "Alert on new mail in any account's inbox. Turning this off stops Sentlu's alerts; macOS's own setting stays as it is."
		}
	}

	var body: some View {
			SettingsGroup(title: "Notifications", footer: "Sentlu can notify you about new mail while the app is open. To mute an account, open its page under Accounts.") {
			SettingsToggle(title: "Allow notifications", detail: allowDetail, isOn: allowSwitch)
			SettingsDivider()
			SettingsRow {
				Text("Banner style and sounds for Sentlu are also managed by macOS.")
					.font(Typography.meta).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
				Spacer(minLength: 8)
				Button("Open System Settings") { MailNotifier.openSystemSettings() }
					.buttonStyle(.pill)
			}
			SettingsDivider()
			SettingsToggle(title: "Show previews", detail: "Include the sender and subject. Off, a notification only says there is new mail.", isOn: $previews)
				.disabled(!allowSwitch.wrappedValue)
			SettingsDivider()
			SettingsToggle(title: "Play a sound", isOn: $sound)
				.disabled(!allowSwitch.wrappedValue)
			SettingsDivider()
			SettingsToggle(title: "Show unread count on the Dock icon", isOn: $badge)
		}
		.onChange(of: badge) { _, _ in store.updateBadge() }
		.task { await store.notifier.refreshAuthorization() }
		// The user may have changed it in System Settings while Mailflare was in the background.
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
			Task { await store.notifier.refreshAuthorization() }
		}
	}
}

/// The Accounts page: a menu of three tabs, Organize, Accounts and Inbox Views.
private struct AccountSettings: View {
	private enum Tab: String, CaseIterable, Identifiable {
		case accounts = "Accounts", organize = "Organize", views = "Inbox Views", tabs = "Custom Tabs"
		var id: String { rawValue }
	}

	@State private var tab: Tab = .accounts

	var body: some View {
		VStack(alignment: .leading, spacing: 22) {
			HStack(spacing: 2) {
				ForEach(Tab.allCases) { item in
					Button { tab = item } label: {
						Text(item.rawValue).font(Typography.body)
							.foregroundStyle(tab == item ? Color.primary : Color.secondary)
							.padding(.horizontal, 12).padding(.vertical, 6)
							.background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tab == item ? AppTheme.railSelection : .clear))
							.contentShape(Rectangle())
					}
					.buttonStyle(.plain)
				}
				Spacer(minLength: 0)
			}
			switch tab {
			case .organize: OrganizeTab()
			case .accounts: AccountsTab()
			case .views: InboxViewsTab()
			case .tabs: CustomTabsTab()
			}
		}
	}
}

/// Which views the sidebar lists, for the Unified section and for each account alike, and which
/// accounts Unified draws from.
private struct OrganizeTab: View {
	@Environment(MailStore.self) private var store

	var body: some View {
		VStack(alignment: .leading, spacing: 22) {
			SettingsGroup(title: "Views", footer: "Choose which views appear at the top of the sidebar. To see a hidden view, select an inbox in the account menu.") {
				ForEach(Array(UnifiedViewKind.allCases.enumerated()), id: \.element.id) { index, kind in
					if index > 0 { SettingsDivider() }
					SettingsRow {
						HIcon(kind.icon, size: 16).foregroundStyle(.secondary).frame(width: 22)
						Text(kind.title).font(Typography.body)
						Spacer(minLength: 12)
						Toggle("", isOn: Binding(get: { store.unifiedShows(kind) }, set: { store.setUnified(kind, shown: $0) }))
							.labelsHidden().toggleStyle(.switch)
					}
				}
			}
		}
	}
}

/// Tabs under Today in the sidebar: Today itself, which is fixed, and the ones made here.
private struct CustomTabsTab: View {
	@Environment(MailStore.self) private var store

	var body: some View {
		VStack(alignment: .leading, spacing: 22) {
			SettingsGroup(title: "Built in") {
				row(.today) { Text("Built in").font(Typography.meta).foregroundStyle(.tertiary) }
			}
			SettingsGroup(
				title: "Custom Tabs",
				footer: "Tabs are listed under Today and show the Inbox mail that matches their rules, with the unread count beside them. The newest 1,000 messages of each inbox are checked."
			) {
				if store.customTabs.isEmpty {
					SettingsRow { Text("No custom tabs yet").font(Typography.body).foregroundStyle(.secondary) }
				}
				ForEach(Array(store.customTabs.enumerated()), id: \.element.id) { index, tab in
					if index > 0 { SettingsDivider() }
					row(tab) {
						Button("Edit") { store.customTabEditor = tab }.buttonStyle(.pill)
						Button("Delete") { store.deleteCustomTab(tab.id) }.buttonStyle(.pill).foregroundStyle(.red)
					}
				}
			}
			WideButton(title: "New Custom Tab", icon: .add) { store.customTabEditor = CustomTab(rules: [CustomTab.Rule(kind: .from)]) }
		}
	}

	private func row<Trailing: View>(_ tab: CustomTab, @ViewBuilder trailing: () -> Trailing) -> some View {
		SettingsRow {
			HIcon(tab.appIcon, size: 16).foregroundStyle(.secondary).frame(width: 22)
			VStack(alignment: .leading, spacing: 1) {
				Text(tab.name).font(Typography.bodySemibold).lineLimit(1)
				Text(tab.summary.prefix(1).uppercased() + tab.summary.dropFirst()).font(Typography.meta).foregroundStyle(.secondary).lineLimit(2)
			}
			Spacer(minLength: 8)
			trailing()
		}
	}
}

/// Custom inboxes that combine chosen accounts and inboxes.
private struct InboxViewsTab: View {
	@Environment(MailStore.self) private var store

	var body: some View {
		VStack(alignment: .leading, spacing: 22) {
			SettingsGroup(title: MailStore.allAccountsTitle) {
				ForEach(Array(store.displayedAccounts.enumerated()), id: \.element.id) { index, account in
					let isOn = store.unifiedIncludes(account.id)
					if index > 0 { SettingsDivider() }
					SettingsRow {
						ProfileAvatar(key: AvatarCache.key(account: account.id), name: store.accountName(account), size: 28)
						VStack(alignment: .leading, spacing: 1) {
							Text(store.accountName(account)).font(Typography.body).lineLimit(1)
							Text(account.email).font(Typography.meta).foregroundStyle(.secondary).lineLimit(1)
						}
						Spacer(minLength: 12)
						Toggle("", isOn: Binding(get: { isOn }, set: { store.setUnified(account.id, included: $0) }))
							.labelsHidden().toggleStyle(.switch)
							.disabled(isOn && store.unifiedIncludedCount <= 1)
					}
				}
			}
			if store.inboxViews.isEmpty {
				SettingsGroup(title: "Custom Inboxes View", footer: "An inbox view combines the accounts and inboxes you choose into one list.") {
					SettingsRow {
						Text("No inbox views yet").font(Typography.body).foregroundStyle(.secondary)
					}
				}
			} else {
				SettingsGroup(title: "Inbox Views") {
					ForEach(Array(store.inboxViews.enumerated()), id: \.element.id) { index, view in
						if index > 0 { SettingsDivider() }
						SettingsRow {
							VStack(alignment: .leading, spacing: 1) {
								Text(view.name).font(Typography.bodySemibold).lineLimit(1)
								let inboxes = view.members.count, accounts = view.accountIDs.count
								Text("\(inboxes) inbox\(inboxes == 1 ? "" : "es") · \(accounts) account\(accounts == 1 ? "" : "s")")
									.font(Typography.meta).foregroundStyle(.secondary)
							}
							Spacer(minLength: 8)
							Button("Edit") { store.inboxViewEditor = view }.buttonStyle(.pill)
							Button("Delete") { store.deleteInboxView(view.id) }.buttonStyle(.pill).foregroundStyle(.red)
						}
					}
				}
			}
			WideButton(title: "New Inbox View", icon: .add) { store.inboxViewEditor = InboxView() }
		}
	}
}

private struct AccountsTab: View {
	@Environment(MailStore.self) private var store
	/// The account whose page is open; nil shows the list. The page slides in from the right.
	@State private var openID: String?
	/// The account waiting on the sign-out confirmation.
	@State private var signingOut: Account?

	var body: some View {
		ZStack(alignment: .top) {
			if let account = store.accountList.first(where: { $0.id == openID }) {
				AccountDetail(account: account, back: { withAnimation(.snappy(duration: 0.25)) { openID = nil } }, requestSignOut: { signingOut = account })
					.transition(.move(edge: .trailing).combined(with: .opacity))
			} else {
				list.transition(.move(edge: .leading).combined(with: .opacity))
			}
		}
		.frame(maxWidth: .infinity, alignment: .top)
		.clipped()
		.confirmationDialog(
			signingOut.map { account in
				store.lockedAccounts.contains(account.id) ? "Remove \(account.email)?" : "Sign out of \(account.email)?"
			} ?? "Sign out?",
			isPresented: Binding(get: { signingOut != nil }, set: { if !$0 { signingOut = nil } }),
			titleVisibility: .visible,
			presenting: signingOut
		) { account in
			Button(store.lockedAccounts.contains(account.id) ? "Remove Account" : "Sign Out", role: .destructive) {
				Task { await store.signOut(account) }
			}
		} message: { _ in
			Text("Its saved mail and any unsent changes are removed from this Mac. Mail on the server is not affected.")
		}
	}

	private var list: some View {
		let accounts = store.displayedAccounts
		return VStack(alignment: .leading, spacing: 22) {
			SettingsGroup(title: "Accounts") {
				if !accounts.isEmpty {
					AccountOrderList(accounts: accounts, name: store.accountName, move: { id, target, before in
						store.moveAccount(id, relativeTo: target, before: before)
					}) { account in
						AccountSettingsRow(account: account, open: { open(account) }, remove: { signingOut = account })
							.environment(store)
					}
				}
			}
			WideButton(title: "Add Account", icon: .add) { store.showAddAccount = true }
		}
	}

	private func open(_ account: Account) {
		if store.lockedAccounts.contains(account.id) {
			store.requestSignIn(for: account)
		} else {
			withAnimation(.snappy(duration: 0.25)) { openID = account.id }
		}
	}
}

private struct AccountSettingsRow: View {
	@Environment(MailStore.self) private var store
	let account: Account
	let open: () -> Void
	let remove: () -> Void

	var body: some View {
		let locked = store.lockedAccounts.contains(account.id)
		HStack(spacing: 10) {
			Button(action: open) {
				HStack(spacing: 10) {
					ProfileAvatar(key: AvatarCache.key(account: account.id), name: store.accountName(account), size: 32)
					VStack(alignment: .leading, spacing: 1) {
						Text(store.accountName(account)).font(Typography.bodySemibold).lineLimit(1)
						Text("\(MailProviders.name(for: account)) · \(account.email)")
							.font(Typography.meta).foregroundStyle(.secondary).lineLimit(1)
					}
					Spacer(minLength: 8)
				}
				.contentShape(Rectangle())
			}
			.buttonStyle(.plain)
			if locked {
				Button(store.unavailableKeychains.contains(account.id) ? "Retry Keychain" : "Sign In Again") { store.requestSignIn(for: account) }
					.buttonStyle(.pillProminent)
			}
			Button(locked ? "Remove" : "Sign Out", action: remove)
				.buttonStyle(.pill).foregroundStyle(.red)
			if !locked {
				Button(action: open) {
					HIcon(.chevronRight, size: 12).foregroundStyle(.secondary).contentShape(Rectangle())
				}
				.buttonStyle(.plain)
			}
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
		.task(id: locked) {
			guard !locked, WorkspaceAccountAvatar.supports(account) else { return }
			store.avatars.load(key: AvatarCache.key(account: account.id), account: account, mailboxID: nil, email: account.email, refresh: true)
		}
	}
}

/// One account: its picture, name and signature.
private struct AccountDetail: View {
	@Environment(MailStore.self) private var store
	var account: Account
	var back: () -> Void
	var requestSignOut: () -> Void

	@State private var name = ""
	@State private var signature = ""
	@State private var senderID = ""
	@State private var signatureMode = "inherit"
	private var senders: [AccountProfiles.Sender] { profiles.senders[account.id] ?? [] }
	private var sender: AccountProfiles.Sender? { senders.first(where: { $0.id == senderID }) ?? senders.first }
	private var editedValue: String? {
		switch signatureMode {
		case "none": return ""
		case "custom": return signature.trimmingCharacters(in: .whitespacesAndNewlines)
		default: return nil
		}
	}
	@State private var loaded = false
	@State private var saving = false
	@State private var note: String?
	@State private var pictureNote: String?

	private var profiles: AccountProfiles { store.profiles }
	private var key: String { AvatarCache.key(account: account.id) }
	private var workspacePicture: Bool { WorkspaceAccountAvatar.supports(account) }
	private var updatingPicture: Bool { store.avatars.isUpdatingWorkspacePicture(key) }
	private var canRemovePicture: Bool {
		store.avatars.images[key] != nil && (workspacePicture || store.avatars.hasLocal(key))
	}
	private var remote: AccountProfiles.Remote? { profiles.remote[account.id] }
	private var savedName: String { store.accountName(account) }
	private var workspaceManagesName: Bool { profiles.workspaceManagesName(account) }
	private var savedSignature: String { profiles.signature(account.id) }

	private var isDirty: Bool {
		(!workspaceManagesName && name.trimmingCharacters(in: .whitespacesAndNewlines) != savedName)
			|| (sender != nil ? editedValue != sender?.value : signature.trimmingCharacters(in: .whitespacesAndNewlines) != savedSignature)
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 22) {
			Button(action: back) {
				HStack(spacing: 6) {
					HIcon(.arrowLeft, size: 13)
					Text("Accounts").font(Typography.body)
				}
				.foregroundStyle(.secondary)
				.contentShape(Rectangle())
			}
			.buttonStyle(.plain)

			HStack(spacing: 16) {
				ProfileAvatar(key: key, name: workspaceManagesName || name.isEmpty ? savedName : name, size: 72)
				VStack(alignment: .leading, spacing: 8) {
					Text(account.email).font(Typography.meta).foregroundStyle(.secondary).lineLimit(1)
					HStack(spacing: 8) {
						Button("Choose Picture…", action: choosePicture).buttonStyle(.pill)
						if canRemovePicture {
							Button("Remove Picture", action: removePicture).buttonStyle(.pill)
						}
						if updatingPicture { ProgressView().controlSize(.small) }
					}
					.disabled(updatingPicture)
					if let pictureNote {
						Text(pictureNote).font(Typography.meta).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
					}
				}
				Spacer(minLength: 0)
			}

			SettingsGroup(title: "Profile", footer: workspaceManagesName ? "A Workspace administrator can change your profile name under Accounts." : nil) {
				SettingsRow {
					Text("Name").font(Typography.body)
					Spacer(minLength: 12)
					TextField("Your name", text: workspaceManagesName ? .constant(savedName) : $name)
						.textFieldStyle(.plain).multilineTextAlignment(.trailing).font(Typography.body)
						.disabled(workspaceManagesName)
				}
				SettingsDivider()
				SettingsRow {
					Text("Email").font(Typography.body)
					Spacer(minLength: 12)
					Text(account.email).font(Typography.body).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
				}
			}

			SettingsGroup(title: "Notifications", footer: "Off: no system notification for new mail in this account. Its mail still arrives and counts toward the Dock badge.") {
				SettingsToggle(title: "Notify about new mail", isOn: Binding(
					get: { store.notifier.notifies(account.id) },
					set: { store.notifier.setNotifies($0, accountID: account.id) }))
			}

			SettingsGroup(title: sender == nil ? "Signature" : "Signatures", footer: sender == nil ? signatureFooter : nil) {
				if let sender {
					SettingsPicker(
						title: "Sender",
						options: senders.map { ($0.email, $0.id) },
						selection: Binding(get: { sender.id }, set: { id in senderID = id; fillSignature() }))
						.disabled(saving)
					SettingsDivider()
					SettingsPicker(
						title: "Signature",
						options: [("Use mailbox signature", "inherit"), ("Custom signature", "custom"), ("No signature", "none")],
						selection: $signatureMode)
						.disabled(!sender.editable || saving)
					if signatureMode == "inherit" {
						let preview = PreviewText.plain(sender.inherited).trimmingCharacters(in: .whitespacesAndNewlines)
						if !preview.isEmpty {
							SettingsDivider()
							SettingsRow {
								Text(preview).font(Typography.body).foregroundStyle(.secondary)
									.textSelection(.enabled)
									.fixedSize(horizontal: false, vertical: true)
							}
						}
					}
				}
				if sender == nil || signatureMode == "custom" {
					if sender != nil { SettingsDivider() }
					TextEditor(text: $signature)
						.font(Typography.body)
						.scrollContentBackground(.hidden)
						.frame(height: 96)
						.padding(8)
						.background(AppTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
						.overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AppTheme.cardStroke, lineWidth: 1).allowsHitTesting(false))
						.accessibilityLabel("Signature text")
						.padding(.vertical, 12)
						.disabled(sender?.editable == false || saving)
				}
			}

			HStack(spacing: 8) {
				if saving { ProgressView().controlSize(.small) }
				Spacer()
				Button("Revert") { fill() }.buttonStyle(.pill).disabled(!isDirty || saving)
				Button("Save", action: save).buttonStyle(.pillProminent).disabled(!loaded || !isDirty || saving || (sender != nil && signatureMode == "custom" && editedValue == ""))
			}
			if let note {
				Text(note).font(Typography.meta).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
			}

			WideButton(title: "Sign Out", action: requestSignOut)
		}
		.task {
			fill()
			await profiles.refresh(account, force: true)
			fill()
			loaded = true
		}
	}

	private var signatureFooter: String {
		var text = profiles.hasSignature(account.id)
			? "Added to new messages, replies and forwards from this account."
			: "No signature is set, so “\(AccountProfiles.defaultSignature)” is added to new messages. Write your own to replace it."
		if remote?.editable == false { text += " Your server doesn't allow edits, so changes stay on this Mac." }
		return text
	}

	private func fillSignature() {
		if let sender {
			signatureMode = sender.value == nil ? "inherit" : sender.value == "" ? "none" : "custom"
			signature = sender.value ?? ""
		} else { signature = savedSignature }
	}

	private func fill() {
		name = savedName
		fillSignature()
		note = nil
	}

	private func save() {
		saving = true; note = nil
		let name = name, signature = signature, sender = sender, value = editedValue
		Task {
			defer { saving = false }
			if let sender, sender.value != value {
				guard await profiles.saveSignature(account, sender: sender, value: value) else {
					note = "Couldn’t save this signature to Workspace."
					return
				}
			}
			let result = sender == nil || (!workspaceManagesName && name != savedName)
				? await profiles.save(account, name: name, signature: sender == nil ? signature : savedSignature) : nil
			fill()
			note = result
		}
	}

	private func choosePicture() {
		let panel = NSOpenPanel()
		panel.allowedContentTypes = [.image]
		panel.allowsMultipleSelection = false
		panel.message = "Choose a picture for \(savedName)"
		guard panel.runModal() == .OK, let url = panel.url else { return }
		pictureNote = nil
		if workspacePicture {
			updateWorkspacePicture(url)
		} else {
			Task { if !(await store.avatars.setLocal(key: key, from: url)) { pictureNote = "Couldn’t open this picture." } }
		}
	}

	private func removePicture() {
		pictureNote = nil
		if workspacePicture {
			updateWorkspacePicture(nil)
		} else {
			store.avatars.removeLocal(key: key)
			store.loadAvatars(for: account)
		}
	}

	private func updateWorkspacePicture(_ source: URL?) {
		Task {
			do {
				try await store.avatars.updateWorkspacePicture(for: account, source: source)
			} catch AvatarCache.WorkspaceUpdateError.invalidPicture {
				pictureNote = "Couldn’t open this picture."
			} catch is CancellationError {
				return
			} catch {
				pictureNote = source == nil ? "Couldn’t remove your picture from Workspace." : "Couldn’t save your picture to Workspace."
			}
		}
	}
}

private struct AISettingsPage: View {
	@Environment(MailStore.self) private var store
	/// Model lists fetched on this page, by service address and key. They are kept while the page is
	/// open and dropped when another settings page is shown.
	@State private var modelCache: [String: [String]] = [:]
	/// The provider being added or edited, with the key typed for it.
	@State private var editing: AIProviderConfig?
	@State private var editingIsNew = false
	@State private var keyText = ""

	private var ai: AISettings { store.ai }

	var body: some View {
		if ai.isConfigured { modelsGroup }
		if ai.providers.isEmpty {
			SettingsGroup(title: "AI Providers", footer: "Add a provider to turn on the assistant. The assistant sends the mail it reads to the provider you choose.") {
				SettingsRow {
					Text("No providers yet").font(Typography.body).foregroundStyle(.secondary)
					Spacer()
				}
			}
		} else if !ai.providers.isEmpty {
			SettingsGroup(title: "AI Providers", footer: "Keys are stored in your Keychain. Switch provider and model from the assistant panel.") {
				ForEach(Array(ai.providers.enumerated()), id: \.element.id) { index, provider in
					if index > 0 { SettingsDivider() }
					SettingsRow {
						VStack(alignment: .leading, spacing: 1) {
							HStack(spacing: 6) {
								Text(provider.name).font(Typography.bodySemibold).lineLimit(1)
								if provider.id == ai.active?.id { Text("In use").font(Typography.meta).foregroundStyle(.secondary) }
							}
							Text(ai.isReady(provider) ? provider.model : "Needs setup")
								.font(Typography.meta).foregroundStyle(ai.isReady(provider) ? Color.secondary : Color.orange).lineLimit(1)
						}
						Spacer(minLength: 8)
						Button("Edit") { edit(provider, isNew: false) }.buttonStyle(.pill)
						Button("Remove") { if editing?.id == provider.id { editing = nil }; ai.remove(provider.id) }.buttonStyle(.pill)
					}
				}
			}
		}
		WideButton(title: "Add Provider", icon: .add) { edit(AIProviderConfig(preset: .openai), isNew: true) }
			.sheet(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
				ProviderEditor(config: Binding(get: { editing ?? AIProviderConfig(preset: .openai) }, set: { editing = $0 }),
							   key: $keyText, isNew: editingIsNew, cache: $modelCache) {
					if let config = editing { ai.save(config, key: keyText) }
					editing = nil
				} cancel: { editing = nil }
			}
	}

	private var modelsGroup: some View {
		let activeChoice = ai.active.map { AISettings.ModelChoice(providerID: $0.id, model: $0.model) }
		return SettingsGroup(title: "Models", footer: "AI Writer follows the assistant's model unless you pick one for it. Each custom prompt is added to that feature's instructions.") {
			SettingsRow {
				Text("AI Chat").font(Typography.body)
				Spacer(minLength: 12)
				ModelChoiceMenu(title: "AI Chat", providers: ai.readyProviders, selection: activeChoice) { choice in
					if let choice { ai.select(providerID: choice.providerID, model: choice.model) }
				}
			}
			SettingsDivider()
			promptField("Custom prompt for AI Chat, such as “Be concise and sign off with Thanks, Sam”",
						text: Binding(get: { ai.instructions }, set: { ai.instructions = $0 }))
			SettingsDivider()
			SettingsRow {
				Text("AI Writer").font(Typography.body)
				Spacer(minLength: 12)
				ModelChoiceMenu(title: "AI Writer", providers: ai.readyProviders, selection: ai.writerChoice,
								defaultLabel: "Same as AI Chat", onSelect: { ai.selectWriter($0) })
			}
			SettingsDivider()
			promptField("Custom prompt for AI Writer, such as “Friendly, short paragraphs, no jargon”",
						text: Binding(get: { ai.writerInstructions }, set: { ai.writerInstructions = $0 }))
		}
	}

	private func promptField(_ placeholder: String, text: Binding<String>) -> some View {
		TextField(placeholder, text: text, axis: .vertical)
			.textFieldStyle(.plain).font(Typography.body)
			.lineLimit(2...6)
			.padding(.vertical, 12)
			.frame(maxWidth: .infinity, alignment: .leading)
	}

	private func edit(_ config: AIProviderConfig, isNew: Bool) {
		keyText = ai.apiKey(for: config.id)
		editingIsNew = isNew
		editing = config
	}
}

/// The form for one provider: its service, address, key and model.
private struct ProviderEditor: View {
	@Environment(MailStore.self) private var store
	@Binding var config: AIProviderConfig
	@Binding var key: String
	var isNew: Bool
	@Binding var cache: [String: [String]]
	var save: () -> Void
	var cancel: () -> Void

	@State private var loading = false
	@State private var error: String?
	/// Listing failed, so the model is typed by hand.
	@State private var typeModel = false

	private var cacheKey: String { "\(config.baseURLString)|\(key.trimmingCharacters(in: .whitespaces))" }
	private var canList: Bool { config.baseURL != nil && (!config.preset.needsKey || !key.trimmingCharacters(in: .whitespaces).isEmpty) }

	private var canSave: Bool {
		config.baseURL != nil && !config.model.trimmingCharacters(in: .whitespaces).isEmpty
			&& (!config.preset.needsKey || !key.trimmingCharacters(in: .whitespaces).isEmpty)
	}

	var body: some View {
		ModalScaffold(title: isNew ? "New Provider" : "Edit Provider", width: 460) {
			VStack(alignment: .leading, spacing: 12) {
				form
				VStack(alignment: .leading) {
					if let error {
						Text(error).font(Typography.meta).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
					} else if !config.models.isEmpty {
						Text("\(config.models.count) models available.").font(Typography.meta).foregroundStyle(.secondary)
					}
				}
				.frame(maxWidth: .infinity, alignment: .leading)
			}
		} footer: {
			HStack(spacing: 8) {
				Button { Task { await loadModels() } } label: {
					if loading { ProgressView().controlSize(.small) } else { Text("Load Models") }
				}
				.buttonStyle(.pill)
				.disabled(loading || config.baseURL == nil || (config.preset.needsKey && key.trimmingCharacters(in: .whitespaces).isEmpty))
				Spacer()
				Button("Cancel", action: cancel).buttonStyle(.pill).keyboardShortcut(.cancelAction)
				Button("Save", action: save).buttonStyle(.pillProminent).disabled(!canSave)
			}
		}
	}

	private var form: some View {
		SettingsGroup(title: "Provider") {
			SettingsPicker(
				title: "Service",
				options: AIProviderPreset.allCases.map { ($0.title, $0) },
				selection: Binding(get: { config.preset }, set: { changePreset($0) })
			)
			SettingsDivider()
			SettingsRow {
				Text("Name").font(Typography.body)
				Spacer(minLength: 12)
				TextField("Name", text: $config.name)
					.textFieldStyle(.plain).multilineTextAlignment(.trailing).font(Typography.body)
			}
			if config.preset == .custom {
				SettingsDivider()
				SettingsRow {
					Text("Base URL").font(Typography.body)
					Spacer(minLength: 12)
					TextField("https://api.example.com/v1", text: $config.customBaseURL)
						.textFieldStyle(.plain).multilineTextAlignment(.trailing).font(Typography.body)
				}
			}
			if config.preset == .cloudflare {
				SettingsDivider()
				SettingsRow {
					Text("Account ID").font(Typography.body)
					Spacer(minLength: 12)
					TextField("Cloudflare account ID", text: Binding(get: { config.cloudflareAccountID ?? "" }, set: { config.cloudflareAccountID = $0 }))
						.textFieldStyle(.plain).multilineTextAlignment(.trailing).font(Typography.body)
				}
			}
			if config.preset.needsKey {
				SettingsDivider()
				SettingsRow {
					Text("API key").font(Typography.body)
					Spacer(minLength: 12)
					SecureField("Paste your key", text: $key)
						.textFieldStyle(.plain).multilineTextAlignment(.trailing).font(Typography.body)
				}
			}
			SettingsDivider()
			if typeModel || !canList {
				SettingsRow {
					Text("Model").font(Typography.body)
					Spacer(minLength: 12)
					TextField(config.preset.defaultModel.isEmpty ? "Model name" : config.preset.defaultModel, text: $config.model)
						.textFieldStyle(.plain).multilineTextAlignment(.trailing).font(Typography.body)
				}
			} else if config.models.isEmpty {
				SettingsRow {
					Text("Model").font(Typography.body)
					Spacer()
					Button(config.model.isEmpty ? "Choose Model…" : config.model) { Task { await loadIfNeeded() } }
						.disabled(loading)
				}
			} else {
				SettingsPicker(title: "Model", options: config.choices.map { ($0, $0) }, selection: $config.model)
			}
		}
	}

	private func changePreset(_ preset: AIProviderPreset) {
		let previous = config.preset
		config.preset = preset
		config.models = []
		typeModel = false
		error = nil
		if config.name == previous.title || config.name.isEmpty { config.name = preset.title }
		config.model = preset.defaultModel
	}

	/// Uses the list fetched earlier on this page, or fetches it.
	private func loadIfNeeded() async {
		guard config.models.isEmpty, !loading else { return }
		if let cached = cache[cacheKey] { config.models = cached; return }
		await loadModels()
	}

	private func loadModels() async {
		guard let baseURL = config.baseURL else { return }
		loading = true; error = nil
		defer { loading = false }
		do {
			let models = try await AIClient.listModels(baseURL: baseURL, apiKey: key.trimmingCharacters(in: .whitespaces))
			if models.isEmpty { error = "The provider returned no models."; typeModel = true; return }
			cache[cacheKey] = models
			typeModel = false
			config.models = models
			if !models.contains(config.model) { config.model = models.first(where: { $0 == config.preset.defaultModel }) ?? models[0] }
		} catch {
			self.error = error.localizedDescription
			typeModel = true
		}
	}
}

private struct LicenseSettings: View {
	@Environment(MailStore.self) private var store

	var body: some View {
		SettingsGroup(title: "Workspace branding") {
			ForEach(store.displayedAccounts.filter { !$0.serverUrl.hasPrefix("imap://") }, id: \.id) { account in
				SettingsRow {
					Text(account.email).font(Typography.body)
					Spacer(minLength: 16)
					Text(store.license.licensedAccounts.contains(account.id) ? "Custom" : "Default")
						.font(Typography.body).foregroundStyle(.secondary)
				}
			}
		}
	}
}

private struct SupportSettings: View {
	private static let issuesURL = URL(string: "https://github.com/burakereno/sentlu-macos/issues")!

	var body: some View {
		SettingsGroup(title: "Need help?", footer: "Include your macOS version, the Sentlu version (see Version) and, for a bug, the steps that cause it. Please leave out passwords, API keys and private mail.") {
			VStack(alignment: .leading, spacing: 6) {
				Text("Found a bug, or want a feature?").font(Typography.bodySemibold)
				Text("Create an issue on GitHub and describe what happened or what you would like. Every report is read there.")
					.font(Typography.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
			}
			.padding(.vertical, 12)
			SettingsDivider()
			SettingsRow {
				Text("Issues").font(Typography.body)
				Spacer(minLength: 16)
				Text("github.com/burakereno/sentlu-macos/issues").font(Typography.meta).foregroundStyle(.secondary)
					.lineLimit(1).truncationMode(.middle).textSelection(.enabled)
			}
		}
		WideButton(title: "Create a GitHub Issue", icon: .support, prominent: true) { NSWorkspace.shared.open(Self.issuesURL) }
	}
}

private struct AboutSettings: View {
	@Environment(AppUpdater.self) private var updater
	@State private var updateToken = ""

	var body: some View {
		SettingsGroup(title: "Sentlu") {
			SettingsRow {
				Text("Version").font(Typography.body)
				Spacer()
				Text(AppUpdater.currentVersion).font(Typography.body).foregroundStyle(.secondary)
			}
			SettingsDivider()
			SettingsRow {
				Text("Mail data").font(Typography.body)
				Spacer(minLength: 16)
				Text(MailStore.dataDirectoryDescription).font(Typography.meta).foregroundStyle(.secondary)
					.lineLimit(1).truncationMode(.middle).textSelection(.enabled)
			}
			if let license = Bundle.main.url(forResource: "Solar-LICENSE", withExtension: "txt") {
				SettingsDivider()
				SettingsRow {
					Text("Interface icons").font(Typography.body)
					Spacer(minLength: 16)
					Button("Solar Linear by 480 Design") { NSWorkspace.shared.open(license) }
						.buttonStyle(.link)
				}
			}
		}
		if let release = updater.available {
			switch updater.phase {
			case .idle:
				WideButton(title: "Update to \(release.version) and Restart", prominent: true) { Task { await updater.install() } }
			case .downloading, .installing:
				HStack(spacing: 8) {
					ProgressView().controlSize(.small)
					Text(updater.phase == .downloading ? "Downloading \(release.version)…" : "Installing…").font(Typography.body)
				}
				.frame(maxWidth: .infinity).padding(.vertical, 7)
			case .failed(let message):
				Text(message).font(Typography.meta).foregroundStyle(.orange)
				WideButton(title: "Try Again") { Task { await updater.install() } }
			}
		} else {
			WideButton(title: "Check for Updates") { Task { await updater.check() } }
		}
		DisclosureGroup("Private release access") {
			SettingsGroup(title: "GitHub token", footer: "For private releases, use a fine-grained token with read-only Contents access to \(AppUpdater.repository).") {
				SettingsRow {
					SecureField("Access token", text: $updateToken)
					Button("Save") {
						updater.setAccessToken(updateToken)
						updateToken = ""
					}.disabled(updateToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
					Button("Remove") { updater.setAccessToken(""); updateToken = "" }
				}
			}
			if let message = updater.accessMessage { Text(message).font(Typography.meta) }
		}
	}
}
