import Foundation
import Observation
import AppKit
import SwiftUI
import MailflareCore

/// Hands core events back to the main actor.
private final class CoreEvents: CoreListener {
	nonisolated(unsafe) weak var store: MailStore?
	func onEvent(event: CoreEvent) {
		Task { @MainActor [weak store] in store?.handle(event) }
	}
}

@MainActor
@Observable
final class MailStore {
	enum Phase { case signedOut, connecting, ready }

	/// Starts as `.connecting` until `restore()` knows whether an account exists, so neither the
	/// main window nor the sign-in window flashes up first.
	var phase: Phase = .connecting
	var accountList: [Account] = []
	private(set) var lockedAccounts: Set<String> = []
	private(set) var unavailableKeychains: Set<String> = []
	@ObservationIgnored private var lastKeychainFailure: ContinuousClock.Instant?
	var reauthenticationAccount: Account?
	var availableAccounts: [Account] { accountList.filter { !lockedAccounts.contains($0.id) } }

	func requestSignIn(for account: Account) {
		if unavailableKeychains.contains(account.id) {
			retryKeychainAccess()
			return
		}
		reauthenticationAccount = account
		banner = nil
		showAddAccount = phase == .ready
	}

	func reauthenticationConfiguration(for account: Account) -> MailServerConfig? {
		try? core?.storedImapConfiguration(accountId: account.id)
	}
	private static let accountOrderKey = "accountDisplayOrder"
	private var accountDisplayOrder = UserDefaults.standard.stringArray(forKey: MailStore.accountOrderKey) ?? [] {
		didSet { UserDefaults.standard.set(accountDisplayOrder, forKey: Self.accountOrderKey) }
	}
	var displayedAccounts: [Account] { inAccountDisplayOrder(accountList, by: \.id) }

	/// Keep the order used for sending and account restoration independent of the lists on screen.
	func inAccountDisplayOrder<Item>(_ items: [Item], by accountID: KeyPath<Item, String>) -> [Item] {
		guard !accountDisplayOrder.isEmpty else { return items }
		let rank = Dictionary(accountDisplayOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
		return items.sorted { (rank[$0[keyPath: accountID]] ?? Int.max) < (rank[$1[keyPath: accountID]] ?? Int.max) }
	}

	@discardableResult
	func moveAccount(_ id: String, relativeTo target: String, before: Bool) -> Bool {
		guard id != target else { return false }
		let current = displayedAccounts.map(\.id)
		guard current.contains(id) else { return false }
		var order = current.filter { $0 != id }
		guard let destination = order.firstIndex(of: target) else { return false }
		order.insert(id, at: before ? destination : destination + 1)
		guard order != current else { return false }
		accountDisplayOrder = order
		return true
	}

	/// Set while the sign-in popup is up over the main window (adding another account).
	var showAddAccount = false
	/// The Settings page in view; nil shows the mailbox. Settings replace the list and reader.
	var settingsPage: SettingsPage?
	@ObservationIgnored weak var mailUndoManager: UndoManager?
	@ObservationIgnored private var selectionRecovery: (anchor: String, candidates: [String])?
	@ObservationIgnored private var markReadTask: Task<Void, Never>?
	let notifier = MailNotifier()
	@ObservationIgnored var presentMailWindow: () -> Void = {}
	var backgroundNotificationLaunch = false
	@ObservationIgnored private var restoreTask: Task<Void, Never>?
	private var notificationSelection: MessageSummary?
	/// Accounts with a background (quick) sync in flight: they refresh the list without the loader.
	@ObservationIgnored private var quietSyncs: Set<String> = []
	var banner: String?
	/// A short confirmation shown at the top right (sent, saved); it clears itself.
	var toast: Toast?
	@ObservationIgnored private var toastTask: Task<Void, Never>?
	var isSyncing = false
	/// Shown quietly in the sidebar when the server can't be reached; saved mail stays usable.
	var connectionNote: String?

	@ObservationIgnored private var core: MailCore?
	@ObservationIgnored var draggedMessages: MailMessageDrag?
	@ObservationIgnored private var attachmentLoads: [ReceivedFile.Key: Task<URL, Error>] = [:]
	@ObservationIgnored private let credentials: any CredentialStore
	@ObservationIgnored private let events = CoreEvents()
	var account: Account?
	var mailboxes: [Mailbox] = []
	var identities: [Identity] = []
	var flaggedCount = 0
	var inboxUnread = 0
	/// The address mailbox the sidebar is scoped to; nil means all inboxes.
	var scopeID: String? = UserDefaults.standard.string(forKey: "scopeInbox")
	var brandName = "Sentlu"
	/// A licensed server's branding follows the app across accounts; otherwise the account's own.
	var displayBrandName: String {
		let name = license.brandName ?? brandName
		return name == "Mailflare" ? "Sentlu" : name
	}
	let license = LicenseManager()
	let ai = AISettings()
	/// Remote MCP servers the assistant can use, with their secrets in the Keychain.
	let mcp = MCPStore()
	let chat = AIChatModel()
	/// Whether the panel is showing: open, and a provider is set up to answer.
	var chatVisible: Bool { chatOpen && ai.isConfigured }
	/// Whether the assistant panel is open.
	var chatOpen = UserDefaults.standard.bool(forKey: "chatOpen") {
		didSet { UserDefaults.standard.set(chatOpen, forKey: "chatOpen") }
	}
	/// Whether the assistant fills the window, pushing the mail columns aside. Not remembered: the app
	/// always starts with the assistant at its usual size.
	var chatExpanded = false
	/// The assistant is showing and expanded.
	var chatFillsWindow: Bool { chatVisible && chatExpanded }
	var mailCore: MailCore? { core }
	var currentAccountID: String { accountID }
	/// The raw id of the email in the reader, for the assistant's context.
	var openEmailIDForAI: String? { selectedID.map { owner(of: $0).message } }
	/// After the assistant changed mail: refresh what is on screen.
	func aiDidChangeMail() { invalidateCaches(); reload(); refreshMailboxes() }
	let profiles: AccountProfiles
	/// Names and descriptions given to senders and recipients, kept on this Mac.
	let contacts = ContactProfiles()
	/// The rewrite prompts offered in the reply box: built in, and the user's own.
	let aiPrompts = AIPromptLibrary()
	@ObservationIgnored private let messageBrands = MessageBrandCache()
	@ObservationIgnored private lazy var gmailSenderBrands = GmailSenderBrands { [weak self] key in
		await self?.loadGmailBrand(key)
	}
	@ObservationIgnored private(set) var avatars = AvatarCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent("sentlu-avatars", isDirectory: true))

	var sidebar: SidebarItem = .allInboxes
	var messages: [MessageSummary] = []
	var total = 0
	var selectedID: String?
	/// Several messages picked at once with Shift or Command; empty when one message (or none) is.
	/// `selectedID` stays the anchor a Shift click extends from.
	var multiSelection: Set<String> = []
	var detail: MessageDetail?
	var searchText = ""
	/// Whether the open message's colors are re-made for the dark window (see `MessageAppearance`);
	/// the toolbar's colors button flips it for that sender.
	var adaptColors = MessageAppearance.adaptByDefault
	var unreadOnly = false
	var compose: ComposeDraft? {
		didSet {
			if oldValue?.id != compose?.id {
				failedComposerID = nil
				updateComposeWindow(compose)
			}
		}
	}
	@ObservationIgnored var updateComposeWindow: (ComposeDraft?) -> Void = { _ in }
	@ObservationIgnored var focusComposeWindow: () -> Void = {}
	private var heldDrafts: [ComposeDraft] = []
	private(set) var composerWrite: Task<Bool, Never>?
	private(set) var failedComposerID: UUID?
	/// The image open in the full-window editor.
	var imageEditor: ImageEditSession?

	/// Inbox views: named sets of inboxes, across accounts, listed together. Saved on this Mac.
	var inboxViews: [InboxView] = MailStore.loadInboxViews()
	/// Custom tabs, listed under Today. Saved on this Mac. Today itself is `CustomTab.today`, not stored.
	var customTabs: [CustomTab] = MailStore.loadCustomTabs()
	/// The tab open in the create/edit popup.
	var customTabEditor: CustomTab?
	private var tabCounts: [String: Int] = [:]
	@ObservationIgnored private var countJobs: [String: Task<Void, Never>] = [:]
	@ObservationIgnored private var filterTask: Task<Void, Never>?
	@ObservationIgnored private var filterKey: String?
	private(set) var filtering = false
	/// Goes up each time the local mail changes. The sidebar's counts read it, so every one of them is
	/// worked out again then, whatever else they happen to read: a count with the default scope reads
	/// nothing else that changes when a message is read.
	private(set) var mailRevision = 0
	/// The view whose inboxes are listed; nil lists the account in view as usual. Kept across
	/// launches, so the app reopens on the Unified Inbox (or the view) it was closed on.
	var activeViewID: String? {
		didSet { if activeViewID != oldValue { UserDefaults.standard.set(activeViewID, forKey: Self.activeViewKey) } }
	}
	private static let activeViewKey = "activeViewID"
	private static let lastAccountKey = "lastAccountID"
	/// The view that was open when the app last quit, until the first account is opened.
	@ObservationIgnored private var launchViewID: String? = UserDefaults.standard.string(forKey: MailStore.activeViewKey)
	/// The view open in the create/edit popup.
	var inboxViewEditor: InboxView?
	/// The folder popup in view: a new folder, or a rename or delete of one.
	var folderRequest: FolderRequest?
	@ObservationIgnored private var folderSupportCache: [String: FolderSupport] = [:]
	var activeView: InboxView? {
		guard let id = activeViewID else { return nil }
		if id == Self.allAccountsID { return allAccountsView }
		guard var view = inboxViews.first(where: { $0.id == id }) else { return nil }
		view.members.removeAll { lockedAccounts.contains($0.accountID) }
		return view
	}

	/// A sidebar group's inbox kept apart from the dropdown's scope: the list narrows to it while the
	/// dropdown keeps showing what it chose.
	struct SidebarFocus: Equatable {
		var accountID: String
		var inboxID: String?
	}
	var focus: SidebarFocus?

	/// One entry of the sidebar's Accounts section: an account, or one inbox of an account with several.
	struct SidebarGroup: Identifiable {
		var id: String
		var title: String
		var help: String
		var avatarKey: String
		var account: Account
		var inbox: Mailbox?
		var focus: SidebarFocus { SidebarFocus(accountID: account.id, inboxID: inbox?.id) }
	}

	/// The groups of the inboxes in view, one level deep: "Account" or "Account / Inbox".
	var sidebarGroups: [SidebarGroup] {
		func groups(of account: Account, wanted: Set<String>?) -> [SidebarGroup] {
			let addresses = inboxAddresses(of: account.id)
			guard addresses.count > 1 else {
				return [SidebarGroup(id: account.id, title: accountName(account), help: account.email,
									 avatarKey: AvatarCache.key(account: account.id), account: account, inbox: nil)]
			}
			return addresses.filter { wanted?.contains($0.id) ?? true }.map { inbox in
				SidebarGroup(id: account.id + ":" + inbox.id, title: activeView == nil ? label(inbox) : "\(switcherName(account)) / \(label(inbox))", help: inbox.inboxEmail,
							 avatarKey: AvatarCache.key(account: account.id, mailbox: inbox.id), account: account, inbox: inbox)
			}
		}
		if let view = activeView {
			let accounts = inAccountDisplayOrder(view.accountIDs, by: \.self)
			return accounts.compactMap { id in accountList.first { $0.id == id } }.flatMap { account -> [SidebarGroup] in
				let members = view.members.filter { $0.accountID == account.id }
				return groups(of: account, wanted: members.contains { $0.inboxID == nil } ? nil : Set(members.compactMap(\.inboxID)))
			}
		}
		return account.map { groups(of: $0, wanted: nil) } ?? []
	}

	/// The inbox a sidebar group narrows to inside the current account (no view in play).
	var focusInbox: Mailbox? {
		guard activeViewID == nil, let focus, focus.accountID == account?.id, let id = focus.inboxID else { return nil }
		return inboxAddresses.first { $0.id == id }
	}
	/// The chosen inbox, else the one a group narrowed to.
	var scopeInbox: Mailbox? { currentInbox ?? focusInbox }

	/// The view as it is loaded: narrowed to the focused group when there is one.
	var loadView: InboxView? {
		guard var view = activeView else { return nil }
		if let focus { view.members = [.init(accountID: focus.accountID, inboxID: focus.inboxID)] }
		return view
	}

	/// Opens `item` over everything in the dropdown's scope.
	func openTopItem(_ item: SidebarItem) {
		focus = nil
		settingsPage = nil
		go(to: item)
	}

	/// Opens `item` in one sidebar group, leaving the dropdown as it is.
	func openGroupItem(_ item: SidebarItem, in group: SidebarGroup) {
		focus = group.focus
		settingsPage = nil
		go(to: item)
	}

	private func go(to item: SidebarItem) {
		sidebar = item
		searchText = ""
		selectedID = nil; detail = nil
		pageLimit = pageSize
		// At once, so the old list never shows under the new title; `sidebarChanged` then reads the cache.
		reload()
	}

	/// Whether the single-inbox sidebar is in play: one inbox, not several combined.
	var isSingleScope: Bool { !showsAllInboxes }

	/// The folders and labels of the one inbox in view.
	var scopeFolders: [Mailbox] {
		if let inbox = currentInbox { return children(of: inbox).filter { $0.role == nil } }
		if inboxAddresses.isEmpty { return plainFolders }
		if inboxAddresses.count == 1 { return children(of: inboxAddresses[0]).filter { $0.role == nil } }
		return []
	}

	/// The built-in view across the accounts included in Settings.
	static let allAccountsID = "all-accounts"
	static let allAccountsTitle = "All Accounts"
	var allAccountsView: InboxView {
		let available = availableAccounts
		let included = available.filter { unifiedIncludes($0.id) }
		let name = included.count == available.count ? Self.allAccountsTitle : "Selected Accounts"
		return InboxView(id: Self.allAccountsID, name: name, members: included.map { .init(accountID: $0.id, inboxID: nil) })
	}

	// MARK: Unified settings

