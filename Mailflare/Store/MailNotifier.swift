import AppKit
import Observation
import UserNotifications
import MailflareCore

/// Keys and defaults of the Notifications settings.
enum NotificationSettings {
	static let enabledKey = "notificationsEnabled"
	static let previewsKey = "notificationPreviews"
	static let soundKey = "notificationSound"
	static let badgeKey = "dockBadge"

	static func flag(_ key: String) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
}

/// Notification payloads keep the account and its raw message ID together, even in unified views.
struct MailNotificationAction: Equatable, Sendable {
	enum Kind { case open, reply, markRead }
	let kind: Kind
	let accountID: String
	let messageID: String?

	static let categoryID = "sentlu.message"
	static let replyID = "sentlu.message.reply"
	static let markReadID = "sentlu.message.mark-read"

	static var category: UNNotificationCategory {
		let reply = UNNotificationAction(identifier: replyID, title: "Reply", options: [.foreground])
		let read = UNNotificationAction(identifier: markReadID, title: "Mark as Read", options: [])
		return UNNotificationCategory(identifier: categoryID, actions: [reply, read], intentIdentifiers: [], options: [])
	}

	init?(identifier: String, userInfo: [AnyHashable: Any]) {
		guard let account = userInfo["account"] as? String, !account.isEmpty else { return nil }
		let message = (userInfo["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
		switch identifier {
		case UNNotificationDefaultActionIdentifier where message != nil || userInfo["summary"] as? Bool == true: kind = .open
		case Self.replyID where message != nil: kind = .reply
		case Self.markReadID where message != nil: kind = .markRead
		default: return nil
		}
		accountID = account
		messageID = message
	}
}

/// Local notifications for new inbox mail, and the Dock badge. The store
/// hands each account's inbox here after a sync; mail that was not in the previous look, is unread
/// and arrived in the last day is announced. The first look at an account only records what is there.
@MainActor
@Observable
final class MailNotifier: NSObject, UNUserNotificationCenterDelegate {
	private(set) var authorization: UNAuthorizationStatus = .notDetermined

	/// Accounts whose new mail is not announced. Everything notifies unless listed here.
	private(set) var mutedAccounts = Set(UserDefaults.standard.stringArray(forKey: "notificationMutedAccounts") ?? [])

	func notifies(_ accountID: String) -> Bool { !mutedAccounts.contains(accountID) }

	func setNotifies(_ on: Bool, accountID: String) {
		if on { mutedAccounts.remove(accountID) } else { mutedAccounts.insert(accountID) }
		UserDefaults.standard.set(Array(mutedAccounts), forKey: "notificationMutedAccounts")
	}

	@ObservationIgnored var handle: (MailNotificationAction) async -> Void = { _ in }
	@ObservationIgnored private var known: [String: Set<String>] = [:]
	@ObservationIgnored private let center = UNUserNotificationCenter.current()

	/// More new messages than this in one look are announced as a single notification.
	private static let individualLimit = 3
	private static let freshness: TimeInterval = 24 * 60 * 60

	@ObservationIgnored private let readAuthorization: () async -> UNAuthorizationStatus
	@ObservationIgnored private let submit: (UNNotificationRequest) -> Void

	init(readAuthorization: @escaping () async -> UNAuthorizationStatus = { await UNUserNotificationCenter.current().notificationSettings().authorizationStatus },
		 submit: @escaping (UNNotificationRequest) -> Void = { UNUserNotificationCenter.current().add($0) }) {
		self.readAuthorization = readAuthorization
		self.submit = submit
		super.init()
		center.delegate = self
		center.setNotificationCategories([MailNotificationAction.category])
		// The permission is changed in System Settings, so look again whenever the app comes back.
		NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
			Task { @MainActor in await self?.refreshAuthorization() }
		}
	}

	func forget(account id: String) {
		setNotifies(true, accountID: id)
		clearNotifications(accounts: [id])
	}

	func clearNotifications(accounts: Set<String>) {
		guard !accounts.isEmpty else { return }
		for id in accounts { known.removeValue(forKey: id) }
		Task {
			func belongsToAccount(_ request: UNNotificationRequest) -> Bool {
				guard let id = request.content.userInfo["account"] as? String else { return false }
				return accounts.contains(id)
			}
			let delivered = await center.deliveredNotifications()
			center.removeDeliveredNotifications(withIdentifiers: delivered.map(\.request).filter(belongsToAccount).map(\.identifier))
			let pending = await center.pendingNotificationRequests()
			center.removePendingNotificationRequests(withIdentifiers: pending.filter(belongsToAccount).map(\.identifier))
		}
	}

	private var canPost: Bool { isAllowed }

	/// Whether macOS lets Mailflare post notifications (System Settings → Notifications).
	var isAllowed: Bool { authorization == .authorized || authorization == .provisional }

	/// Mailflare's page in System Settings → Notifications. An app can ask for permission only once;
	/// after that, turning it on or off there is the user's to do.
	static func openSystemSettings() {
		let id = Bundle.main.bundleIdentifier ?? ""
		for string in ["x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)", "x-apple.systempreferences:com.apple.Notifications-Settings.extension"] {
			if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
		}
	}

	// MARK: Permission

	func refreshAuthorization() async {
		authorization = await readAuthorization()
	}

	func requestAuthorization() async {
		_ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
		await refreshAuthorization()
	}

	/// At launch: learn the current permission, and ask once if notifications are on and it was never asked.
	func prepare() async {
		await refreshAuthorization()
		if authorization == .notDetermined, NotificationSettings.flag(NotificationSettings.enabledKey) {
			await requestAuthorization()
		}
	}

	// MARK: New mail

	func seed(accountID: String, inbox: [MessageSummary]) {
		if known[accountID] == nil { known[accountID] = Set(inbox.map(\.id)) }
	}

	func newMessages(accountID: String, inbox: [MessageSummary]) -> [MessageSummary] {
		let ids = Set(inbox.map(\.id))
		let previous = known.updateValue(ids, forKey: accountID)
		guard let previous, NotificationSettings.flag(NotificationSettings.enabledKey), canPost, notifies(accountID) else { return [] }
		let cutoff = Date().addingTimeInterval(-Self.freshness)
		return inbox.filter { !previous.contains($0.id) && !$0.seen && $0.date > cutoff }
	}

	func deliver(_ fresh: [MessageSummary], accountID: String, accountLabel: String?) {
		guard !fresh.isEmpty, NotificationSettings.flag(NotificationSettings.enabledKey), canPost, notifies(accountID) else { return }
		if fresh.count > Self.individualLimit {
			post(id: "summary-\(accountID)-\(Int(Date().timeIntervalSince1970))", accountID: accountID, messageID: nil,
				title: "\(fresh.count) new messages", body: accountLabel ?? "", accountLabel: nil)
		} else {
			for message in fresh {
				let previews = NotificationSettings.flag(NotificationSettings.previewsKey)
				post(id: message.id, accountID: accountID, messageID: message.id,
					title: previews ? message.senderDisplay : "New message",
					body: previews ? (message.subject.isEmpty ? "(No Subject)" : message.subject) : "",
					accountLabel: accountLabel)
			}
		}
	}

	private func post(id: String, accountID: String, messageID: String?, title: String, body: String, accountLabel: String?) {
		let content = UNMutableNotificationContent()
		content.title = title
		if let accountLabel { content.subtitle = accountLabel }
		content.body = body
		content.threadIdentifier = accountID
		if let messageID {
			content.categoryIdentifier = MailNotificationAction.categoryID
			content.userInfo = ["account": accountID, "message": messageID]
		} else {
			content.userInfo = ["account": accountID, "summary": true]
		}
		if NotificationSettings.flag(NotificationSettings.soundKey) { content.sound = .default }
		submit(UNNotificationRequest(identifier: accountID + "\n" + id, content: content, trigger: nil))
	}

	/// Takes a message's notification away once it has been read.
	func clear(accountID: String, messageID: String) {
		center.removeDeliveredNotifications(withIdentifiers: [accountID + "\n" + messageID])
	}

	// MARK: Badge

	func setBadge(_ unread: Int) {
		let show = NotificationSettings.flag(NotificationSettings.badgeKey) && unread > 0
		NSApp.dockTile.badgeLabel = show ? (unread > 999 ? "999+" : "\(unread)") : nil
	}

	// MARK: Delegate

	/// New mail is announced with the app in front too: the window may be on another Space, behind
	/// other windows or showing a different mailbox. The sound follows the content's own setting.
	nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
		[.banner, .list, .sound]
	}

	nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
		guard let action = MailNotificationAction(identifier: response.actionIdentifier, userInfo: response.notification.request.content.userInfo) else { return }
		await handle(action)
	}
}