	var unifiedExcluded: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "unifiedExcludedAccounts") ?? [])

	var unifiedHidden: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "unifiedHiddenViews") ?? [])
	func unifiedShows(_ kind: UnifiedViewKind) -> Bool { !unifiedHidden.contains(kind.rawValue) }
	func setUnified(_ kind: UnifiedViewKind, shown: Bool) {
		if shown { unifiedHidden.remove(kind.rawValue) } else { unifiedHidden.insert(kind.rawValue) }
		UserDefaults.standard.set(Array(unifiedHidden), forKey: "unifiedHiddenViews")
	}

	/// The Organize setting a sidebar key belongs to; custom folders have none.
	static func viewKind(forKey key: String) -> UnifiedViewKind? {
		switch key {
		case "inbox": .inbox
		case "flagged": .starred
		case "drafts": .drafts
		case "sent": .sent
		case "junk": .spam
		case "trash": .trash
		case "archive": .archive
		default: nil
		}
	}

	/// Whether Organize lists the sidebar key at the top level; the rest live in the account's More.
	func isListed(_ key: String) -> Bool { Self.viewKind(forKey: key).map(unifiedShows) ?? true }

	func unifiedIncludes(_ accountID: String) -> Bool { !unifiedExcluded.contains(accountID) }
	var unifiedIncludedCount: Int { accountList.filter { unifiedIncludes($0.id) }.count }


	func setUnified(_ accountID: String, included: Bool) {
		if included { unifiedExcluded.remove(accountID) } else { unifiedExcluded.insert(accountID) }
		UserDefaults.standard.set(Array(unifiedExcluded), forKey: "unifiedExcludedAccounts")
		if isAllAccounts { pageLimit = pageSize; reload() }
	}
	var isAllAccounts: Bool { activeViewID == Self.allAccountsID }

	var vips: Set<String> = []
	var reminders: [String: Date] = [:]
	private var draftShelf: DraftShelf?
	@ObservationIgnored private var removingAccounts: Set<String> = []

	private func loadPersonalSettings(_ id: String) {
		let defaults = UserDefaults.standard
		// The old global settings have an unambiguous owner only for a single saved account,
		// or for the last selected account recorded by older versions.
		let ownerKey = "legacyPersonalSettingsOwner"
		let legacyOwner = defaults.string(forKey: ownerKey) ?? defaults.string(forKey: Self.lastAccountKey) ?? (accountList.count == 1 ? id : "")
		defaults.set(legacyOwner, forKey: ownerKey)
		for key in ["vips", "reminders"] where legacyOwner == id {
			if let value = defaults.object(forKey: key), defaults.object(forKey: "\(key).\(id)") == nil {
				defaults.set(value, forKey: "\(key).\(id)")
				defaults.removeObject(forKey: key)
			}
		}
		vips = Set(defaults.stringArray(forKey: "vips.\(id)") ?? [])
		reminders = (defaults.dictionary(forKey: "reminders.\(id)") as? [String: Double])?.mapValues { Date(timeIntervalSince1970: $0) } ?? [:]
	}

	@ObservationIgnored private var detailTask: Task<Void, Never>?
	@ObservationIgnored private var bodyPrefetch: (key: String, task: Task<MessageDetail?, Never>)?
	@ObservationIgnored private var bodyLoads: [String: Task<MessageDetail, Error>] = [:]
	@ObservationIgnored private var recentBodyPrefetches: [String: ContinuousClock.Instant] = [:]
	@ObservationIgnored private var pollTask: Task<Void, Never>?
	@ObservationIgnored private lazy var realtime = MailRealtime(
		secret: { [weak self] in self?.credentials.load(accountId: $0) },
		listenToGmail: { [weak self] id, event in
			guard let core = self?.core else { return 300 }
			return try await GmailInboxListener.listen(core, accountID: id, event: event)
		},
		availabilityChanged: { [weak self] in self?.gmailSenderBrands.setOnline($0) },
		eventReceived: { [weak self] id, event in
			guard let self else { return }
			switch event {
			case .opened:
				self.retryDate.removeValue(forKey: id)
				self.requestLiveSync(id)
			case .changed: self.requestLiveSync(id)
			case .authorizationRejected:
				self.retryDate.removeValue(forKey: id)
				self.requestLiveSync(id)
			case .closed: break
			}
		}
	)
	@ObservationIgnored private var liveTimers: [String: Task<Void, Never>] = [:]
	@ObservationIgnored private var trailingLiveSync: Set<String> = []
	@ObservationIgnored private var safetyCheck: [String: Date] = [:]
	@ObservationIgnored private var retryDate: [String: Date] = [:]
	@ObservationIgnored private var olderTask: Task<Void, Never>?
	@ObservationIgnored private var pageLimit = 50
	private let pageSize = 50

	init(credentials: any CredentialStore = KeychainCredentialStore()) {
		self.profiles = AccountProfiles(credentials: credentials)
		self.credentials = credentials
		events.store = self
		notifier.handle = { [weak self] action in await self?.handleNotification(action) }
		do {
			let base = LocalProfile.directory
			draftShelf = DraftShelf(directory: base.appendingPathComponent("minimized-drafts", isDirectory: true))
			avatars = AvatarCache(directory: base.appendingPathComponent("avatars", isDirectory: true))
			quickReplies = QuickReplies(file: base.appendingPathComponent("quick-replies.json"))
			let core = try MailCore(dataDir: base.path, credentials: credentials)
			core.setListener(listener: events)
			self.core = core
		} catch {
			banner = "Could not open the mail database (\(Self.dataDirectoryDescription)): \(describe(error))"
		}
	}

	private var accountID: String { account?.id ?? "" }

	static var dataDirectoryDescription: String {
		LocalProfile.directory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
	}

	// MARK: Sign-in

	func restore() async {
		if let restoreTask { await restoreTask.value; return }
		guard phase == .connecting else { return }
		let task = Task { await self.restoreAccounts() }
		restoreTask = task
		await task.value
		restoreTask = nil
	}

	private func restoreAccounts() async {
		guard let core else { phase = .signedOut; return }
		accountList = (try? core.accounts()) ?? []
		for account in accountList {
			checkCredential(account.id, core: core)
		}
		notifier.clearNotifications(accounts: lockedAccounts)
		#if DEBUG
		// Debug builds only: sign in from launch variables so screenshots need no typing.
		let env = ProcessInfo.processInfo.environment
		if let key = env["SENTLU_DEV_KEY"], let email = env["SENTLU_DEV_EMAIL"] {
			phase = .connecting
			do { finishSignIn(try await core.signIn(email: email, appPassword: key, serverUrl: env["SENTLU_DEV_SERVER"])) }
			catch { phase = .signedOut; banner = describe(error) }
			return
		}
		#endif
		restoreAvailableAccount()
	}

	private func checkCredential(_ id: String, core: MailCore) {
		do {
			let available = try core.checkSavedCredential(accountId: id)
			unavailableKeychains.remove(id)
			if available { lockedAccounts.remove(id) }
			else { lockedAccounts.insert(id) }
		} catch {
			lastKeychainFailure = .now
			unavailableKeychains.insert(id)
			lockedAccounts.insert(id)
		}
	}

	private func restoreAvailableAccount() {
		let lastID = UserDefaults.standard.string(forKey: Self.lastAccountKey)
		if let next = availableAccounts.first(where: { $0.id == lastID }) ?? availableAccounts.first {
			activate(next)
		} else {
			phase = .signedOut
			reauthenticationAccount = accountList.first { !unavailableKeychains.contains($0.id) }
		}
	}

	func retryKeychainAccess(onActivation: Bool = false) {
		guard !unavailableKeychains.isEmpty, let core else { return }
		// Dismissing a Keychain prompt itself reactivates Sentlu.
		if onActivation, let lastKeychainFailure, lastKeychainFailure.duration(to: .now) < .seconds(5) { return }
		let pending = unavailableKeychains
		for id in pending { checkCredential(id, core: core) }
		let recovered = pending.subtracting(lockedAccounts)
		if phase == .signedOut {
			restoreAvailableAccount()
		} else if phase == .ready, !recovered.isEmpty {
			for id in recovered {
				checkNewMail(accountID: id)
				refreshOutbox(account: id)
				requestLiveSync(id)
			}
			configureRealtime()
			reload()
		}
	}

	/// Tries the account password first (device key + MFA), then falls back to an app password.
	func signIn(server: String, email: String, password: String, deviceName: String) async throws -> SignInOutcome {
		guard let core else { throw CoreError.Storage(message: "The mail database is not available.") }
		let url = MailOrigin.server(server)?.absoluteString
		if !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && url == nil {
			throw CoreError.InvalidInput(message: "Enter an HTTPS address for your mail server.")
		}
		do {
			switch try await core.signInWithPassword(email: email, password: password, serverUrl: url, deviceName: deviceName) {
			case .signedIn(let account):
				finishSignIn(account)
				return .signedIn
			case .mfaRequired(let challenge, let serverURL):
				return .needsCode(challenge: challenge, serverURL: serverURL)
			}
		} catch let error as CoreError {
			switch error {
			case .Network:
				// Say which address was tried: with no server given, the core guesses from the email's domain.
				if url == nil {
					let domain = email.split(separator: "@").last.map(String.init) ?? "your email's domain"
					throw CoreError.Network(message: "Could not reach a JMAP server at \(domain). Enter your server address (for example mail.\(domain)).")
				}
				throw CoreError.Network(message: "Could not connect to \(server.trimmingCharacters(in: .whitespaces)). Check the address and your connection.")
			case .Auth, .Discovery:
				do {
					finishSignIn(try await core.signIn(email: email, appPassword: password, serverUrl: url))
					return .signedIn
				} catch let second as CoreError {
					if case .Auth = second { throw CoreError.Auth(message: "Invalid credentials. Use your account password or an app password.") }
					throw second
				}
			default: throw error
			}
		}
	}

	/// IMAP accounts: the core checks the login on the incoming and outgoing servers, then stores it.
	func signInIMAP(email: String, password: String, config: MailServerConfig) async throws {
		guard let core else { throw CoreError.Storage(message: "The mail database is not available.") }
		finishSignIn(try await core.signInImap(email: email.trimmingCharacters(in: .whitespaces), password: password, config: config))
	}

	/// Browser sign-in (OAuth2 + PKCE). Returns false when the person closed the sign-in window.
	@discardableResult
	func signInOAuth(email: String, client: OAuthClient, config: MailServerConfig) async throws -> Bool {
		guard let core else { throw CoreError.Storage(message: "The mail database is not available.") }
		let email = email.trimmingCharacters(in: .whitespaces)
		let authorization = try oauthAuthorization(client: client, email: email)
		guard let url = URL(string: authorization.url) else { return false }
		let callback: URL
		do {
			callback = try await WebAuthenticator().authenticate(url: url, redirectURI: client.redirectUri)
		} catch is WebAuthenticator.Cancelled {
			return false
		}
		finishSignIn(try await core.signInOauth(
			email: email, client: client, authorization: authorization, redirectUrl: callback.absoluteString, config: config))
		return true
	}

	func completeMFA(email: String, challenge: String, code: String, serverURL: String, deviceName: String) async throws {
		guard let core else { return }
		finishSignIn(try await core.completeMfa(email: email, challengeToken: challenge, code: code, serverUrl: serverURL, deviceName: deviceName))
	}

	private func finishSignIn(_ signedIn: Account) {
		messageBrands.forget(account: signedIn.id)
		gmailSenderBrands.forget(account: signedIn.id)
		unavailableKeychains.remove(signedIn.id)
		let wasLocked = lockedAccounts.remove(signedIn.id) != nil
		pollBackoff.removeValue(forKey: signedIn.id)
		retryDate.removeValue(forKey: signedIn.id)
		reauthenticationAccount = nil
		if wasLocked, phase == .ready, let core, account?.id != signedIn.id {
			let saved = (try? core.accounts()) ?? accountList
			accountList = saved
			showAddAccount = false
			mailboxCache.removeValue(forKey: signedIn.id)
			identityCache.removeValue(forKey: signedIn.id)
			checkNewMail(accountID: signedIn.id)
			refreshOutbox(account: signedIn.id)
			if signedIn.serverUrl.hasPrefix("imap://"), (try? core.hasReplayableActions(accountId: signedIn.id)) == true {
				core.flushActions(accountId: signedIn.id)
			}
			configureRealtime()
			reload()
			requestLiveSync(signedIn.id)
		} else {
			activate(signedIn)
		}
	}

	// MARK: Folders and labels

	struct FolderRequest: Identifiable {
		enum Kind {
			case create(parentID: String?)
			case rename(Mailbox)
			case delete(Mailbox)
		}
		let id = UUID()
		var accountID: String
		var kind: Kind
	}

	/// What the account allows for folders (and whether to call them labels), nil when the core can't say.
	func folderSupport(accountID: String) -> FolderSupport? {
		if let cached = folderSupportCache[accountID] { return cached }
		guard let found = try? core?.folderSupport(accountId: accountID) else { return nil }
		folderSupportCache[accountID] = found
		return found
	}

	func canCreateFolders(accountID: String) -> Bool { folderSupport(accountID: accountID)?.canCreate ?? false }

	// Folder changes show in the sidebar at once and go to the server in the background (the core
	// waits for the server and a sync before it returns). Until then they are laid over the stored
	// mailboxes; a failure takes them back out and says why.

	/// Folders being created, by placeholder id, with the account they are in.
	@ObservationIgnored private var pendingFolders: [String: (account: String, box: Mailbox)] = [:]
	/// New names of folders being renamed, by `folderKey`.
	@ObservationIgnored private var pendingRenames: [String: String] = [:]
	/// Folders being deleted, by `folderKey`.
	@ObservationIgnored private var pendingDeletes: Set<String> = []

	private static let pendingPrefix = "pending:"
	private static func folderKey(_ accountID: String, _ id: String) -> String { accountID + "\n" + id }
	/// A folder shown before the server has it; it can't be renamed or deleted yet.
	static func isPending(_ box: Mailbox) -> Bool { box.id.hasPrefix(pendingPrefix) }

	/// The stored mailboxes of an account with the folder changes still on their way laid over them.
	private func overlayingFolderChanges(_ list: [Mailbox], accountID: String) -> [Mailbox] {
		guard !pendingFolders.isEmpty || !pendingRenames.isEmpty || !pendingDeletes.isEmpty else { return list }
		var result = list.compactMap { box -> Mailbox? in
			let key = Self.folderKey(accountID, box.id)
			if pendingDeletes.contains(key) { return nil }
			guard let name = pendingRenames[key] else { return box }
			var renamed = box
			// Nested folders can be named by their path; only the last part is renamed.
			var parts = box.name.components(separatedBy: " / ")
			parts[parts.count - 1] = name
			renamed.name = parts.joined(separator: " / ")
			return renamed
		}
		for (account, box) in pendingFolders.values where account == accountID {
			// The sync that ends the create can store the real folder a moment before the call returns.
			let arrived = result.contains { $0.parentId == box.parentId && $0.name.localizedCaseInsensitiveCompare(box.name) == .orderedSame }
			if !arrived { result.append(box) }
		}
		return result
	}

	private func folderFailed(_ verb: String, _ name: String, accountID: String, error: Error) {
		let noun = folderSupport(accountID: accountID)?.noun ?? "folder"
		banner = "Couldn’t \(verb) the \(noun) “\(name)”: \(describe(error))"
	}

	func createFolder(accountID: String, parentID: String?, name: String) {
		guard let core else { return }
		let name = name.trimmingCharacters(in: .whitespaces)
		let placeholder = Mailbox(id: Self.pendingPrefix + UUID().uuidString, accountId: accountID, name: name, parentId: parentID,
								  role: nil, sortOrder: .max, totalEmails: 0, unreadEmails: 0)
		pendingFolders[placeholder.id] = (accountID, placeholder)
		folderChanged(accountID: accountID)
		Task {
			do {
				try await core.createFolder(accountId: accountID, parentId: parentID, name: name)
			} catch {
				folderFailed("create", name, accountID: accountID, error: error)
			}
			pendingFolders[placeholder.id] = nil
			folderChanged(accountID: accountID)
			// Opened while it was on its way: open the folder the server made.
			if isOpen(placeholder) {
				if let real = mailboxes(of: accountID).first(where: { $0.parentId == parentID && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
					sidebar = .mailbox(activeViewID == nil ? real.id : ViewMessageID.make(account: accountID, message: real.id))
				} else {
					focus = nil; sidebar = .allInboxes
				}
			}
		}
	}

	func renameFolder(accountID: String, mailbox: Mailbox, name: String) {
		guard let core, !Self.isPending(mailbox) else { return }
		let name = name.trimmingCharacters(in: .whitespaces)
		let key = Self.folderKey(accountID, mailbox.id)
		let before = Set(mailboxes(of: accountID).map(\.id))
		pendingRenames[key] = name
		folderChanged(accountID: accountID)
		Task {
			var failure: Error?
			do { try await core.renameFolder(accountId: accountID, mailboxId: mailbox.id, name: name) } catch { failure = error }
			pendingRenames[key] = nil
			folderChanged(accountID: accountID)
			if let failure { folderFailed("rename", mailbox.name, accountID: accountID, error: failure); return }
			// Over IMAP a folder's id is its path, so a renamed folder is a new id: keep it open.
			if isOpen(mailbox), let moved = mailboxes(of: accountID).filter({ !before.contains($0.id) && $0.parentId == mailbox.parentId }).first {
				sidebar = .mailbox(moved.id)
			}
		}
	}

	func deleteFolder(accountID: String, mailbox: Mailbox) {
		guard let core, !Self.isPending(mailbox) else { return }
		let key = Self.folderKey(accountID, mailbox.id)
		pendingDeletes.insert(key)
		if isOpen(mailbox) { focus = nil; sidebar = .allInboxes; reload() }
		folderChanged(accountID: accountID)
		Task {
			do {
				try await core.deleteFolder(accountId: accountID, mailboxId: mailbox.id)
			} catch {
				folderFailed("delete", mailbox.name, accountID: accountID, error: error)
			}
			pendingDeletes.remove(key)
			folderChanged(accountID: accountID)
		}
	}

	private func isOpen(_ mailbox: Mailbox) -> Bool {
		guard case let .mailbox(id) = sidebar else { return false }
		return id == mailbox.id || id.hasSuffix(mailbox.id)
	}

	private func folderChanged(accountID: String) {
		invalidateCaches()
		if accountID == account?.id { refreshMailboxes() }
	}

	private func activate(_ account: Account) {
		guard !lockedAccounts.contains(account.id) else { requestSignIn(for: account); return }
		if let previous = self.account, previous.id != account.id {
			reloadScratch(keepComposer: true)
		}
		self.account = account
		accountList = (try? core?.accounts()) ?? [account]
		showAddAccount = false
		activeViewID = nil
		focus = nil
		loadPersonalSettings(account.id)
		do { try draftShelf?.load(account.id) } catch { banner = "Could not open saved drafts: \(error.localizedDescription)" }
		UserDefaults.standard.set(account.id, forKey: Self.lastAccountKey)
		// Opening the app again returns to the view it was closed on, if that view still exists.
		if let saved = launchViewID {
			launchViewID = nil
			let exists = saved == Self.allAccountsID ? !allAccountsView.members.isEmpty : inboxViews.contains { $0.id == saved }
			if exists { activeViewID = saved }
		}
		connectionNote = nil
		phase = .ready
		sidebar = .allInboxes
		selectedID = nil; detail = nil
		refreshMailboxes()
		reload()
		// Record what each inbox holds now, so only mail arriving after this is announced.
		for a in availableAccounts { checkNewMail(accountID: a.id); refreshOutbox(account: a.id) }
		sync()
		startPolling()
		// Nothing below is needed to show the inbox, so it waits for the first frame.
		Task { [weak self] in
			try? await Task.sleep(for: .milliseconds(200))
			guard let self, self.phase == .ready else { return }
			WebViewWarmup.run()
			self.refreshLicenses()
			for a in self.availableAccounts { self.loadAvatars(for: a); self.loadNames(for: a) }
			await self.notifier.prepare()
		}
	}

	func switchAccount(_ target: Account) {
		guard target.id != account?.id else { return }
		activate(target)
	}

	@discardableResult
	private func keepDraft(_ draft: ComposeDraft, owner: String) -> Bool {
		do {
			guard let draftShelf else { throw CocoaError(.fileNoSuchFile) }
			try draftShelf.save(draft, owner: owner)
			heldDrafts.removeAll { $0.id == draft.id }
			return true
		} catch { banner = "Could not keep this draft: \(error.localizedDescription)"; return false }
	}

	/// A draft held after a failed disk write must reach storage before quitting.
	func persistHeldDrafts() -> Bool {
		for draft in heldDrafts {
			guard let owner = draft.accountID, keepDraft(draft, owner: owner) else { return false }
		}
		return true
	}

	func discardComposer(_ draft: ComposeDraft) {
		do {
			try draftShelf?.remove(draft.id, owner: draft.accountID ?? accountID)
			heldDrafts.removeAll { $0.id == draft.id }
			closeComposer(draft.id)
		} catch { banner = "Could not remove this draft: \(error.localizedDescription)" }
	}

	func closeComposer(_ id: UUID) {
		if compose?.id == id { compose = nil }
	}

	private func reloadScratch(keepComposer: Bool = false) {
		notificationSelection = nil
		markReadTask?.cancel(); detailTask?.cancel(); summaryTask?.cancel()
		searchTask?.cancel(); serverSearchTask?.cancel(); olderTask?.cancel()
		selectionRecovery = nil
		opened.removeAll(); multiSelection.removeAll(); summaries.removeAll()
		summaryError = nil; summarizingID = nil; original = nil; serverHits = nil
		pendingRefresh = nil; isSearchingServer = false
		dropCaches()
		messages = []; mailboxes = []; identities = []; detail = nil; selectedID = nil
		if !keepComposer { compose = nil }
		searchText = ""; scopeID = nil
		chat.reset()
		UserDefaults.standard.removeObject(forKey: "scopeInbox")
	}

	/// Signs out one saved account: the one in view the usual way, any other quietly in the background.
	func signOut(_ target: Account) async {
		guard let core, removingAccounts.insert(target.id).inserted else { return }
		defer { removingAccounts.remove(target.id) }
		let watchesGmail = MailRealtime.Account(id: target.id, email: target.email, serverURL: target.serverUrl)?.transport == .gmail
		if watchesGmail { configureRealtime() }
		if account?.id == target.id { chat.stop() }
		do {
			try await core.signOut(accountId: target.id)
		} catch {
			if watchesGmail {
				removingAccounts.remove(target.id)
				configureRealtime()
			}
			banner = "Could not remove \(target.email): \(describe(error))"
			return
		}
		var cleanupNotice: String?
		do { try chat.forget(account: target.id) }
		catch { cleanupNotice = "Mail account removed. Could not remove all saved assistant files: \(error.localizedDescription)" }
		pollBackoff.removeValue(forKey: target.id)
		retryDate.removeValue(forKey: target.id)
		safetyCheck.removeValue(forKey: target.id)
		liveTimers.removeValue(forKey: target.id)?.cancel()
		trailingLiveSync.remove(target.id)
		mailChanges.removeValue(forKey: target.id)
		identityCache.removeValue(forKey: target.id)
		folderSupportCache.removeValue(forKey: target.id)
		notifier.forget(account: target.id)
		if unifiedExcluded.remove(target.id) != nil { UserDefaults.standard.set(Array(unifiedExcluded), forKey: "unifiedExcludedAccounts") }
		inboxViews = inboxViews.compactMap { original in
			guard original.members.contains(where: { $0.accountID == target.id }) else { return original }
			var view = original
			view.members.removeAll { $0.accountID == target.id }
			return view.members.isEmpty ? nil : view
		}
		persistInboxViews()
		dropCaches()
		profiles.forget(target.id)
		quickReplies.forget(account: target.id)
		avatars.forget(account: target.id)
		messageBrands.forget(account: target.id)
		gmailSenderBrands.forget(account: target.id)
		do { try draftShelf?.forget(target.id) } catch { cleanupNotice = "Could not remove the saved drafts for \(target.email): \(error.localizedDescription)" }
		outboxes[target.id] = nil
		heldDrafts.removeAll { $0.accountID == target.id || $0.senderAccountID == target.id }
		pendingReplies = pendingReplies.filter { $0.value.reply.accountID != target.id }
		sentReplies = sentReplies.filter { !$0.key.hasPrefix(target.id + "\n") }
		for key in ["vips", "reminders", "brand"] { UserDefaults.standard.removeObject(forKey: "\(key).\(target.id)") }
		accountList = (try? core.accounts()) ?? accountList.filter { $0.id != target.id }
		unavailableKeychains.remove(target.id)
		lockedAccounts.remove(target.id)
		if accountDisplayOrder.contains(target.id) { accountDisplayOrder.removeAll { $0 == target.id } }
		configureRealtime()
		license.retain(accountIDs: accountList.map(\.id))
		if let draft = compose, draft.accountID == target.id || composeAccount(for: draft) == target.id {
			compose = nil
		}
		if account?.id == target.id {
			account = nil
			reloadScratch(keepComposer: true)
			settingsPage = nil
			vips = []; reminders = [:]; brandName = "Sentlu"
			if let next = availableAccounts.first {
				activate(next)
			} else {
				phase = .signedOut
				reauthenticationAccount = accountList.first { lockedAccounts.contains($0.id) && !unavailableKeychains.contains($0.id) }
				stopPolling()
				notifier.setBadge(0)
			}
		}
		if let selectedID, owner(of: selectedID).account == target.id { select(nil) }
		if account != nil { refreshMailboxes(); reload() }
		if let cleanupNotice { banner = cleanupNotice }
	}
	// MARK: Inbox views

	/// The account that holds a message, and the account's own id for it. Outside a view the id is plain.
	private func owner(of id: String) -> (account: String, message: String) {
		let parts = ViewMessageID.split(id)
		return (parts.account ?? accountID, parts.message)
	}

	/// The account a listed message belongs to; nil for the account in view outside a view.
	func accountID(of message: MessageSummary) -> String? { ViewMessageID.split(message.id).account }

	func messageBrandLookup(for message: MessageSummary, role: String?) -> MessageBrandCache.Lookup? {
		guard role != "drafts", role != "sent", role != "junk", role != "trash",
			  !message.fromEmail.isEmpty else { return nil }
		let source = owner(of: message.id)
		guard !lockedAccounts.contains(source.account), !removingAccounts.contains(source.account),
			  let account = accountList.first(where: { $0.id == source.account }) else { return nil }
		return MessageBrandCache.Lookup(accountID: account.id, server: account.serverUrl, messageID: source.message)
	}

	func messageBrand(_ lookup: MessageBrandCache.Lookup) async -> NSImage? {
		await messageBrands.load(lookup) {
			guard !lockedAccounts.contains(lookup.accountID), !removingAccounts.contains(lookup.accountID),
				  accountList.contains(where: { $0.id == lookup.accountID }) else { return nil }
			return credentials.load(accountId: lookup.accountID)
		}
	}

	func gmailBrandKey(for message: MessageSummary, role: String?) -> GmailSenderBrands.Key? {
		guard !message.fromEmail.isEmpty, role != "drafts", role != "sent", role != "junk", role != "trash" else { return nil }
		let source = owner(of: message.id)
		guard !lockedAccounts.contains(source.account), !removingAccounts.contains(source.account),
			  let account = accountList.first(where: { $0.id == source.account }),
			  MailRealtime.Account(id: account.id, email: account.email, serverURL: account.serverUrl)?.transport == .gmail else { return nil }
		return GmailSenderBrands.Key(account: account.id, message: source.message)
	}

	func cachedGmailBrand(for message: MessageSummary, role: String?) -> NSImage? {
		guard let key = gmailBrandKey(for: message, role: role) else { return nil }
		return gmailSenderBrands.image(for: key)
	}

	func verifyOpenedGmailBrand(_ key: GmailSenderBrands.Key) async {
		do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
		guard let message = selectedMessage, gmailBrandKey(for: message, role: role(of: message)) == key else { return }
		gmailSenderBrands.prioritizeOpened(key)
	}

	func setVisibleGmailBrands(_ keys: [GmailSenderBrands.Key]) {
		gmailSenderBrands.setVisible(keys)
	}

	private func loadGmailBrand(_ key: GmailSenderBrands.Key) async -> VerifiedBrand? {
		guard !Task.isCancelled, let core, realtime.canReach(key.account),
			  !lockedAccounts.contains(key.account), !removingAccounts.contains(key.account),
			  accountList.contains(where: { $0.id == key.account }) else { return nil }
		return try? await core.gmailMessageBrand(accountId: key.account, messageId: key.message)
	}

	private static func tagged(_ detail: MessageDetail, id: String) -> MessageDetail {
		var copy = detail
		copy.summary.id = id
		return copy
	}

	@ObservationIgnored private var identityCache: [String: [Identity]] = [:]

	func identities(forAccount id: String) -> [Identity] {
		guard !lockedAccounts.contains(id) else { return [] }
		if id == account?.id { return identities }
		if let cached = identityCache[id] { return cached }
		let loaded = (try? core?.identities(accountId: id)) ?? []
		identityCache[id] = loaded
		return loaded
	}

	private static func loadInboxViews() -> [InboxView] {
		guard let data = UserDefaults.standard.data(forKey: "inboxViews") else { return [] }
		return (try? JSONDecoder().decode([InboxView].self, from: data)) ?? []
	}

	private func persistInboxViews() {
		UserDefaults.standard.set(try? JSONEncoder().encode(inboxViews), forKey: "inboxViews")
	}

	func saveInboxView(_ view: InboxView) {
		if let index = inboxViews.firstIndex(where: { $0.id == view.id }) { inboxViews[index] = view } else { inboxViews.append(view) }
		persistInboxViews()
		if activeViewID == view.id { pageLimit = pageSize; reload() }
	}

	func deleteInboxView(_ id: String) {
		inboxViews.removeAll { $0.id == id }
		persistInboxViews()
		if activeViewID == id { activeViewID = nil; focus = nil; selectedID = nil; detail = nil; pageLimit = pageSize; reload() }
	}

	// MARK: Custom tabs

	private static func loadCustomTabs() -> [CustomTab] {
		guard let data = UserDefaults.standard.data(forKey: "customTabs") else { return [] }
		return (try? JSONDecoder().decode([CustomTab].self, from: data)) ?? []
	}

	private func persistCustomTabs() {
		filterTask?.cancel(); filterKey = nil; filtering = false
		UserDefaults.standard.set(try? JSONEncoder().encode(customTabs), forKey: "customTabs")
		countJobs.values.forEach { $0.cancel() }; countJobs.removeAll()
		tabCounts.removeAll()
	}

	/// Today, or the custom tab with this id.
	func customTab(_ id: String) -> CustomTab? {
		id == CustomTab.today.id ? CustomTab.today : customTabs.first { $0.id == id }
	}

	func saveCustomTab(_ tab: CustomTab) {
		var tab = tab
		tab.name = tab.name.trimmingCharacters(in: .whitespaces)
		if let index = customTabs.firstIndex(where: { $0.id == tab.id }) { customTabs[index] = tab } else { customTabs.append(tab) }
		persistCustomTabs()
		if sidebar == .customTab(tab.id) { pageLimit = pageSize; reload() }
	}

	func deleteCustomTab(_ id: String) {
		customTabs.removeAll { $0.id == id }
		persistCustomTabs()
		if sidebar == .customTab(id) { sidebar = .allInboxes; selectedID = nil; detail = nil }
	}

	/// Counts locally stored mail without retaining every message in a large inbox.
	private func scopeSources() -> [(String, Folder)] {
		if let view = activeView {
			return view.accountIDs.flatMap { id in
				mailboxes(of: id).filter { $0.role == "inbox" && Self.isMember($0, of: id, in: view) }
					.map { (id, Folder.mailbox(id: $0.id)) }
			}
		} else {
			let inbox = currentInbox.flatMap { scope in mailboxes.first { $0.parentId == scope.id && $0.role == "inbox" } }
			return [(accountID, inbox.map { .mailbox(id: $0.id) } ?? .role(role: "inbox"))]
		}
	}

	private nonisolated static func scopeMatches(_ tab: CustomTab, sources: [(String, Folder)], core: MailCore, unreadOnly: Bool) -> (total: Int, unread: Int) {
		let now = Date.now
		var total = 0, unread = 0
		for (id, folder) in sources {
			guard !Task.isCancelled else { break }
			_ = try? Self.scan(core, id, folder, retain: 0) { message in
				if (!unreadOnly || !message.seen) && tab.matches(message, now: now) {
					total += 1
					if !message.seen { unread += 1 }
				}
				return false
			}
		}
		return (total, unread)
	}

	/// Unread mail a tab lists, over the scope the dropdown chose: the number on its sidebar row.
	func unreadCount(of tab: CustomTab) -> Int {
		_ = mailRevision
		let day = Calendar.current.startOfDay(for: .now).timeIntervalSince1970
		let key = "\(activeViewID ?? "-")|\(scopeID ?? "-")|\(accountID)|\(tab.id)|\(tab.hashValue)|\(day)"
		if let hit = tabCounts[key] { return hit }
		guard countJobs[key] == nil, let core else { return 0 }
		let sources = scopeSources()
		countJobs[key] = Task.detached(priority: .utility) { [weak self] in
			let count = Self.scopeMatches(tab, sources: sources, core: core, unreadOnly: true).unread
			guard !Task.isCancelled else { return }
			await self?.finishBadge(count, key: key)
		}
		return 0
	}

	private func finishBadge(_ count: Int, key: String) {
		guard !Task.isCancelled else { return }
		tabCounts[key] = count
		countJobs[key] = nil
	}

	/// How much of the current Inbox a tab being edited would list right now.
	func preview(of tab: CustomTab) async -> (total: Int, unread: Int) {
		guard let core else { return (0, 0) }
		let sources = scopeSources()
		let work = Task.detached(priority: .utility) { Self.scopeMatches(tab, sources: sources, core: core, unreadOnly: false) }
		return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
	}

	/// Whether `box` of `account` is inside one of the view's inboxes.
	private static func isMember(_ box: Mailbox, of account: String, in view: InboxView) -> Bool {
		view.members.contains { $0.accountID == account && ($0.inboxID == nil || box.parentId == $0.inboxID) }
	}

	func selectView(_ id: String) {
		guard inboxViews.contains(where: { $0.id == id }) else { return }
		activeViewID = id
		focus = nil
		settingsPage = nil
		sidebar = .allInboxes
		searchText = ""
		selectedID = nil; detail = nil
		pageLimit = pageSize
		reload()
	}

	/// Opens `item` across every account (the sidebar's Unified section and the switcher's Unified Inbox).
	func selectAllAccounts(_ item: SidebarItem = .allInboxes) {
		activeViewID = Self.allAccountsID
		focus = nil
		settingsPage = nil
		sidebar = item
		searchText = ""
		selectedID = nil; detail = nil
		pageLimit = pageSize
		reload()
	}

	/// Opens `item` in one account (all of its inboxes), switching to the account first when needed.
	func openAccountItem(_ item: SidebarItem, accountID: String, inbox: Mailbox? = nil) {
		guard !lockedAccounts.contains(accountID) else {
			if let saved = accountList.first(where: { $0.id == accountID }) { requestSignIn(for: saved) }
			return
		}
		settingsPage = nil
		if accountID != account?.id, let target = accountList.first(where: { $0.id == accountID }) { switchAccount(target) }
		setScope(inbox?.id)
		sidebar = item
		searchText = ""
		selectedID = nil; detail = nil
		pageLimit = pageSize
		reload()
	}

	/// Custom folders and labels of an account, for the sidebar's Accounts section.
	func customFolders(of accountID: String, inbox: Mailbox? = nil) -> [Mailbox] {
		let boxes = mailboxes(of: accountID)
		if let inbox {
			return boxes.filter { $0.parentId == inbox.id && $0.role == nil && !$0.name.hasPrefix("[") }
				.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
		}
		let addresses = Set(Self.addressMailboxes(in: boxes).map(\.id))
		return boxes.filter { $0.role == nil && !addresses.contains($0.id) && !$0.name.hasPrefix("[") }
			.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
	}

	/// The system mailbox with `role` in an account, when it has one.
	func hasRole(_ role: String, accountID: String, inbox: Mailbox? = nil) -> Bool {
		mailboxes(of: accountID).contains { $0.role == role && (inbox == nil || $0.parentId == inbox?.id) }
	}

	/// Unread inbox mail in every account.
	var unreadAllAccounts: Int { availableAccounts.filter { unifiedIncludes($0.id) }.reduce(0) { $0 + unreadCount(accountID: $1.id, inbox: nil) } }

	/// Unread inbox mail across the view's inboxes.
	func unreadCount(of view: InboxView) -> Int {
		view.members.reduce(0) { total, member in
			guard let inboxID = member.inboxID else { return total + unreadCount(accountID: member.accountID, inbox: nil) }
			guard let inbox = inboxAddresses(of: member.accountID).first(where: { $0.id == inboxID }) else { return total }
			return total + unreadCount(accountID: member.accountID, inbox: inbox)
		}
	}

	// MARK: Sync

	func sync(quick: Bool = false) {
		guard let core, account != nil else { return }
		sync(accountID: accountID, core: core, quick: quick)
	}

	@ObservationIgnored private var syncingAccounts: Set<String> = []
	@ObservationIgnored private var pollBackoff: [String: (delay: TimeInterval, until: Date)] = [:]
	@ObservationIgnored private var mailChanges: [String: Int] = [:]

	private func sync(accountID id: String, core: MailCore, quick: Bool) {
		guard !lockedAccounts.contains(id), syncingAccounts.insert(id).inserted else { return }
		if quick { quietSyncs.insert(id) }
		let before = mailChanges[id, default: 0]
		Task {
			// A failed IMAP quick sync sends no `syncFinished` to clear it.
			defer {
				syncingAccounts.remove(id)
				if quick { quietSyncs.remove(id) }
				if trailingLiveSync.remove(id) != nil { requestLiveSync(id) }
			}
			do {
				if quick { try await core.syncQuick(accountId: id) } else { try await core.sync(accountId: id) }
				guard accountList.contains(where: { $0.id == id }), !removingAccounts.contains(id) else { return }
				let active = id == accountID && NSApp.isActive
				let unchanged = mailChanges[id, default: 0] == before
				let delay = MailPoll.delay(previous: quick && unchanged ? pollBackoff[id]?.delay : nil, active: active, failed: false)
				pollBackoff[id] = (delay, Date().addingTimeInterval(delay))
				safetyCheck[id] = Date().addingTimeInterval(realtime.safetyInterval(for: id))
				retryDate.removeValue(forKey: id)
				if account?.id == id { connectionNote = nil }
			} catch {
				guard !removingAccounts.contains(id), accountList.contains(where: { $0.id == id }) else { return }
				if case CoreError.Auth = error {
					lockAccount(id)
					return
				}
				let delay = MailPoll.delay(previous: pollBackoff[id]?.delay, active: id == accountID && NSApp.isActive, failed: true)
				let retry = Date().addingTimeInterval(delay)
				pollBackoff[id] = (delay, retry)
				retryDate[id] = retry
				guard account?.id == id else { return }
				switch error {
				case CoreError.Network:
					connectionNote = "Can’t reach the server. Showing saved mail."
				default:
					if !quick { banner = describe(error) }
				}
			}
		}
	}

	private func lockAccount(_ id: String) {
		guard let saved = accountList.first(where: { $0.id == id }),
			  !removingAccounts.contains(id), core?.accountRequiresSignIn(accountId: id) == true,
			  lockedAccounts.insert(id).inserted else { return }
		messageBrands.forget(account: id)
		gmailSenderBrands.forget(account: id)
		liveTimers.removeValue(forKey: id)?.cancel()
		trailingLiveSync.remove(id)
		outboxes[id] = nil
		hideLockedContent(id)
		notifier.clearNotifications(accounts: [id])
		if account?.id == id {
			isSyncing = false
			if let next = availableAccounts.first {
				let view = activeViewID
				activate(next)
				if let view {
					activeViewID = view
					reload()
				}
			} else {
				stopPolling()
				reloadScratch()
				account = nil
				connectionNote = nil
				phase = .signedOut
				reauthenticationAccount = saved
			}
		} else {
			if focus?.accountID == id { focus = nil }
			configureRealtime()
			reload()
		}
		updateBadge()
	}

	private func hideLockedContent(_ id: String) {
		let affectedSelection = selectedID.map { owner(of: $0).account == id } == true
		if affectedSelection { select(nil) }
		if let shown = original, owner(of: shown.id).account == id { original = nil }
		if affectedSelection || account?.id == id { imageEditor = nil }
		if let draft = compose, draft.accountID == id || composeAccount(for: draft) == id {
			if !keepDraft(draft, owner: draft.accountID ?? id) {
				var copy = draft
				copy.accountID = draft.accountID ?? id
				heldDrafts.removeAll { $0.id == draft.id }
				heldDrafts.insert(copy, at: 0)
			}
			compose = nil
		}
		messages.removeAll { owner(of: $0.id).account == id }
		multiSelection = multiSelection.filter { owner(of: $0).account != id }
		serverSearchTask?.cancel()
		isSearchingServer = false
		serverHits = nil
		toastTask?.cancel()
		toast = nil
		if let prefetch = bodyPrefetch, ViewMessageID.split(prefetch.key).account == id {
			prefetch.task.cancel()
		}
		chat.reset()
		invalidateCaches()
	}

	private func configureRealtime() {
		realtime.setAccounts(accountList.compactMap { account in
			guard !lockedAccounts.contains(account.id),
				  let live = MailRealtime.Account(id: account.id, email: account.email, serverURL: account.serverUrl),
				  live.transport != .gmail || !removingAccounts.contains(account.id) else { return nil }
			return live
		})
	}

	/// A burst costs one delta lookup. A hint received during the lookup needs one more pass,
	/// because the server may already have sampled its state before that hint was published.
	private func requestLiveSync(_ id: String) {
		guard phase == .ready, !lockedAccounts.contains(id), !removingAccounts.contains(id), accountList.contains(where: { $0.id == id }),
			  (retryDate[id] ?? .distantPast) <= Date() else { return }
		if syncingAccounts.contains(id) { trailingLiveSync.insert(id); return }
		guard liveTimers[id] == nil else { return }
		liveTimers[id] = Task { [weak self] in
			do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
			guard let self else { return }
			self.liveTimers.removeValue(forKey: id)
			guard self.phase == .ready, let core = self.core, !self.lockedAccounts.contains(id), !self.removingAccounts.contains(id),
				  self.accountList.contains(where: { $0.id == id }) else { return }
			if self.syncingAccounts.contains(id) { self.trailingLiveSync.insert(id); return }
			self.sync(accountID: id, core: core, quick: true)
		}
	}

	private func startPolling() {
		configureRealtime()
		guard pollTask == nil else { return }
		pollTask = Task { [weak self] in
			while !Task.isCancelled {
				do { try await Task.sleep(for: .seconds(60), tolerance: .seconds(10)) }
				catch { return }
				guard let self, !Task.isCancelled else { return }
				self.pollAll()
			}
		}
	}

	private func stopPolling() {
		pollTask?.cancel()
		pollTask = nil
		realtime.setAccounts([])
		for timer in liveTimers.values { timer.cancel() }
		liveTimers.removeAll()
		trailingLiveSync.removeAll()
	}

	/// Refresh saved accounts in the background. A slow connection gets one request per account,
	/// and a failed connection gets progressively more time before the next scheduled attempt.
	private func pollAll() {
		guard let core, account != nil else { return }
		let now = Date()
		for saved in availableAccounts {
			let id = saved.id
			// While subscribed, repair unannounced changes (e.g. a read flag on another device)
			// occasionally. During disconnection use the normal adaptive polling schedule.
			guard realtime.canReach(id), !removingAccounts.contains(id), !syncingAccounts.contains(id), liveTimers[id] == nil,
				  (retryDate[id] ?? pollBackoff[id]?.until ?? .distantPast) <= now else { continue }
			if realtime.connected.contains(id), retryDate[id] == nil, (safetyCheck[id] ?? .distantPast) > now,
			   (try? core.hasReplayableActions(accountId: id)) == false { continue }
			sync(accountID: id, core: core, quick: true)
		}
	}

	private func mailChanged(_ id: String, folders: Bool) {
		guard !lockedAccounts.contains(id), accountList.contains(where: { $0.id == id }), !removingAccounts.contains(id) else { return }
		if folders { identityCache.removeValue(forKey: id) }
		mailChanges[id, default: 0] += 1
		let delay = MailPoll.delay(previous: nil, active: id == accountID && NSApp.isActive, failed: false)
		pollBackoff[id] = (delay, Date().addingTimeInterval(delay))
		let current = id == accountID
		scheduleRefresh(mailboxes: current, list: current || activeView?.accountIDs.contains(id) == true,
						names: current && !folders, newMailOf: folders ? nil : id)
		if folders, !current, let account = availableAccounts.first(where: { $0.id == id }) {
			loadAvatars(for: account)
		}
	}

	/// Hands an account's inbox, across all of its addresses, to the notifier and refreshes the Dock badge.
	private func checkNewMail(accountID id: String) {
		guard let core, let account = availableAccounts.first(where: { $0.id == id }) else { return }
		// Never synced yet: its first look must come after the first sync, or that sync's mail is announced.
		guard mailboxes(of: id).contains(where: { $0.role == "inbox" }) else { updateBadge(); return }
		let inbox = (try? core.messages(accountId: id, folder: .role(role: "inbox"), offset: 0, limit: 50)) ?? []
		notifier.process(accountID: id, inbox: inbox, accountLabel: accountList.count > 1 ? accountName(account) : nil)
		updateBadge()
	}

	/// The Dock badge counts unread inbox mail across every account.
	func updateBadge() {
		notifier.setBadge(availableAccounts.reduce(0) { $0 + unreadCount(accountID: $1.id, inbox: nil) })
	}

	/// The response may launch the app before its first mail window has restored the saved accounts.
	func handleNotification(_ action: MailNotificationAction) async {
		if action.kind == .markRead, phase == .connecting, !NSApp.isActive {
			backgroundNotificationLaunch = true
		}
		await restore()
		guard phase == .ready, let core, !removingAccounts.contains(action.accountID),
			  let target = availableAccounts.first(where: { $0.id == action.accountID }) else { return }

		let summary = action.messageID.flatMap { try? core.messageSummary(accountId: target.id, messageId: $0) }
		if action.kind == .markRead {
			if let summary, !summary.seen { setRead(messageID: summary.id, accountID: target.id, read: true) }
			return
		}

		backgroundNotificationLaunch = false
		presentMailWindow()
		if action.messageID != nil, summary == nil {
			banner = "This message is no longer available."
			return
		}
		if let draft = compose {
			minimize(draft)
			guard compose == nil else { return }
		}
		if target.id != account?.id { switchAccount(target) }
		guard target.id == account?.id else { return }
		chatExpanded = false
		unreadOnly = false
		let box = summary.flatMap { message in mailboxes.first { $0.id == message.mailboxId } }
		let address = box.flatMap { folder in inboxAddresses.first { $0.id == folder.parentId } }
		let item: SidebarItem = box.map { $0.role == "inbox" ? .allInboxes : .mailbox($0.id) } ?? .allInboxes
		openAccountItem(item, accountID: target.id, inbox: address)
		guard let summary else { return }
		select(summary.id, notification: summary)

		if action.kind == .reply {
			do {
				let template = try await core.composeTemplate(accountId: target.id, messageId: summary.id, kind: .reply)
				guard accountList.contains(where: { $0.id == target.id }) else { return }
				let result = draft(from: template, title: "Reply", accountID: target.id)
				if target.id == account?.id, selectedID == summary.id, compose == nil {
					compose = result
				} else {
					keepDraft(result, owner: target.id)
				}
			} catch { banner = describe(error) }
		}
	}

	func handle(_ event: CoreEvent) {
		switch event {
		case .authenticationRequired(let id): lockAccount(id)
		case .syncStarted(let id): if id == account?.id, !quietSyncs.contains(id) { isSyncing = true }
		case .syncFinished(let id, let error):
			quietSyncs.remove(id)
			let current = id == account?.id
			if current {
				isSyncing = false
				// Failures are classified where `sync()` throws; a clean finish means we're connected.
				if error == nil { connectionNote = nil }
			}
		case .mailboxesChanged(let id): mailChanged(id, folders: true)
		case .gmailInboxArrivals(let id, let messages):
			guard ReadingSettings.showAvatars, !lockedAccounts.contains(id), !removingAccounts.contains(id),
				  let account = accountList.first(where: { $0.id == id }),
				  MailRealtime.Account(id: id, email: account.email, serverURL: account.serverUrl)?.transport == .gmail else { return }
			gmailSenderBrands.enqueueArrivals(messages.map { .init(account: id, message: $0) })
		case .messagesChanged(let id), .newMail(let id, _, _, _): mailChanged(id, folders: false)
		case .outboxChanged(let id): refreshOutbox(account: id)
		case .messageSent(let account, let clientID, let subject):
			guard accountList.contains(where: { $0.id == account }) else { return }
			showToast("Message sent", detail: subject, icon: .check)
			confirmReply(account: account, clientID: clientID)
		}
	}

	private(set) var outboxes: [String: [OutboxItem]] = [:]

	func refreshOutbox(account id: String) {
		guard availableAccounts.contains(where: { $0.id == id }), let core else { return }
		do {
			let items = try core.outbox(accountId: id)
			if let previous = outboxes[id], let stalled = items.first(where: { item in
				item.stalled && !previous.contains(where: { $0.clientId == item.clientId && $0.stalled })
			}) { showToast("Check Outbox in Settings", detail: stalled.subject, icon: .send) }
			outboxes[id] = items
		}
		catch { banner = describe(error) }
	}

	func retryOutbox(account: String, item: OutboxItem) {
		guard availableAccounts.contains(where: { $0.id == account }), !removingAccounts.contains(account) else { return }
		do { try core?.retryOutboxItem(accountId: account, clientId: item.clientId); refreshOutbox(account: account) }
		catch { banner = describe(error) }
	}

	func discardOutbox(account: String, item: OutboxItem) {
		guard availableAccounts.contains(where: { $0.id == account }), !removingAccounts.contains(account) else { return }
		do {
			try core?.discardOutboxItem(accountId: account, clientId: item.clientId)
			pendingReplies[QuickReplies.key(account: account, message: item.clientId)] = nil
			refreshOutbox(account: account)
		} catch { banner = describe(error) }
	}

	// MARK: Mailboxes

	func refreshMailboxes() {
		guard let core, account != nil else { return }
		if let loaded = (try? core.mailboxes(accountId: accountID)).map({ overlayingFolderChanges($0, accountID: accountID) }), loaded != mailboxes {
			mailboxes = loaded
		}
		if let loaded = try? core.identities(accountId: accountID), loaded != identities { identities = loaded }
		if let a = account { loadAvatars(for: a) }
		updateBadge()
		if let id = scopeID, !mailboxes.contains(where: { $0.id == id && $0.isAccount }) { setScope(nil) }
		if let scope = currentInbox {
			flaggedCount = (try? scan(accountID, .starred, retain: 0, matches: inScope).count) ?? 0
			inboxUnread = Int(mailboxes.first { $0.parentId == scope.id && $0.role == "inbox" }?.unreadEmails ?? 0)
		} else {
			flaggedCount = Int((try? core.messageCount(accountId: accountID, folder: .starred)) ?? 0)
			inboxUnread = Int((try? core.unreadCount(accountId: accountID, folder: .role(role: "inbox"))) ?? 0)
		}
	}

	// MARK: Favorites and sections

	/// Everything the sidebar can list below Today, by stable key. Favorites is a chosen subset; the
	/// rest are listed in the section below it, so nothing appears twice.
	static let defaultFavorites = ["inbox", "vips", "flagged", "remind", "drafts", "sent"]
	private static let systemKeys = ["inbox", "vips", "flagged", "remind", "drafts", "sent", "junk", "trash", "archive"]

	/// VIPs and reminders exist only on this Mac: neither the Mailflare server nor the core has them
	/// (no VIP list, no snooze). They stay hidden until a mail service supports them.
	static let supportsVIPs = false
	static let supportsReminders = false
	var supportsVIPs: Bool { Self.supportsVIPs }
	var supportsReminders: Bool { Self.supportsReminders }

	var favorites: [String] = UserDefaults.standard.stringArray(forKey: "favoriteItems") ?? MailStore.defaultFavorites
	var collapsedSections: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "collapsedSections") ?? [])

	func item(for key: String) -> SidebarItem? {
		switch key {
		case "inbox": return .allInboxes
		case "vips": return supportsVIPs ? .vips : nil
		case "flagged": return .flagged
		case "remind": return supportsReminders ? .remindMe : nil
		case "drafts": return .allDrafts
		case "sent": return .allSent
		case "junk": return .allJunk
		case "trash": return .allTrash
		case "archive": return .allArchive
		default:
			guard key.hasPrefix("folder:") else { return nil }
			let id = String(key.dropFirst("folder:".count))
			return mailbox(id) != nil ? .mailbox(id) : nil
		}
	}

	/// Gmail keeps its folders as labels, so its account gets a Labels section instead of folders in
	/// the main list. Recognised by its IMAP server (which also covers Google Workspace domains).
	var isGmail: Bool {
		guard let account, activeViewID == nil else { return false }
		return isGmailAccount(account)
	}

	func isGmailAccount(_ account: Account) -> Bool {
		folderSupport(accountID: account.id)?.noun == "label"
	}

	/// The Gmail labels not already in Favorites.
	var labelKeys: [String] {
		guard isGmail else { return [] }
		let chosen = Set(favorites)
		return folderKeys.filter { !chosen.contains($0) }
	}

	/// Custom folders are listed when one inbox is in view, or when the account has only one.
	private var folderKeys: [String] {
		if let view = activeView { return viewFolderKeys(view) }
		guard currentInbox != nil || inboxAddresses.count <= 1 else { return [] }
		if inboxAddresses.isEmpty { return plainFolders.map { "folder:\($0.id)" } }
		return accounts.flatMap { children(of: $0) }.filter { $0.role == nil }.map { "folder:\($0.id)" }
	}

	/// The folders and labels of every account in a view, keyed by account and mailbox.
	private func viewFolderKeys(_ view: InboxView) -> [String] {
		view.accountIDs.flatMap { account -> [String] in
			let boxes = mailboxes(of: account)
			let members = view.members.filter { $0.accountID == account }
			let folders: [Mailbox]
			if Self.addressMailboxes(in: boxes).isEmpty {
				folders = boxes.filter { $0.role == nil && !$0.name.hasPrefix("[") }
			} else {
				let wanted = Set(members.compactMap(\.inboxID)), everything = members.contains { $0.inboxID == nil }
				folders = boxes.filter { box in
					guard box.role == nil, let parent = box.parentId else { return false }
					return everything || wanted.contains(parent)
				}
			}
			return folders.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
				.map { "folder:" + ViewMessageID.make(account: account, message: $0.id) }
		}
	}

	/// Folders and labels of a single-inbox account (IMAP): top-level mailboxes without a role, minus
	/// the provider's non-selectable containers such as Gmail's "[Gmail]".
	private var plainFolders: [Mailbox] {
		mailboxes.filter { $0.role == nil && !$0.name.hasPrefix("[") }
			.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
	}

	/// Where a message can be moved: grouped by inbox when there are several, one flat list otherwise.
	var moveTargets: [(title: String?, boxes: [Mailbox])] {
		if inboxAddresses.isEmpty {
			let system = mailboxes.filter { $0.role != nil }.sorted {
				(Self.roleOrder.firstIndex(of: $0.role ?? "") ?? 99) < (Self.roleOrder.firstIndex(of: $1.role ?? "") ?? 99)
			}
			return [(nil, system + plainFolders)]
		}
		return accounts.map { (inboxAddresses.count > 1 ? label($0) : nil, children(of: $0)) }
	}

	/// The favorites that still exist, in the user's order.
	var favoriteKeys: [String] { favorites.filter { item(for: $0) != nil } }

	/// Everything not in Favorites, in the usual order.
	var otherKeys: [String] {
		let chosen = Set(favorites)
		// Gmail's labels have their own section.
		return (Self.systemKeys + (isGmail ? [] : folderKeys)).filter { !chosen.contains($0) && item(for: $0) != nil }
	}

	/// Moves `key` into Favorites (before `before`, or at the end) or back out of it.
	func moveItem(_ key: String, toFavorites: Bool, before: String? = nil) {
		guard item(for: key) != nil else { return }
		var list = favorites.filter { $0 != key }
		if toFavorites {
			if let before, let index = list.firstIndex(of: before) { list.insert(key, at: index) } else { list.append(key) }
		}
		favorites = list
		UserDefaults.standard.set(list, forKey: "favoriteItems")
	}

	func toggleSection(_ id: String) {
		if collapsedSections.contains(id) { collapsedSections.remove(id) } else { collapsedSections.insert(id) }
		UserDefaults.standard.set(Array(collapsedSections), forKey: "collapsedSections")
	}

	// MARK: Inbox scope (one address, or all of them)

	/// Address mailboxes: top-level mailboxes holding an inbox of their own. Mailflare has one per
	/// address; Gmail and other single-inbox providers have none, so nothing says "All" for them.
	static func addressMailboxes(in list: [Mailbox]) -> [Mailbox] {
		let owners = Set(list.filter { $0.role == "inbox" }.compactMap(\.parentId))
		return list.filter { $0.isAccount && owners.contains($0.id) }.sorted { $0.sortOrder < $1.sortOrder }
	}

	var inboxAddresses: [Mailbox] { Self.addressMailboxes(in: mailboxes) }

	/// True only when several inboxes are combined in the view, the one case that is "All …".
	var showsAllInboxes: Bool { activeViewID != nil || (currentInbox == nil && inboxAddresses.count > 1) }
	var currentInbox: Mailbox? { scopeID.flatMap { id in inboxAddresses.first { $0.id == id } } }

	static let allInboxesTitle = "Sentlu Inboxes"

	/// What the sidebar header shows: the chosen inbox, "Sentlu Inboxes", or the only inbox there is.
	var scopeTitle: String {
		if let view = activeView { return view.name }
		if let inbox = currentInbox { return label(inbox) }
		let inboxes = inboxAddresses
		if inboxes.count > 1 { return Self.allInboxesTitle }
		if let inbox = inboxes.first { return label(inbox) }
		return account.map(accountName) ?? "Sentlu"
	}

	func setScope(_ id: String?) {
		scopeID = id
		activeViewID = nil
		focus = nil
		if let id { UserDefaults.standard.set(id, forKey: "scopeInbox") } else { UserDefaults.standard.removeObject(forKey: "scopeInbox") }
		if case .mailbox = sidebar { sidebar = .allInboxes }
		pageLimit = pageSize
		refreshMailboxes()
		reload()
	}

	/// Whether a message belongs to the chosen inbox (always true when scoped to all).
	private func inScope(_ m: MessageSummary) -> Bool {
		guard let scope = scopeInbox?.id else { return true }
		return mailbox(m.mailboxId)?.parentId == scope
	}

	/// A system folder within the chosen inbox, or across all inboxes.
	private func scopedFolder(_ role: String) -> Folder {
		if let inbox = scopeInbox, let leaf = mailboxes.first(where: { $0.parentId == inbox.id && $0.role == role }) {
			return .mailbox(id: leaf.id)
		}
		return .role(role: role)
	}

	// MARK: Accounts and their inboxes (the switcher)

	/// Address mailboxes of any saved account, read from the local store.
	func inboxAddresses(of accountID: String) -> [Mailbox] {
		if accountID == account?.id { return inboxAddresses }
		return Self.addressMailboxes(in: mailboxes(of: accountID))
	}

	/// Unread in an address's inbox, or across all of an account's inboxes when `inbox` is nil.
	func unreadCount(accountID: String, inbox: Mailbox?) -> Int {
		_ = mailRevision
		return mailboxes(of: accountID).filter { $0.role == "inbox" && (inbox == nil || $0.parentId == inbox?.id) }.reduce(0) { $0 + Int($1.unreadEmails) }
	}

	/// Switches to `inbox` (or all of the account's inboxes), changing account first when needed.
	func selectInbox(_ inbox: Mailbox?, accountID: String) {
		guard !lockedAccounts.contains(accountID) else {
			if let saved = accountList.first(where: { $0.id == accountID }) { requestSignIn(for: saved) }
			return
		}
		if accountID != account?.id, let target = accountList.first(where: { $0.id == accountID }) { switchAccount(target) }
		setScope(inbox?.id)
	}

	// MARK: Names

	/// Display names learned from the user's own sent mail, by lower-cased address. Providers like
	/// Gmail and iCloud name an account after its address, so the name the user's mail goes out under
	/// is what they actually call themselves.
	var knownNames: [String: String] = [:]

	private static func nameKey(_ email: String) -> String { "name.\(email.lowercased())" }

	/// An inbox's label: a name the mailbox carries, else the sent-mail name, else the part before the @.
	/// Inboxes of one account that would share a label (`info@` on several domains) show their address.
	func label(_ address: Mailbox) -> String {
		let name = ownLabel(address)
		let shared = inboxAddresses(of: address.accountId).contains { $0.id != address.id && ownLabel($0) == name }
		return shared ? address.inboxEmail : name
	}

	private func ownLabel(_ address: Mailbox) -> String {
		let own = address.inboxLabel
		let email = address.inboxEmail
		let bare = email.split(separator: "@", maxSplits: 1).first.map(String.init) ?? email
		guard own == bare else { return own }
		return knownNames[email.lowercased()] ?? own
	}

	/// An account's name: the server's when it has one (IMAP accounts are named after their address),
	/// else the sent-mail name, else the part before the @.
	func accountName(_ account: Account) -> String {
		if let own = profiles.localName(account.id) { return own }
		guard account.displayName.contains("@") else { return account.displayName }
		return knownNames[account.email.lowercased()] ?? account.shownName
	}

	/// An account's name in the switcher. An account with several inboxes keeps a name set here or by
	/// the server; otherwise it takes its primary inbox's (the first), which carries the name the
	/// mailbox was given ("Full Name <me@x.com>"). That comes before a name learned from sent mail,
	/// which can be just the part of the address before the @.
	func switcherName(_ account: Account) -> String {
		let inboxes = inboxAddresses(of: account.id)
		guard let primary = inboxes.first, inboxes.count > 1 else { return accountName(account) }
		if profiles.localName(account.id) != nil || !account.displayName.contains("@") { return accountName(account) }
		return label(primary)
	}

	/// Learns names from the Sent folder: each of the user's own addresses is paired with the display
	/// name its sent mail carries, and cached for the next launch. Safe to repeat; it reads local mail.
	func loadNames(for account: Account) {
		guard let core else { return }
		let defaults = UserDefaults.standard
		let addresses = [account.email] + inboxAddresses(of: account.id).map(\.inboxEmail)
		for email in addresses {
			if let cached = defaults.string(forKey: Self.nameKey(email)), knownNames[email.lowercased()] == nil {
				knownNames[email.lowercased()] = cached
			}
		}
		let own = Set(addresses.map { $0.lowercased() })
		let sent = (try? core.messages(accountId: account.id, folder: .role(role: "sent"), offset: 0, limit: 60)) ?? []
		for message in sent {
			let email = message.fromEmail.lowercased()
			let name = message.fromName.trimmingCharacters(in: .whitespaces)
			guard own.contains(email), !name.isEmpty, name.lowercased() != email, knownNames[email] != name else { continue }
			knownNames[email] = name
			defaults.set(name, forKey: Self.nameKey(email))
		}
	}

	var messageAvatarDirectory: MessageAvatarDirectory {
		// Background account folder and identity caches refresh between mail revisions.
		_ = mailRevision
		var directory = MessageAvatarDirectory()
		for account in availableAccounts {
			let imap = account.serverUrl.hasPrefix("imap://")
			directory.add(account, name: accountName(account), boxes: imap ? [] : mailboxes(of: account.id),
						  identities: imap ? [] : identities(forAccount: account.id))
		}
		return directory
	}

	/// Starts loading profile pictures for an account and its inboxes (once per launch).
	func loadAvatars(for account: Account) {
		guard !lockedAccounts.contains(account.id) else { return }
		avatars.load(key: AvatarCache.key(account: account.id), account: account, mailboxID: nil, email: account.email)
		for inbox in inboxAddresses(of: account.id) {
			avatars.load(key: AvatarCache.key(account: account.id, mailbox: inbox.id), account: account, mailboxID: inbox.id, email: inbox.inboxEmail)
		}
	}

	// MARK: Brand

	@ObservationIgnored private var brandingInFlight: Set<String> = []

	func refreshLicenses() {
		if let active = account {
			brandName = UserDefaults.standard.string(forKey: "brand.\(active.id)") ?? "Sentlu"
		}
		license.retain(accountIDs: accountList.map(\.id))
		for account in availableAccounts where !account.serverUrl.hasPrefix("imap://") {
			guard brandingInFlight.insert(account.id).inserted else { continue }
			Task {
				defer { brandingInFlight.remove(account.id) }
				guard let json = await Self.fetchBranding(of: account),
					  accountList.contains(where: { $0.id == account.id && $0.serverUrl == account.serverUrl }) else { return }
				if let name = json["appName"] as? String {
					let brand = name.isEmpty ? "Sentlu" : name
					UserDefaults.standard.set(brand, forKey: "brand.\(account.id)")
					if self.account?.id == account.id { brandName = brand }
				}
				if let licensed = json["canCustomizeBranding"] as? Bool {
					license.setServerLicensed(licensed, accountID: account.id, brandName: json["appName"] as? String)
				}
			}
		}
	}

	private nonisolated static func fetchBranding(of account: Account) async -> [String: Any]? {
		var parts = URLComponents(string: account.serverUrl.contains("://") ? account.serverUrl : "https://\(account.serverUrl)")
		guard parts?.host != nil, ["http", "https"].contains(parts?.scheme ?? "") else { return nil }
		parts?.path = "/api/branding"; parts?.query = nil; parts?.fragment = nil
		guard let url = parts?.url,
			  let (data, response) = try? await URLSession.shared.data(from: url),
			  (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
		return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
	}

	static var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0" }

	/// The address sections the sidebar lists: the chosen inbox only, or all of them.
	var accounts: [Mailbox] { currentInbox.map { [$0] } ?? inboxAddresses }

	private static let roleOrder = ["inbox", "drafts", "sent", "junk", "trash", "archive"]

	/// Folders first, then system mailboxes in Mail's order.
	func children(of account: Mailbox) -> [Mailbox] {
		let kids = mailboxes.filter { $0.parentId == account.id }
		let folders = kids.filter { $0.role == nil }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
		let system = kids.filter { $0.role != nil }.sorted {
			(Self.roleOrder.firstIndex(of: $0.role ?? "") ?? 99) < (Self.roleOrder.firstIndex(of: $1.role ?? "") ?? 99)
		}
		return folders + system
	}

	/// A mailbox of the account in view, or (as `ViewMessageID`) of another account in an inbox view.
	func mailbox(_ id: String) -> Mailbox? {
		let parts = ViewMessageID.split(id)
		guard let account = parts.account else { return mailboxes.first { $0.id == id } }
		return mailboxes(of: account).first { $0.id == parts.message }
	}
	/// Everything in an inbox view is inbox mail, from accounts whose mailboxes are not loaded here.
	func role(of message: MessageSummary) -> String? {
		guard activeViewID != nil, let account = ViewMessageID.split(message.id).account else { return mailbox(message.mailboxId)?.role }
		return mailboxes(of: account).first { $0.id == message.mailboxId }?.role
	}

	func unreadCount(for item: SidebarItem) -> Int {
		switch item {
		case .allInboxes: activeView.map(unreadCount(of:)) ?? inboxUnread
		case .flagged: activeViewID == nil ? flaggedCount : 0
		case .mailbox(let id): mailbox(id).map { $0.role == "drafts" ? 0 : Int($0.unreadEmails) } ?? 0
		case .smartToday: unreadCount(of: .today)
		case .customTab(let id): customTab(id).map(unreadCount(of:)) ?? 0
		default: 0
		}
	}

	/// What a sidebar group narrowed the list to: its inbox, or inside a view, its account and inbox.
	private var focusLabel: String? {
		guard let focus, let owner = accountList.first(where: { $0.id == focus.accountID }) else { return nil }
		if let id = focus.inboxID, let inbox = inboxAddresses(of: owner.id).first(where: { $0.id == id }) {
			return activeView == nil ? label(inbox) : "\(switcherName(owner)) / \(label(inbox))"
		}
		return activeView == nil ? nil : accountName(owner)
	}

	private func scopedTitle(_ base: String, all: String) -> String {
		if let focusLabel { return "\(base) — \(focusLabel)" }
		if showsAllInboxes { return all }
		return currentInbox.map { "\(base) — \(label($0))" } ?? base
	}

	var title: String {
		if let view = activeView {
			let base: String? = switch sidebar {
			case .allDrafts: "Drafts"
			case .allSent: "Sent"
			case .allJunk: "Spam"
			case .allTrash: "Trash"
			case .allArchive: "Archive"
			case .flagged: "Starred"
			case .smartToday: "Today"
			case .mailbox(let id): mailbox(id)?.name
			case .allInboxes: focus == nil ? nil : "Inbox"
			case .customTab(let id): customTab(id)?.name
			case .vips, .remindMe: nil
			}
			let scope = focusLabel ?? view.name
			return base.map { "\($0) — \(scope)" } ?? scope
		}
		switch sidebar {
		case .mailbox(let id):
			guard let box = mailbox(id) else { return "Sentlu" }
			let parent = box.parentId.flatMap(mailbox)?.name ?? ""
			return parent.isEmpty ? box.name : "\(box.name) — \(parent)"
		case .allInboxes: return scopedTitle("Inbox", all: "Inboxes")
		case .vips: return "VIPs"
		case .flagged: return focusLabel.map { "Starred — \($0)" } ?? "Starred"
		case .remindMe: return "Remind Me"
		case .allDrafts: return scopedTitle("Drafts", all: "Drafts")
		case .allSent: return scopedTitle("Sent", all: "Sent")
		case .allJunk: return scopedTitle("Spam", all: "Spam")
		case .allTrash: return scopedTitle("Trash", all: "Trash")
		case .allArchive: return scopedTitle("Archive", all: "Archive")
		case .smartToday: return "Today"
		case .customTab(let id): return customTab(id)?.name ?? "Sentlu"
		}
	}

	/// Whether the list holds only unread mail when it is listed: the unread filter, Today, or a tab
	/// that requires unread mail.
	private var listsUnreadMail: Bool {
		if unreadOnly { return true }
		switch sidebar {
		case .smartToday: return true
		case .customTab(let id):
			guard let tab = customTab(id), tab.matchAll else { return false }
			return tab.activeRules.contains { $0.kind == .unread }
		default: return false
		}
	}

	/// What the list column says under its title. A list of unread mail keeps a message in it after it
	/// is opened (so it does not vanish under the reader), but that message is no longer unread, so the
	/// count is of the unread rows: it goes down with the Inbox's own number as mail is read.
	var subtitle: String {
		if listsUnreadMail { return "\(total) unread" }
		return "\(total) message\(total == 1 ? "" : "s")"
	}

	// MARK: Listing (local store reads; the core keeps it current)

	/// The core folder that backs the sidebar item, or nil for items derived in memory.
	private var folder: Folder? {
		switch sidebar {
		case .allInboxes: scopedFolder("inbox")
		case .allDrafts: scopedFolder("drafts")
		case .allSent: scopedFolder("sent")
		case .allJunk: scopedFolder("junk")
		case .allTrash: scopedFolder("trash")
		case .allArchive: scopedFolder("archive")
		case .flagged: scopeInbox == nil ? .starred : nil
		case .mailbox(let id): .mailbox(id: id)
		case .vips, .remindMe, .smartToday, .customTab: nil
		}
	}

	private func matchesSidebar(_ m: MessageSummary) -> Bool {
		switch sidebar {
		case .allInboxes: role(of: m) == "inbox" && inScope(m)
		case .allDrafts: role(of: m) == "drafts" && inScope(m)
		case .allSent: role(of: m) == "sent" && inScope(m)
		case .allJunk: role(of: m) == "junk" && inScope(m)
		case .allTrash: role(of: m) == "trash" && inScope(m)
		case .allArchive: role(of: m) == "archive" && inScope(m)
		case .flagged: m.flagged && inScope(m)
		case .mailbox(let id): m.mailboxId == id
		case .vips: vips.contains(m.fromEmail.lowercased()) && inScope(m)
		case .remindMe: reminders[m.id] != nil && inScope(m)
		case .smartToday: role(of: m) == "inbox" && CustomTab.today.matches(m) && inScope(m)
		case .customTab(let id): role(of: m) == "inbox" && inScope(m) && (customTab(id)?.matches(m) ?? false)
		}
	}

	// MARK: Search

	/// What the server found for a search, kept beside the stored mail it was found beyond.
	@ObservationIgnored private var serverHits: (query: String, list: [MessageSummary])?
	@ObservationIgnored private var searchTask: Task<Void, Never>?
	@ObservationIgnored private var serverSearchTask: Task<Void, Never>?
	/// The server is being asked about the search in the box.
	private(set) var isSearchingServer = false

	/// The search box changed. Stored mail is searched at once, as the keystroke lands (several in
	/// one turn of the run loop make one search); the server is asked when typing pauses, and only
	/// when what is stored here does not already fill a screen.
	func searchChanged() {
		searchTask?.cancel()
		serverSearchTask?.cancel()
		let q = searchText.trimmingCharacters(in: .whitespaces)
		if serverHits?.query != q { serverHits = nil }
		if q.isEmpty { isSearchingServer = false }
		searchTask = Task { [weak self] in
			await Task.yield()
			guard let self, !Task.isCancelled else { return }
			self.reload()
			guard q.count >= 3, self.activeView == nil, self.messages.count < 50, let core = self.core else {
				self.isSearchingServer = false
				return
			}
			self.isSearchingServer = false
			self.serverSearchTask = Task { [weak self] in
				try? await Task.sleep(for: .milliseconds(450))
				guard let self, !Task.isCancelled else { return }
				let id = self.accountID
				self.isSearchingServer = true
				let found = try? await core.searchServer(accountId: id, query: q, limit: 50)
				guard !Task.isCancelled, self.accountID == id,
					  self.searchText.trimmingCharacters(in: .whitespaces) == q else { return }
				self.isSearchingServer = false
				if let found, !found.isEmpty {
					self.serverHits = (q, found)
					self.invalidateCaches()
					self.reload()
				}
			}
		}
	}

	func reload() {
		guard let core, account != nil else { return }
		resetOlderIfListChanged()
		if activeView != nil { reloadView(); return }
		let id = accountID
		let q = searchText.trimmingCharacters(in: .whitespaces)
		if q.isEmpty, serverHits != nil { serverHits = nil }
		var list: [MessageSummary]
		var count: Int?
		do {
			if !q.isEmpty {
				list = try core.search(accountId: id, query: q, limit: 300).filter(matchesSidebar)
				// What the server found beyond what is stored here follows, newest first with the rest.
				if let hits = serverHits, hits.query == q {
					let have = Set(list.map(\.id))
					list += hits.list.filter { !have.contains($0.id) && matchesSidebar($0) }
					list.sort { $0.receivedAt > $1.receivedAt }
				}
			} else if sidebar == .remindMe {
				list = reminders.keys.compactMap { try? core.messageSummary(accountId: id, messageId: $0) }.filter(inScope).sorted { $0.receivedAt > $1.receivedAt }
			} else if let folder, !unreadOnly {
				let page = try fetch(id, folder, limit: UInt32(pageLimit))
				list = page.list
				count = page.count
			} else {
				// Match the full local folder and retain one page for display.
				let source = folder ?? (sidebar == .flagged ? .starred : scopedFolder("inbox"))
				var allowed: [String: Set<String>] = [:]
				if let scope = scopeInbox { allowed[id] = Set(mailboxes.filter { $0.parentId == scope.id }.map(\.id)) }
				filteredList([OlderSource(account: id, folder: source)], allowed: allowed, tagged: false)
				return
			}
		} catch {
			banner = describe(error)
			return
		}
		if unreadOnly { list = list.filter { !$0.seen } }
		list = keepingOpened(list)
		if messages != list { messages = list }
		let newTotal = count ?? list.count
		if total != newTotal { total = newTotal }
		// Reminders refer to specific messages. Search has its own server request.
		let source = folder ?? (sidebar == .flagged ? .starred : scopedFolder("inbox"))
		setOlderSources(q.isEmpty && sidebar != .remindMe ? [OlderSource(account: id, folder: source)] : [])
	}

	// MARK: Opened mail stays listed

	/// Unread mail opened from the list, as it was listed (unread), by the id it is listed under.
	@ObservationIgnored private var opened: [String: MessageSummary] = [:]
	@ObservationIgnored private var openedContext = ""

	/// What the list is of: the same context keeps the opened mail, any other forgets it.
	private var listContext: String {
		"\(sidebar)|\(activeViewID ?? "")|\(scopeID ?? "")|\(String(describing: focus))|\(account?.id ?? "")|\(searchText)|\(unreadOnly)"
	}

	/// A list of unread mail (Today, a tab with an unread rule, the unread filter) would lose a message
	/// the moment it is read, and the reader with it. So mail opened from the list stays in it, as it
	/// was, until the list is of something else or is opened again. Mail that left for another reason
	/// (moved, archived, deleted) stays gone.
	private func keepingOpened(_ list: [MessageSummary]) -> [MessageSummary] {
		let context = listContext
		if context != openedContext { opened.removeAll(); openedContext = context }
		guard !opened.isEmpty, let core else { return list }
		var list = list
		let listed = Set(list.map(\.id))
		for (id, old) in opened {
			let (account, raw) = owner(of: id)
			guard !listed.contains(id), let now = try? core.messageSummary(accountId: account, messageId: raw),
				  now.seen, now.mailboxId == old.mailboxId else { opened[id] = nil; continue }
			// Shown as it is now (read), so the row loses its unread mark but stays where it was.
			var kept = now
			kept.id = id
			list.insert(kept, at: list.firstIndex { $0.receivedAt < old.receivedAt } ?? list.count)
		}
		return list
	}

	/// The view lists what "Sentlu Inboxes" does, across its inboxes: the same sidebar item, read from
	/// each account's local store through the shared list cache, merged newest first. Each message id
	/// carries its account (`ViewMessageID`).
	private func reloadView() {
		guard let view = loadView else { return }
		let q = searchText.trimmingCharacters(in: .whitespaces)
		let item = sidebar

		/// Whether `box` of `account` is inside one of the view's inboxes.
		func inView(_ account: String, _ box: Mailbox) -> Bool { Self.isMember(box, of: account, in: view) }
		func matches(_ account: String, _ m: MessageSummary) -> Bool {
			guard let box = mailboxes(of: account).first(where: { $0.id == m.mailboxId }), inView(account, box) else { return false }
			switch item {
			case .allInboxes: return box.role == "inbox"
			case .allDrafts: return box.role == "drafts"
			case .allSent: return box.role == "sent"
			case .allJunk: return box.role == "junk"
			case .allTrash: return box.role == "trash"
			case .allArchive: return box.role == "archive"
			case .flagged: return m.flagged
			case .smartToday: return box.role == "inbox" && CustomTab.today.matches(m)
			case .customTab(let id): return box.role == "inbox" && (customTab(id)?.matches(m) ?? false)
			case .mailbox(let id): return ViewMessageID.split(id).message == m.mailboxId
			case .vips, .remindMe: return false
			}
		}

		let role: String? = switch item {
		case .allInboxes: "inbox"
		case .allDrafts: "drafts"
		case .allSent: "sent"
		case .allJunk: "junk"
		case .allTrash: "trash"
		case .allArchive: "archive"
		default: nil
		}
		// A derived view filters each member’s local folder before merging the results.
		var paged: [(account: String, folder: Folder)] = []
		var scanned: [(account: String, folder: Folder)] = []
		for account in view.accountIDs where accountList.contains(where: { $0.id == account }) {
			switch item {
			case .flagged: scanned.append((account, .starred))
			case .smartToday, .customTab, .vips, .remindMe:
				for box in mailboxes(of: account) where box.role == "inbox" && inView(account, box) { scanned.append((account, .mailbox(id: box.id))) }
			case .mailbox(let id):
				let parts = ViewMessageID.split(id)
				if parts.account == account { paged.append((account, .mailbox(id: parts.message))) }
			default:
				for box in mailboxes(of: account) where box.role == role && inView(account, box) { paged.append((account, .mailbox(id: box.id))) }
			}
		}

		let filtered = !q.isEmpty || unreadOnly || !scanned.isEmpty
		if filtered, q.isEmpty {
			let allowed = Dictionary(uniqueKeysWithValues: Set(view.accountIDs).map { id in
				(id, Set(mailboxes(of: id).filter { inView(id, $0) }.map(\.id)))
			})
			filteredList((paged + scanned).map { OlderSource(account: $0.account, folder: $0.folder) }, allowed: allowed, tagged: true)
			return
		}
		var list: [MessageSummary] = []
		var count = 0
		do {
			if !q.isEmpty, let core {
				for account in view.accountIDs where accountList.contains(where: { $0.id == account }) {
					list += try core.search(accountId: account, query: q, limit: 300).filter { matches(account, $0) }.map { tag($0, account) }
				}
			} else {
				for source in paged {
					let page = try fetch(source.account, source.folder, limit: UInt32(pageLimit))
					list += page.list.map { tag($0, source.account) }
					count += page.count
				}
			}
		} catch {
			banner = describe(error)
			return
		}
		if unreadOnly { list = list.filter { !$0.seen } }
		list.sort { $0.receivedAt > $1.receivedAt }
		if q.isEmpty { list = Array(list.prefix(pageLimit)) }
		list = keepingOpened(list)
		if messages != list { messages = list }
		let newTotal = q.isEmpty ? count : list.count
		if total != newTotal { total = newTotal }
		setOlderSources(!q.isEmpty ? [] : (paged + scanned).map { OlderSource(account: $0.account, folder: $0.folder) })
	}

	private func filteredList(_ sources: [OlderSource], allowed: [String: Set<String>], tagged: Bool) {
		guard let core else { return }
		let context = listContext
		let key = "\(context)|\(pageLimit)|\(mailRevision)"
		guard filterKey != key else { return }
		filterTask?.cancel()
		filterKey = key
		filtering = true
		let tab: CustomTab?
		switch sidebar {
		case .smartToday: tab = .today
		case .customTab(let id): tab = customTab(id)
		default: tab = nil
		}
		let vip = sidebar == .vips ? vips : nil
		let unread = unreadOnly, limit = pageLimit, now = Date.now
		filterTask = Task.detached(priority: .userInitiated) { [weak self] in
			do {
				var rows: [MessageSummary] = []
				var count = 0
				for source in sources {
					try Task.checkCancellation()
					let boxes = allowed[source.account]
					let page = try Self.scan(core, source.account, source.folder, retain: limit) { message in
						(!unread || !message.seen) && (boxes?.contains(message.mailboxId) ?? true)
							&& (vip?.contains(message.fromEmail.lowercased()) ?? true) && (tab?.matches(message, now: now) ?? true)
					}
					rows += page.rows.map { item in
						var row = item
						if tagged { row.id = ViewMessageID.make(account: source.account, message: item.id) }
						return row
					}
					count += page.count
				}
				let page = Array(rows.sorted { $0.receivedAt > $1.receivedAt }.prefix(limit))
				try Task.checkCancellation()
				await self?.finishFilter(key: key, page: page, count: count, sources: sources)
			} catch {
				guard !Task.isCancelled else { return }
				await self?.failFilter(key: key, error: error)
			}
		}
	}

	private func finishFilter(key: String, page: [MessageSummary], count: Int, sources: [OlderSource]) {
		guard filterKey == key, !Task.isCancelled else { return }
		filtering = false
		let list = keepingOpened(page)
		if messages != list { messages = list }
		if total != count { total = count }
		setOlderSources(sources)
		recoverSelection()
	}

	private func failFilter(key: String, error: Error) {
		guard filterKey == key, !Task.isCancelled else { return }
		filterKey = nil; filtering = false
		banner = describe(error)
	}

	private func tag(_ message: MessageSummary, _ account: String) -> MessageSummary {
		var tagged = message
		tagged.id = ViewMessageID.make(account: account, message: message.id)
		return tagged
	}

	// MARK: Local reads, shared

	/// What the local store returned for a folder, kept until mail changes. Every list (an inbox on its
	/// own, an inbox view, the sidebar counts) reads through these, so a folder already read for one is
	/// not read again for another. Nothing here touches the network: syncing fills the store.
	@ObservationIgnored private var listCache: [String: (limit: UInt32, list: [MessageSummary], count: Int)] = [:]
	@ObservationIgnored private var mailboxCache: [String: [Mailbox]] = [:]

	private func invalidateCaches() {
		mailRevision += 1
		dropCaches()
	}

	private func dropCaches() {
		filterTask?.cancel(); filterKey = nil; filtering = false
		countJobs.values.forEach { $0.cancel() }; countJobs.removeAll()
		tabCounts.removeAll()
		listCache.removeAll()
		mailboxCache.removeAll()
	}

	private struct PendingRefresh {
		var mailboxes = false
		var list = false
		var names = false
		/// Accounts whose inbox goes to the notifier, after the mailboxes are read again.
		var newMail: Set<String> = []
	}
	/// What the next coalesced refresh re-reads; nil when none is scheduled.
	@ObservationIgnored private var pendingRefresh: PendingRefresh?

	/// Core events come in bursts (a sync reports mailboxes, then messages, then its end, for each
	/// account), and each one used to re-read the store on the main thread and redraw the list and
	/// sidebar. Caches are dropped at once, so direct reads stay current; the re-reads and the
	/// sidebar's recount (`mailRevision`) run once for the whole burst.
	private func scheduleRefresh(mailboxes: Bool = false, list: Bool = false, names: Bool = false, newMailOf account: String? = nil) {
		let interruptedFilter = filtering
		dropCaches()
		let scheduled = pendingRefresh != nil
		var pending = pendingRefresh ?? PendingRefresh()
		pending.mailboxes = pending.mailboxes || mailboxes
		pending.list = pending.list || list || interruptedFilter
		pending.names = pending.names || names
		if let account { pending.newMail.insert(account) }
		pendingRefresh = pending
		guard !scheduled else { return }
		Task { [weak self] in
			try? await Task.sleep(for: .milliseconds(50))
			guard let self, let pending = self.pendingRefresh else { return }
			self.pendingRefresh = nil
			self.mailRevision += 1
			if pending.mailboxes { self.refreshMailboxes() }
			if pending.names, let current = self.account { self.loadNames(for: current) }
			for id in pending.newMail { self.checkNewMail(accountID: id) }
			if pending.list { self.reload() }
		}
	}

	private func scan(_ account: String, _ folder: Folder, retain: Int,
					  matches: (MessageSummary) -> Bool) throws -> (rows: [MessageSummary], count: Int) {
		guard let core else { return ([], 0) }
		return try Self.scan(core, account, folder, retain: retain, matches: matches)
	}

	private nonisolated static func scan(_ core: MailCore, _ account: String, _ folder: Folder, retain: Int,
										 matches: (MessageSummary) -> Bool) throws -> (rows: [MessageSummary], count: Int) {
		let count = Int(try core.messageCount(accountId: account, folder: folder))
		return try MailPaging.scan(stored: count, retain: retain, read: {
			try Task.checkCancellation()
			return try core.messages(accountId: account, folder: folder, offset: $0, limit: $1)
		}, matches: matches)
	}

	private func fetch(_ accountID: String, _ folder: Folder, limit: UInt32) throws -> (list: [MessageSummary], count: Int) {
		guard let core else { return ([], 0) }
		let key = "\(accountID)|\(folder)"
		if let hit = listCache[key], hit.limit >= limit { return (Array(hit.list.prefix(Int(limit))), hit.count) }
		let count = Int(try core.messageCount(accountId: accountID, folder: folder))
		var list = listCache[key]?.list ?? []
		let wanted = min(count, Int(limit))
		let next = try MailPaging.scan(stored: wanted, retain: wanted, from: list.count,
			read: { try core.messages(accountId: accountID, folder: folder, offset: $0, limit: $1) }, matches: { _ in true })
		list += next.rows
		listCache[key] = (limit, list, count)
		return (list, count)
	}

	/// Any saved account's mailboxes: the account in view from memory, the others from the store once.
	func mailboxes(of accountID: String) -> [Mailbox] {
		guard !lockedAccounts.contains(accountID) else { return [] }
		if accountID == account?.id { return mailboxes }
		if let cached = mailboxCache[accountID] { return cached }
		let loaded = overlayingFolderChanges((try? core?.mailboxes(accountId: accountID)) ?? [], accountID: accountID)
		mailboxCache[accountID] = loaded
		return loaded
	}

	// MARK: Loading older mail

	/// A folder the list pages through, in one account.
	struct OlderSource: Sendable {
		var account: String
		var folder: Folder
	}

	/// Where older mail for the list in view can come from once the local store runs out. Empty for
	/// lists worked out in memory (search, filters, smart lists), which have nothing to page.
	private(set) var olderSources: [OlderSource] = []
	/// Older mail is being read in from the server.
	private(set) var isLoadingMore = false
	/// The server had nothing older for this list.
	private(set) var reachedEnd = false
	/// The last attempt to read older mail failed; it is tried again only when asked (Retry).
	private(set) var loadMoreFailed = false
	/// The list the state above belongs to (`listContext`); another list starts it over.
	@ObservationIgnored private var olderContext = ""

	/// Whether there is more of the list to show: further down the local store, or on the server.
	var canLoadMore: Bool { messages.count < total || (!reachedEnd && !olderSources.isEmpty) }

	/// The list is empty for now but mail is on its way, so it shows placeholder rows, not "No Messages".
	var needsManualOlder: Bool {
		guard searchText.isEmpty, !reachedEnd, !olderSources.isEmpty else { return false }
		return unreadOnly || folder == nil || sidebar == .flagged
	}
	var isAwaitingMail: Bool { messages.isEmpty && (filtering || isSyncing || isLoadingMore || (canLoadMore && !loadMoreFailed && !needsManualOlder)) }

	/// Starts the older-mail state over when the list is of something else.
	private func resetOlderIfListChanged() {
		let context = listContext
		guard context != olderContext else { return }
		filterTask?.cancel(); filterKey = nil; filtering = false
		olderContext = context
		messages = []; total = 0; olderSources = []
		olderTask?.cancel(); olderTask = nil
		isLoadingMore = false; reachedEnd = false; loadMoreFailed = false
	}

	/// How many messages the server says a folder holds, when the mailboxes say.
	private func serverTotal(_ source: OlderSource) -> Int? {
		let boxes = mailboxes(of: source.account)
		switch source.folder {
		case .mailbox(let id): return boxes.first { $0.id == id }.map { Int($0.totalEmails) }
		case .role(let role): return boxes.filter { $0.role == role }.reduce(0) { $0 + Int($1.totalEmails) }
		case .starred: return nil
		}
	}

	/// Sets where older mail comes from after a reload, leaving out folders the store already holds
	/// in full, and fetches at once when the list came up empty.
	private func setOlderSources(_ sources: [OlderSource]) {
		olderSources = sources.filter { source in
			guard let server = serverTotal(source) else { return true }
			let local = (try? fetch(source.account, source.folder, limit: 1).count) ?? 0
			return local < server
		}
		if messages.isEmpty && !needsManualOlder { Task { [weak self] in self?.fetchOlder() } }
	}

	/// Keeps the list ahead of the reader, given how many listed rows are below the viewport and how
	/// many rows a screen holds. The next local page is added while a couple of screens are left, which
	/// is instant. Older mail is asked of the server sooner, while several screens of local mail are
	/// still unread, because some servers take seconds to answer.
	func loadMore(rowsBelow: Int, screenRows: Int) {
		guard !filtering else { return }
		let screen = max(screenRows, 1)
		let localBelow = rowsBelow + (total - messages.count)
		if rowsBelow < 2 * screen, messages.count < total {
			// Geometric, so a store holding thousands of messages is not re-read in many small steps.
			pageLimit += max(pageSize, pageLimit / 2)
			reload()
		}
		if localBelow < 4 * screen, !needsManualOlder { fetchOlder() }
	}

	/// Reads older mail of every source from the server in the background. The list grows from the
	/// store as it is scrolled; the spinner below the last row shows only if the reader gets there first.
	private func fetchOlder() {
		guard let core, !isLoadingMore, !reachedEnd, !loadMoreFailed, !olderSources.isEmpty else { return }
		let sources = olderSources, context = listContext
		let before = sources.reduce(0) { $0 + Int((try? core.messageCount(accountId: $1.account, folder: $1.folder)) ?? 0) }
		isLoadingMore = true
		olderTask = Task { [weak self] in
			// Sources in different accounts don't wait on each other.
			let results = await withTaskGroup(of: UInt32?.self) { group in
				for source in sources {
					group.addTask { try? await core.fetchOlder(accountId: source.account, folder: source.folder) }
				}
				return await group.reduce(into: [UInt32?]()) { $0.append($1) }
			}
			guard let self, !Task.isCancelled, self.olderContext == context else { return }
			let fetched = results.reduce(0) { $0 + ($1 ?? 0) }
			self.olderTask = nil
			self.isLoadingMore = false
			if fetched > 0 {
				self.invalidateCaches()
				self.reload()
				// Rows the store already held: nothing older came, so don't ask again.
				let after = sources.reduce(0) { $0 + Int((try? core.messageCount(accountId: $1.account, folder: $1.folder)) ?? 0) }
				if after <= before { self.reachedEnd = true }
			} else if results.contains(where: { $0 == nil }) {
				self.loadMoreFailed = true
			} else {
				self.reachedEnd = true
			}
		}
	}

	/// Tries again after reading older mail failed.
	func retryLoadMore() {
		loadMoreFailed = false
		fetchOlder()
	}

	func sidebarChanged() {
		pageLimit = pageSize
		reload()
	}

	/// Re-derives `adaptColors` for the selected sender: their own choice, else the Settings default.
	func refreshAdaptColors() {
		adaptColors = MessageAppearance.adapts(sender: selectedMessage?.fromEmail ?? "")
	}

	func toggleAdaptColors() {
		adaptColors.toggle()
		if let sender = selectedMessage?.fromEmail { MessageAppearance.setAdapts(adaptColors, sender: sender) }
	}

	var selectedMessage: MessageSummary? {
		guard let selectedID else { return nil }
		if let listed = messages.first(where: { $0.id == selectedID }) { return listed }
		// An older delivered notification can open mail beyond the first page of the list.
		return notificationSelection?.id == selectedID ? notificationSelection : nil
	}

	/// Whether Reply All would reach anyone beyond Reply: the reply target (Reply-To, else the
	/// sender) and every To/Cc recipient, less this account's own addresses, come to more than one.
	/// False until the body has loaded.
	var canReplyAll: Bool {
		guard let detail, detail.summary.id == selectedID else { return false }
		let mine = Set(identities(forAccount: owner(of: detail.summary.id).account).map { $0.email.lowercased() })
		let target = detail.replyTo.isEmpty ? [detail.summary.fromEmail] : detail.replyTo.map(\.email)
		let everyone = target + (detail.to + detail.cc).map(\.email)
		return Set(everyone.map { $0.lowercased() }).subtracting(mine).count > 1
	}

	// MARK: Selection and body

	static let bodyPrefetchLimit = 6

	var bodyPrefetchContext: String? {
		phase == .ready && settingsPage == nil && !isAwaitingMail ? listContext : nil
	}

	/// Warms the cache for a settled viewport. Leaving the list or scrolling away stops the queue.
	func prefetchBodies(_ visibleIDs: [String], in context: String?) async {
		guard !visibleIDs.isEmpty, let context, let core else { return }
		do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
		for id in visibleIDs.prefix(Self.bodyPrefetchLimit) {
			if let detailTask { await detailTask.value }
			while let inFlight = bodyPrefetch {
				guard !Task.isCancelled, context == bodyPrefetchContext else { return }
				_ = await inFlight.task.value
			}
			guard !Task.isCancelled, context == bodyPrefetchContext else { return }
			guard id != selectedID, let message = messages.first(where: { $0.id == id }),
				  !["drafts", "junk", "trash"].contains(role(of: message)) else { continue }
			let (acct, raw) = owner(of: id)
			guard !lockedAccounts.contains(acct), realtime.canReach(acct) else { continue }
			let key = qualifiedID(id)
			let now = ContinuousClock.now
			guard !removingAccounts.contains(acct), bodyLoads[key] == nil,
				  recentBodyPrefetches[key].map({ $0.duration(to: now) >= .seconds(60) }) ?? true else { continue }
			// Keep one speculative fetch at a time, including after the viewport changes.
			if recentBodyPrefetches.count >= 128, let oldest = recentBodyPrefetches.min(by: { $0.value < $1.value }) {
				recentBodyPrefetches.removeValue(forKey: oldest.key)
			}
			recentBodyPrefetches[key] = now
			let task = Task(priority: .utility) { [weak self] in
				defer { self?.bodyPrefetch = nil }
				guard !Task.isCancelled else { return nil as MessageDetail? }
				return try? await core.prefetchMessage(accountId: acct, messageId: raw)
			}
			bodyPrefetch = (key, task)
			_ = await task.value
		}
	}

	private func loadSelectedBody(_ id: String, account: String, core: MailCore) async throws -> MessageDetail {
		let key = ViewMessageID.make(account: account, message: id)
		if let prefetch = bodyPrefetch, prefetch.key == key, let body = await prefetch.task.value, !prefetch.task.isCancelled {
			return body
		}
		try Task.checkCancellation()
		if let load = bodyLoads[key] { return try await load.value }
		if recentBodyPrefetches[key] != nil, let cached = try? core.cachedMessage(accountId: account, messageId: id) { return cached }
		let load = Task { [weak self] in
			defer { self?.bodyLoads.removeValue(forKey: key) }
			return try await core.loadMessage(accountId: account, messageId: id)
		}
		bodyLoads[key] = load
		return try await load.value
	}

	func select(_ id: String?, notification: MessageSummary? = nil) {
		multiSelection = []
		guard id != selectedID else { return }
		notificationSelection = notification
		selectedID = id
		detail = nil
		refreshAdaptColors()
		detailTask?.cancel()
		markReadTask?.cancel()
		guard let id, let core else { return }
		let (acct, raw) = owner(of: id)
		guard !lockedAccounts.contains(acct) else { selectedID = nil; return }
		if let m = selectedMessage, !m.seen {
			if openedContext != listContext { opened.removeAll(); openedContext = listContext }
			opened[id] = m
			scheduleMarkRead(id)
		}
		if let cached = try? core.cachedMessage(accountId: acct, messageId: raw) { detail = Self.tagged(cached, id: id); return }
		detailTask = Task { [weak self] in
			do {
				guard let d = try await self?.loadSelectedBody(raw, account: acct, core: core) else { return }
				if !Task.isCancelled, self?.lockedAccounts.contains(acct) == false, self?.selectedID == id,
				   self?.owner(of: id).account == acct { self?.detail = Self.tagged(d, id: id) }
			} catch { if !Task.isCancelled { self?.banner = describe(error) } }
		}
	}

	// MARK: Multiple selection

	/// Shift click: everything between the anchor and `id`.
	func extendSelection(to id: String) {
		guard let anchor = selectedID, let from = messages.firstIndex(where: { $0.id == anchor }),
			  let to = messages.firstIndex(where: { $0.id == id }) else { select(id); return }
		let range = messages[min(from, to)...max(from, to)].map(\.id)
		if range.count < 2 { select(id); return }
		multiSelection = Set(range)
	}

	/// Command click: adds `id` to the picked messages, or takes it out.
	func toggleSelection(of id: String) {
		var picked = multiSelection.isEmpty ? Set(selectedID.map { [$0] } ?? []) : multiSelection
		if picked.contains(id) { picked.remove(id) } else { picked.insert(id) }
		switch picked.count {
		case 0: select(nil)
		case 1: select(picked.first)
		default: multiSelection = picked
		}
	}

	/// The messages an action from the list applies to: the picked ones when `id` is among them.
	func actionIDs(for id: String) -> [String] {
		multiSelection.contains(id) ? messages.map(\.id).filter(multiSelection.contains) : [id]
	}

	// User edits keep only the property they changed. Undoing a move preserves later read/flag changes.
	private enum MessageValue: Hashable {
		case mailbox(String), seen(Bool), flagged(Bool)
		func value(in summary: MessageSummary) -> Self {
			switch self {
			case .mailbox: .mailbox(summary.mailboxId)
			case .seen: .seen(summary.seen)
			case .flagged: .flagged(summary.flagged)
			}
		}
	}

	private struct MailEdit {
		let account: String
		let rawID: String
		let before: MessageValue
		let after: MessageValue
		var inverse: Self { Self(account: account, rawID: rawID, before: after, after: before) }
	}

	private struct EditGroup: Hashable {
		let account: String
		let value: MessageValue
	}

	private func edit(_ ids: [String], named name: String, undoable: Bool = true,
					  destination: (String, MessageSummary) -> MessageValue?) {
		guard let core else { return }
		var edits: [MailEdit] = []
		do {
			for id in Set(ids) {
				let (account, raw) = owner(of: id)
				guard let summary = try core.messageSummary(accountId: account, messageId: raw),
					  let after = destination(account, summary) else { continue }
				let before = after.value(in: summary)
				if before != after { edits.append(MailEdit(account: account, rawID: summary.id, before: before, after: after)) }
			}
		} catch { banner = describe(error); return }
		apply(edits, named: name, manager: undoable ? mailUndoManager : nil)
	}

	private func apply(_ edits: [MailEdit], named name: String, manager: UndoManager?, verifyPriorValue: Bool = false) {
		guard let core, !edits.isEmpty else { return }
		let groups = Dictionary(grouping: edits) { EditGroup(account: $0.account, value: $0.after) }
		var completed: [MailEdit] = []
		for (group, candidates) in groups {
			guard accountList.contains(where: { $0.id == group.account }), !removingAccounts.contains(group.account) else { continue }
			do {
				let changes = try candidates.compactMap { item -> MailEdit? in
					guard verifyPriorValue else { return item }
					guard let current = try core.messageSummary(accountId: item.account, messageId: item.rawID),
						  item.before.value(in: current) == item.before else { return nil }
					return MailEdit(account: item.account, rawID: current.id, before: item.before, after: item.after)
				}
				guard !changes.isEmpty else { continue }
				let raw = changes.map(\.rawID)
				switch group.value {
				case .mailbox(let target):
					guard mailboxes(of: group.account).contains(where: { $0.id == target }) else { continue }
					_ = try core.moveMessages(accountId: group.account, messageIds: raw, target: .mailbox(id: target))
				case .seen(let read):
					if !read, let selectedID {
						let selected = owner(of: selectedID)
						if group.account == selected.account, raw.contains(selected.message) { markReadTask?.cancel() }
					}
					try core.setSeen(accountId: group.account, messageIds: raw, seen: read)
					if read { for id in raw { notifier.clear(accountID: group.account, messageID: id) } }
				case .flagged(let on): try core.setFlagged(accountId: group.account, messageIds: raw, flagged: on)
				}
				completed += changes
			} catch { banner = describe(error) }
		}
		guard !completed.isEmpty else { return }
		if let manager {
			let undo = completed.map(\.inverse)
			manager.registerUndo(withTarget: self) { [weak manager] store in
				store.apply(undo, named: name, manager: manager, verifyPriorValue: true)
			}
			manager.setActionName(name)
		}
		refreshAfterEdit(affected: Set(completed.map { ViewMessageID.make(account: $0.account, message: $0.rawID) }))
	}

	private func refreshAfterEdit(affected: Set<String>) {
		if let anchor = selectedID, let i = messages.firstIndex(where: { $0.id == anchor }), affected.contains(qualifiedID(anchor)) {
			let candidates = (Array(messages.suffix(from: i + 1)) + messages.prefix(i).reversed())
				.map(\.id).filter { !affected.contains(qualifiedID($0)) }
			selectionRecovery = (anchor, candidates)
		}
		if let hits = serverHits {
			serverHits = (hits.query, hits.list.filter { !affected.contains(qualifiedID($0.id)) })
		}
		invalidateCaches()
		reload()
		if !filtering { recoverSelection() }
		refreshMailboxes()
	}

	private func recoverSelection() {
		guard selectionRecovery != nil || !multiSelection.isEmpty else { return }
		let visible = Set(messages.map(\.id))
		multiSelection.formIntersection(visible)
		guard let recovery = selectionRecovery else { return }
		selectionRecovery = nil
		guard selectedID == recovery.anchor else { return }
		if !visible.contains(recovery.anchor) { select(recovery.candidates.first(where: visible.contains) ?? messages.first?.id) }
	}

	static func destination(forRole role: String, source: Mailbox, in boxes: [Mailbox]) -> Mailbox? {
		let candidates = boxes.filter { $0.role == role }
		if let sibling = candidates.first(where: { $0.parentId == (source.parentId ?? source.id) }) { return sibling }
		return candidates.count == 1 && addressMailboxes(in: boxes).isEmpty ? candidates.first : nil
	}

	private func moveToRole(_ ids: [String], role: String, name: String) {
		edit(ids, named: name) { account, message in
			let boxes = mailboxes(of: account)
			guard let source = boxes.first(where: { $0.id == message.mailboxId }), source.role != role else { return nil }
			return Self.destination(forRole: role, source: source, in: boxes).map { .mailbox($0.id) }
		}
	}

	func moveToTrash(ids: [String]) { moveToRole(ids, role: "trash", name: "Move to Trash") }
	func archive(ids: [String]) { moveToRole(ids, role: "archive", name: "Archive") }
	func junk(ids: [String]) { moveToRole(ids, role: "junk", name: "Move to Spam") }

	struct TrashFolder: Identifiable, Hashable {
		let accountID: String
		let mailboxID: String
		let name: String
		var id: String { ViewMessageID.make(account: accountID, message: mailboxID) }
	}

	struct TrashDeletion {
		enum Action {
			case emptyFolder, emptyAll, deleteMessages

			var label: String {
				switch self {
				case .emptyFolder: "Empty Trash"
				case .emptyAll: "Empty All Trash"
				case .deleteMessages: "Delete Permanently"
				}
			}
		}

		struct Batch {
			let folder: TrashFolder
			let ids: [String]
		}

		let batches: [Batch]
		let action: Action
		var count: Int { batches.reduce(0) { $0 + $1.ids.count } }
		var folderNames: String { batches.map(\.folder.name).joined(separator: "\n") }
	}

	var trashConfirmation: TrashDeletion?
	private(set) var trashBusy = false

	/// Trash folders in the current scope, independent of the list's unread and search filters.
	var trashFolders: [TrashFolder] {
		switch sidebar {
		case .mailbox(let id):
			let key = ViewMessageID.split(id)
			let owner = key.account ?? accountID
			return mailboxes(of: owner).first { $0.id == key.message }
				.flatMap { trashFolder($0, accountID: owner) }.map { [$0] } ?? []
		case .allTrash:
			if let view = loadView {
				return view.accountIDs.flatMap { id in
					mailboxes(of: id).filter { Self.isMember($0, of: id, in: view) }.compactMap { trashFolder($0, accountID: id) }
				}
			}
			let scope = scopeInbox?.id
			return mailboxes.filter { scope == nil || $0.parentId == scope }
				.compactMap { trashFolder($0, accountID: accountID) }
		default:
			return []
		}
	}

	private func trashFolder(_ mailbox: Mailbox, accountID: String) -> TrashFolder? {
		guard mailbox.role == "trash", let owner = accountList.first(where: { $0.id == accountID }) else { return nil }
		let parent = mailboxes(of: accountID).first { $0.id == mailbox.parentId }
		let address = parent?.isAccount == true ? parent?.inboxEmail ?? owner.email : owner.email
		let name = parent?.isAccount == true ? parent.map(label) ?? accountName(owner) : accountName(owner)
		return TrashFolder(accountID: accountID, mailboxID: mailbox.id, name: name == address ? address : "\(name) (\(address))")
	}

	func prepareEmptyTrash(_ folders: [TrashFolder]) {
		let scope = Set(trashFolders.map(\.id))
		guard !trashBusy, trashConfirmation == nil, let core, let first = folders.first,
			  folders.allSatisfy({ scope.contains($0.id) }) else { return }
		trashBusy = true
		Task {
			defer { trashBusy = false }
			var batches: [TrashDeletion.Batch] = []
			for folder in folders {
				guard Set(trashFolders.map(\.id)) == scope else { return }
				do {
					let ids = try await core.trashMessageIds(accountId: folder.accountID, mailboxId: folder.mailboxID)
					batches.append(.init(folder: folder, ids: ids))
				} catch {
					if Set(trashFolders.map(\.id)) == scope {
						banner = "Couldn’t check Trash for \(folder.name). \(describe(error))"
					}
					return
				}
			}
			guard Set(trashFolders.map(\.id)) == scope else { return }
			let all = folders.count > 1
			let confirmation = TrashDeletion(batches: batches, action: all ? .emptyAll : .emptyFolder)
			if confirmation.count == 0 {
				showToast(all ? "All Trash folders are empty" : "Trash is empty", detail: all ? "" : first.name, icon: .trash)
			} else {
				trashConfirmation = confirmation
			}
		}
	}

	func trash(ids: [String]) {
		guard let core, !ids.isEmpty else { return }
		var folders: [TrashFolder] = []
		var messagesByFolder: [TrashFolder: [String]] = [:]
		for id in ids {
			let (account, raw) = owner(of: id)
			guard let message = try? core.messageSummary(accountId: account, messageId: raw),
				  let mailbox = mailboxes(of: account).first(where: { $0.id == message.mailboxId }),
				  let folder = trashFolder(mailbox, accountID: account) else {
				moveToTrash(ids: ids)
				return
			}
			if messagesByFolder[folder] == nil { folders.append(folder) }
			messagesByFolder[folder, default: []].append(message.id)
		}
		guard !trashBusy, trashConfirmation == nil else { return }
		trashConfirmation = TrashDeletion(
			batches: folders.map { .init(folder: $0, ids: messagesByFolder[$0, default: []]) }, action: .deleteMessages)
	}

	func confirmTrashDeletion(_ confirmation: TrashDeletion) {
		guard !trashBusy, let core else { return }
		trashConfirmation = nil
		trashBusy = true
		Task {
			var deleted = Set<String>()
			var accounts = Set<String>()
			defer {
				if !deleted.isEmpty { refreshAfterEdit(affected: deleted) }
				trashBusy = false
				for id in accounts { sync(accountID: id, core: core, quick: false) }
			}
			do {
				for batch in confirmation.batches where !batch.ids.isEmpty {
					let folder = batch.folder
					guard accountList.contains(where: { $0.id == folder.accountID }),
						  !removingAccounts.contains(folder.accountID) else { throw CoreError.InvalidInput(message: "This account is no longer signed in.") }
					accounts.insert(folder.accountID)
					let result = try await core.deleteFromTrash(accountId: folder.accountID, mailboxId: folder.mailboxID, messageIds: batch.ids)
					deleted.formUnion(result.deletedIds.map { ViewMessageID.make(account: folder.accountID, message: $0) })
					if let error = result.error { throw CoreError.Server(message: error) }
				}
				if deleted.count == confirmation.count {
					let title = deleted.count == 1 ? "Message deleted" : "\(deleted.count) messages deleted"
					let detail = confirmation.action == .emptyFolder ? confirmation.folderNames : ""
					showToast(title, detail: detail, icon: .trash)
				} else {
					banner = "Deleted \(deleted.count) of \(confirmation.count) messages. The rest are no longer in Trash."
				}
			} catch {
				let progress = deleted.isEmpty ? "" : " Deleted \(deleted.count) of \(confirmation.count) messages."
				banner = "Couldn’t finish deleting from Trash.\(progress) \(describe(error))"
			}
		}
	}

	func toggleFlag(ids: [String]) {
		let requested = Set(ids)
		let selected = messages.filter { requested.contains($0.id) }
		let flagged = !selected.allSatisfy(\.flagged)
		edit(ids, named: flagged ? "Flag" : "Remove Flag") { _, _ in .flagged(flagged) }
	}

	func toggleRead(ids: [String]) {
		let requested = Set(ids)
		let read = !messages.filter { requested.contains($0.id) }.allSatisfy(\.seen)
		changeRead(ids, read: read)
	}

	private func changeRead(_ ids: [String], read: Bool, undoable: Bool = true) {
		edit(ids, named: read ? "Mark as Read" : "Mark as Unread", undoable: undoable) { _, _ in .seen(read) }
	}

	func setRead(messageID: String, accountID: String, read: Bool) {
		changeRead([ViewMessageID.make(account: accountID, message: messageID)], read: read)
	}

	func applyLabel(ids: [String], to box: Mailbox) {
		guard let core, !Self.isPending(box), folderSupport(accountID: box.accountId)?.noun == "label" else { return }
		let owners = ids.map(owner(of:))
		guard !owners.isEmpty, owners.allSatisfy({ $0.account == box.accountId }) else { return }
		let manager = mailUndoManager
		Task {
			do {
				let changed = try await core.addGmailLabel(accountId: box.accountId, messageIds: owners.map(\.message), labelId: box.id)
				guard !changed.isEmpty, accountList.contains(where: { $0.id == box.accountId }) else { return }
				registerLabelInverse(ids: changed, box: box, enabled: false, manager: manager)
			} catch { banner = describe(error) }
		}
	}

	private func registerLabelInverse(ids: [String], box: Mailbox, enabled: Bool, manager: UndoManager?) {
		guard let manager else { return }
		manager.registerUndo(withTarget: self) { [weak manager] store in
			guard let core = store.core, store.accountList.contains(where: { $0.id == box.accountId }) else { return }
			do {
				try core.setGmailLabel(accountId: box.accountId, messageIds: ids, labelId: box.id, enabled: enabled)
				store.registerLabelInverse(ids: ids, box: box, enabled: !enabled, manager: manager)
			} catch { store.banner = describe(error) }
		}
		manager.setActionName("Apply Label")
	}

	func move(ids: [String], to box: Mailbox) {
		guard !Self.isPending(box) else { return }
		edit(ids, named: "Move Message") { account, message in
			guard account == box.accountId else { return nil }
			let boxes = mailboxes(of: account)
			guard let source = boxes.first(where: { $0.id == message.mailboxId }) else { return nil }
			let roots = Self.addressMailboxes(in: boxes)
			if !roots.isEmpty && (source.parentId ?? source.id) != (box.parentId ?? box.id) { return nil }
			return .mailbox(box.id)
		}
	}

	/// AI summaries by listed-message id, loaded from the core's database or just made.
	var summaries: [String: String] = [:]
	/// The message being summarized, and why the last attempt failed.
	var summarizingID: String?
	var summaryError: String?
	@ObservationIgnored private var summaryTask: Task<Void, Never>?

	func loadSavedSummary(for id: String) {
		summaryError = nil
		let (acct, raw) = owner(of: id)
		if let saved = (try? core?.aiSummary(accountId: acct, messageId: raw)) ?? nil { summaries[quickReplyKey(id)] = saved }
	}

	/// Summarizes the open message with the AI provider and saves the result with the message.
	func summarizeSelected() {
		guard summarizingID == nil, let detail, let id = selectedID, detail.summary.id == id, let client = ai.client else { return }
		summarizingID = id
		summaryError = nil
		let subject = detail.summary.subject, from = detail.summary.sender.formatted
		let text = PreviewText.plain(detail.html)
		let (acct, raw) = owner(of: id)
		let key = quickReplyKey(id)
		summaryTask = Task { [weak self] in
			do {
				let result = try await AISummarizer.summarize(client: client, subject: subject, from: from, text: text)
				guard !Task.isCancelled, self?.accountList.contains(where: { $0.id == acct }) == true else { return }
				try? self?.core?.saveAiSummary(accountId: acct, messageId: raw, text: result)
				self?.summaries[key] = result
			} catch { if Task.isCancelled { return }; self?.summaryError = error.localizedDescription }
			self?.summarizingID = nil
		}
	}

	/// Marks an opened message read as the Reading setting says: at once, after a delay, or never.
	private func scheduleMarkRead(_ id: String) {
		let delay = ReadingSettings.markReadDelay
		if delay == 0 { changeRead([id], read: true, undoable: false); return }
		guard delay > 0 else { return }
		markReadTask = Task { [weak self] in
			try? await Task.sleep(for: .seconds(delay))
			if !Task.isCancelled, self?.selectedID == id { self?.changeRead([id], read: true, undoable: false) }
		}
	}

	// MARK: Actions (the core applies locally at once and replays them to the server)

	func setRead(_ id: String, _ read: Bool) { changeRead([id], read: read) }
	func toggleFlag(_ id: String) { toggleFlag(ids: [id]) }
	func move(_ id: String, to box: Mailbox) { move(ids: [id], to: box) }
	func archive(_ id: String) { archive(ids: [id]) }
	func junk(_ id: String) { junk(ids: [id]) }
	func trash(_ id: String) { trash(ids: [id]) }

	// VIPs and reminders live on this Mac only; the server has no such concept.

	func toggleVIP(_ address: EmailAddress) {
		filterTask?.cancel(); filterKey = nil; filtering = false
		let e = address.email.lowercased()
		if vips.contains(e) { vips.remove(e) } else { vips.insert(e) }
		UserDefaults.standard.set(Array(vips), forKey: "vips.\(accountID)")
		if sidebar == .vips { reload() }
	}

	func isVIP(_ address: EmailAddress?) -> Bool { address.map { vips.contains($0.email.lowercased()) } ?? false }

	/// Senders blocked on this Mac: their mail is moved to Spam when blocked.
	private(set) var blockedSenders: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "blockedSenders") ?? [])

	/// Blocks `address` and moves its messages in the list to Spam.
	func block(_ address: EmailAddress, messageID: String) {
		let email = address.email.lowercased()
		blockedSenders.insert(email)
		UserDefaults.standard.set(Array(blockedSenders), forKey: "blockedSenders")
		let ids = messages.filter { $0.fromEmail.lowercased() == email && role(of: $0) != "junk" }.map(\.id)
		for id in ids where id != messageID { junk(id) }
		junk(messageID)
		banner = "Blocked \(address.display)"
	}

	func remind(_ id: String, at date: Date?) {
		reminders[id] = date
		if date == nil { reminders.removeValue(forKey: id) }
		UserDefaults.standard.set(reminders.mapValues(\.timeIntervalSince1970), forKey: "reminders.\(accountID)")
		if sidebar == .remindMe { reload() }
	}

	// MARK: Compose

	/// The message whose raw source is open in the Original Message popup.
	var original: MessageSummary?

	/// The raw message (headers and MIME body) and the cached file it came from. The core's
	/// attachment download takes `<message id>#raw` for this: the server's own blob on JMAP, a full
	/// fetch over IMAP.
	func loadOriginal(_ id: String) async throws -> (source: String, path: String) {
		guard let core else { throw CoreError.InvalidInput(message: "No account is open.") }
		let (acct, raw) = owner(of: id)
		let blob = Attachment(blobId: "\(raw)#raw", name: "original-\(raw).eml", mimeType: "message/rfc822", size: 0)
		let path = try await core.downloadAttachment(accountId: acct, attachment: blob)
		let data = try Data(contentsOf: URL(fileURLWithPath: path))
		return (String(decoding: data, as: UTF8.self), path)
	}

	/// Locally kept drafts can be reopened from Compose.
	var minimizedDrafts: [ComposeDraft] {
		let local = draftShelf?.list(accountID) ?? []
		let temporary = heldDrafts.filter { $0.accountID == accountID }
		let heldIDs = Set(temporary.map(\.id))
		return (temporary + local.filter { !heldIDs.contains($0.id) }).filter {
			!lockedAccounts.contains(composeAccount(for: $0))
		}
	}
	var minimizedDraft: ComposeDraft? { minimizedDrafts.first }

	func minimize(_ draft: ComposeDraft) {
		if keepDraft(draft, owner: draft.accountID ?? accountID) { compose = nil }
	}

	func refreshSignatures(_ id: String) async {
		guard let mailboxAccount = availableAccounts.first(where: { $0.id == id }) else { return }
		await profiles.refresh(mailboxAccount, force: true)
	}

	struct ComposeSender: Identifiable {
		let accountID: String
		let identity: Identity
		var id: String { ViewMessageID.make(account: accountID, message: identity.id) }
	}

	private func composeAccount(for draft: ComposeDraft) -> String {
		draft.senderAccountID ?? draft.accountID ?? accountID
	}

	func composeSenders(for draft: ComposeDraft) -> [ComposeSender] {
		_ = mailRevision
		let accountIDs = draft.senderAccountIDs ?? [draft.accountID ?? accountID]
		return accountIDs.filter { id in
			!lockedAccounts.contains(id) && !removingAccounts.contains(id) && accountList.contains { $0.id == id }
		}.flatMap { id in
			identities(forAccount: id).map { ComposeSender(accountID: id, identity: $0) }
		}
	}

	func composeSender(for draft: ComposeDraft) -> ComposeSender? {
		let id = composeAccount(for: draft)
		let senders = composeSenders(for: draft).filter { $0.accountID == id }
		if let selected = senders.first(where: { $0.identity.id == draft.identityID }) { return selected }
		// Legacy drafts can have a missing identity. An explicit choice must not silently change.
		return draft.senderAccountID == nil || draft.identityID == nil ? senders.first : nil
	}

	@discardableResult
	func chooseSender(_ sender: ComposeSender, for draft: inout ComposeDraft) -> Bool {
		guard composeSender(for: draft)?.id != sender.id,
			  composeSenders(for: draft).contains(where: { $0.id == sender.id }) else { return false }
		draft.senderAccountID = sender.accountID
		draft.identityID = sender.identity.id
		return true
	}

	func resumeDraft(_ id: UUID) {
		guard compose == nil else { focusComposeWindow(); return }
		guard let draft = minimizedDrafts.first(where: { $0.id == id }) else { return }
		compose = draft
	}

	func newMessage() {
		if compose != nil { focusComposeWindow(); return }
		var d = ComposeDraft()
		d.accountID = accountID
		let view = loadView
		d.senderAccountIDs = view?.accountIDs
		let preferredAccount = view == nil ? accountID : (focus?.accountID ?? accountID)
		let preferredInbox = view == nil ? scopeInbox?.id : focus?.inboxID
		let senders = composeSenders(for: d)
		let preferred = senders.filter { $0.accountID == preferredAccount }
		if let sender = preferredInbox.flatMap({ inbox in preferred.first { $0.identity.id.hasPrefix(inbox + "~") } })
			?? preferred.first ?? senders.first {
			d.identityID = sender.identity.id
			d.senderAccountID = sender.accountID
		}
		d.body = profiles.signatureHTML(composeAccount(for: d), identityID: d.identityID)
		d.automaticSignature = d.body
		compose = d
	}

	private func draft(from t: ComposeTemplate, title: String, accountID acct: String) -> ComposeDraft {
		var d = ComposeDraft()
		d.title = title
		d.accountID = acct
		d.identityID = t.identityId ?? identities(forAccount: acct).first?.id
		d.to = Addresses.format(t.to); d.cc = Addresses.format(t.cc); d.bcc = Addresses.format(t.bcc)
		d.subject = t.subject
		d.inReplyTo = t.inReplyTo
		d.references = t.references
		d.attachments = t.attachments
		d.replacesDraftID = t.replacesDraftId
		// A saved draft already carries the signature it was written with.
		if title == "Draft" || !t.bodyHtml.isEmpty { d.body = t.bodyHtml }
		else {
			d.body = profiles.signatureHTML(acct, identityID: d.identityID)
			d.automaticSignature = d.body
		}
		d.quotedHTML = t.quotedHtml
		return d
	}

	func reply(to id: String, all: Bool) { template(id, title: all ? "Reply All" : "Reply") { try await $0.composeTemplate(accountId: $1, messageId: $2, kind: all ? .replyAll : .reply) } }
	func forward(_ id: String) { template(id, title: "Forward") { try await $0.composeTemplate(accountId: $1, messageId: $2, kind: .forward) } }
	/// Opens a draft the assistant wrote as it was then, not as the saved draft is now.
	func openChatDraft(_ saved: ChatDraft) {
		guard !removingAccounts.contains(saved.accountID), availableAccounts.contains(where: { $0.id == saved.accountID }) else { return }
		guard compose == nil else { focusComposeWindow(); return }
		var d = ComposeDraft()
		d.title = saved.isReply ? "Reply" : "New Message"
		d.accountID = saved.accountID
		d.identityID = saved.identityID
		d.to = saved.to; d.cc = saved.cc; d.bcc = saved.bcc
		d.subject = saved.subject
		d.body = saved.bodyHTML
		d.quotedHTML = saved.quotedHTML
		d.inReplyTo = saved.inReplyTo
		d.references = saved.references
		// Sending removes the saved copy; one already replaced or deleted is ignored.
		d.replacesDraftID = saved.draftID
		compose = d
	}

	func editDraft(_ id: String, title: String = "Draft") { template(id, title: title) { try await $0.draftTemplate(accountId: $1, messageId: $2) } }

	/// An AI review succeeds only when the requested account's draft is actually on screen.
	func reviewDraft(_ id: String, accountID owner: String) async throws {
		func readyToOpen() throws -> Bool {
			guard phase == .ready, account?.id == owner, !lockedAccounts.contains(owner), !removingAccounts.contains(owner) else {
				throw CoreError.InvalidInput(message: "The account for this draft is no longer open.")
			}
			guard let compose else { return true }
			guard compose.accountID == owner, compose.replacesDraftID == id else {
				throw CoreError.InvalidInput(message: "Close the current message before reviewing another draft.")
			}
			focusComposeWindow()
			return false
		}
		guard try readyToOpen() else { return }
		guard let core else { throw CoreError.Storage(message: "The mail database is not available.") }
		let stored = try await core.draftTemplate(accountId: owner, messageId: id)
		guard try readyToOpen() else { return }
		guard let summary = try core.messageSummary(accountId: owner, messageId: id),
			  try core.mailboxes(accountId: owner).contains(where: { $0.id == summary.mailboxId && $0.role == "drafts" }) else {
			throw CoreError.InvalidInput(message: "This message is no longer in Drafts.")
		}
		compose = draft(from: stored, title: "Draft", accountID: owner)
	}

	private func template(_ id: String, title: String, _ make: @escaping (MailCore, String, String) async throws -> ComposeTemplate) {
		guard compose == nil else { focusComposeWindow(); return }
		guard let core else { return }
		let (acct, raw) = owner(of: id)
		Task {
			do {
				let template = try await make(core, acct, raw)
				if title != "Draft" { await refreshSignatures(acct) }
				guard !removingAccounts.contains(acct), availableAccounts.contains(where: { $0.id == acct }) else { return }
				guard compose == nil else { focusComposeWindow(); return }
				let result = draft(from: template, title: title, accountID: acct)
				if account?.id == acct || activeView?.accountIDs.contains(acct) == true { compose = result }
				else { keepDraft(result, owner: acct) }
			} catch { banner = describe(error) }
		}
	}

	private func outgoing(_ d: ComposeDraft) throws -> OutgoingMessage {
		if let invalid = d.invalidRecipient {
			throw CoreError.InvalidInput(message: "Check the address “\(invalid.value)” in \(invalid.field).")
		}
		guard let identity = composeSender(for: d)?.identity else {
			throw CoreError.InvalidInput(message: "This account has no address to send from.")
		}
		return OutgoingMessage(
			identityId: identity.id, to: Addresses.parse(d.to), cc: Addresses.parse(d.cc), bcc: Addresses.parse(d.bcc),
			subject: d.subject, html: Self.html(of: d), inReplyTo: d.inReplyTo, references: d.references,
			attachments: d.attachments, replacesDraftId: d.replacesDraftID)
	}

	/// The body, then the quoted original below it.
	private static func html(of d: ComposeDraft) -> String {
		let body = d.body.isEmpty ? "<div><br></div>" : d.body
		return d.quotedHTML.isEmpty ? body : body + "<br>" + d.quotedHTML
	}

	let templates = ComposeTemplates()

	/// Keep the editor and its original dirty state until the core owns the message and its files.
	func commit(_ draft: ComposeDraft, send: Bool, completion: ((Bool) -> Void)? = nil) throws {
		guard core != nil else { throw CoreError.Storage(message: "The mail database is not available.") }
		guard composerWrite == nil, compose?.id == draft.id else {
			throw CoreError.InvalidInput(message: "The composer is busy.")
		}
		if !send, draft.invalidRecipient != nil {
			// A server draft can only represent parsed addresses. Keep unfinished input verbatim.
			guard keepDraft(draft, owner: draft.accountID ?? accountID) else {
				throw CoreError.Storage(message: banner ?? "Could not save the draft on this Mac.")
			}
			closeComposer(draft.id)
			showToast("Draft saved on this Mac", detail: "Reopen it from Local Drafts next to Compose.", icon: .check)
			completion?(true)
			return
		}
		let message = try outgoing(draft)
		if send, message.to.isEmpty { throw CoreError.InvalidInput(message: "Add at least one valid recipient.") }
		let shelfOwner = draft.accountID ?? accountID
		let senderAccount = composeAccount(for: draft)
		compose = draft
		composerWrite = enqueue(message, accountID: senderAccount, send: send, onSuccess: { [self] _ in
			composerWrite = nil
			heldDrafts.removeAll { $0.id == draft.id }
			do { try draftShelf?.remove(draft.id, owner: shelfOwner) }
			catch { banner = "Message queued, but its local draft could not be removed." }
			closeComposer(draft.id)
			completion?(true)
		}) { [self] in
			composerWrite = nil
			if compose?.id == draft.id { failedComposerID = draft.id }
			completion?(false)
		}
	}

	/// Queues a message in the core's outbox off the main thread (queuing copies attachments). A
	/// failure to queue is reported and handed to `onFailure`; a failure to deliver surfaces through
	/// the outbox event.
	@discardableResult
	private func enqueue(_ message: OutgoingMessage, accountID acct: String, send: Bool, showsProgress: Bool = true, onSuccess: ((String) -> Void)? = nil, onFailure: @escaping () -> Void) -> Task<Bool, Never> {
		guard let core else { return Task { false } }
		if send && showsProgress {
			// Stays up until the core reports the message sent, or that it could not be.
			showToast("Sending…", detail: message.subject, icon: .send, isProgress: true, duration: 60)
		}
		return Task {
			do {
				let clientID = try await Task.detached(priority: .userInitiated) {
					send ? try core.send(accountId: acct, message: message) : try core.saveDraft(accountId: acct, message: message)
				}.value
				invalidateCaches()
				refreshOutbox(account: acct)
				if !send { showToast("Draft queued", detail: message.subject, icon: .check) }
				else if showsProgress, outboxes[acct]?.contains(where: { $0.clientId == clientID }) == true { showToast("Message queued in Outbox", detail: message.subject, icon: .send) }
				onSuccess?(clientID)
				return true
			} catch {
				toast = nil
				banner = "“\(message.subject.isEmpty ? "Your message" : message.subject)” could not be \(send ? "sent" : "saved"): \(describe(error))"
				onFailure()
				return false
			}
		}
	}

	// MARK: Quick reply

	/// Replies typed in the reader's reply box, kept per message until sent.
	@ObservationIgnored private(set) var quickReplies = QuickReplies(file: nil)

	/// Pins the account before the reader hands a message to a child or an asynchronous editor.
	func qualifiedID(_ id: String) -> String {
		let target = owner(of: id)
		return ViewMessageID.make(account: target.account, message: target.message)
	}

	func keepQuickReply(_ html: String, source: String) {
		guard let account = ViewMessageID.split(source).account, accountList.contains(where: { $0.id == account }),
			  !removingAccounts.contains(account) else { return }
		quickReplies.set(html, for: quickReplyKey(source))
	}

	/// The key a listed message's reply is kept under.
	func quickReplyKey(_ id: String) -> String {
		let (acct, raw) = owner(of: id)
		return QuickReplies.key(account: acct, message: raw)
	}

	/// A reply sent from the reply box, shown at the end of the message it answers.
	struct SentReply: Identifiable {
		let id = UUID()
		let html: String
		let to: String
		let accountID: String
		let date: Date
	}

	/// A dropdown drawn by the window's root view, above every pane (including web views), with its
	/// bottom edge on top of `anchor`, a frame in the "mailflareRoot" coordinate space.
	struct OverlayMenu {
		var anchor: CGRect
		var content: AnyView
		var dismiss: () -> Void
	}

	var overlayMenu: OverlayMenu?

	private struct PendingReply {
		let messageKey: String
		let reply: SentReply
	}

	@ObservationIgnored private var pendingReplies: [String: PendingReply] = [:]
	@ObservationIgnored private var registeringReplies = 0
	@ObservationIgnored private var earlyReceipts: Set<String> = []
	private(set) var sentReplies: [String: [SentReply]] = [:]

	private func confirmReply(account: String, clientID: String) {
		let receipt = QuickReplies.key(account: account, message: clientID)
		if let pending = pendingReplies.removeValue(forKey: receipt) {
			sentReplies[pending.messageKey, default: []].append(pending.reply)
		} else if registeringReplies > 0 {
			earlyReceipts.insert(receipt)
		}
	}

	private func registeredReply() {
		registeringReplies -= 1
		if registeringReplies == 0 { earlyReceipts.removeAll() }
	}

	/// Sends `html` as a reply to a listed message, as the composer's Reply would: to the sender, with
	/// subject and quoted original. The editor clears when the outbox accepts the reply.
	/// Only a delivery receipt adds it to the reader.
	func sendQuickReply(to id: String, html: String, attachments: [OutgoingAttachment] = [], onQueued: @escaping () -> Void, onFailure: @escaping () -> Void) {
		guard let core else { onFailure(); return }
		let (acct, raw) = owner(of: id)
		let key = quickReplyKey(id)
		Task {
			do {
				await refreshSignatures(acct)
				var reply = draft(from: try await core.composeTemplate(accountId: acct, messageId: raw, kind: .reply), title: "Reply", accountID: acct)
				// The template's body is the signature, which goes below what was written.
				reply.body = reply.body.isEmpty ? html : html + reply.body
				reply.attachments += attachments
				let message = try outgoing(reply)
				guard !message.to.isEmpty else { throw CoreError.InvalidInput(message: "This message has no address to reply to.") }
				let sent = SentReply(html: html, to: message.to.map(\.formatted).joined(separator: ", "), accountID: acct, date: .now)
				registeringReplies += 1
				enqueue(message, accountID: acct, send: true, showsProgress: false, onSuccess: { [self] clientID in
					defer { registeredReply() }
					guard accountList.contains(where: { $0.id == acct }) else { return }
					quickReplies.set("", for: key)
					let receipt = QuickReplies.key(account: acct, message: clientID)
					pendingReplies[receipt] = PendingReply(messageKey: key, reply: sent)
					if earlyReceipts.remove(receipt) != nil {
						confirmReply(account: acct, clientID: clientID)
					} else {
						showToast("Reply queued in Outbox", detail: message.subject, icon: .send)
					}
					onQueued()
				}, onFailure: { [self] in registeredReply(); onFailure() })
			} catch {
				toast = nil
				banner = "Your reply could not be sent: \(describe(error))"
				onFailure()
			}
		}
	}

	func showToast(_ title: String, detail: String = "", icon: AppIcon, isProgress: Bool = false, duration: Double = 3) {
		let item = Toast(title: title, detail: detail, icon: icon, isProgress: isProgress)
		toast = item
		toastTask?.cancel()
		toastTask = Task { [weak self] in
			try? await Task.sleep(for: .seconds(duration))
			if !Task.isCancelled, self?.toast?.id == item.id { self?.toast = nil }
		}
	}

	func suggestions(_ prefix: String, for draft: ComposeDraft) -> [EmailAddress] {
		let id = composeAccount(for: draft)
		guard let core, prefix.count >= 2, !removingAccounts.contains(id), availableAccounts.contains(where: { $0.id == id }) else { return [] }
		return (try? core.suggestContacts(accountId: id, prefix: prefix, limit: 5)) ?? []
	}

	// MARK: Attachments

	func attachmentURL(_ attachment: Attachment, source: String) async throws -> URL {
		guard let core, let acct = ViewMessageID.split(source).account,
			  accountList.contains(where: { $0.id == acct }) else { throw CocoaError(.fileNoSuchFile) }
		let key = ReceivedFile.Key(account: acct, blob: attachment.blobId, name: attachment.name)
		if let loading = attachmentLoads[key] { return try await loading.value }
		let loading = Task {
			let path = try await core.downloadAttachment(accountId: acct, attachment: attachment)
			return URL(fileURLWithPath: path)
		}
		attachmentLoads[key] = loading
		defer { attachmentLoads[key] = nil }
		return try await loading.value
	}

	func save(_ attachment: Attachment, source: String) {
		let panel = NSSavePanel()
		panel.nameFieldStringValue = ReceivedFile.name(attachment)
		guard panel.runModal() == .OK, let destination = panel.url else { return }
		Task {
			do {
				let cached = try await attachmentURL(attachment, source: source)
				try await Task.detached { try ReceivedFile.save(cached, to: destination) }.value
			} catch { banner = describe(error) }
		}
	}
}

extension String {
	var htmlEscaped: String {
		replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
	}
}
