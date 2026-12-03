import AppKit
import SwiftUI

/// Solar Linear templates are bundled in the asset catalog. See Solar-LICENSE.txt for attribution.
/// The raw values are stored by custom mailbox tabs.
enum AppIcon: String {
	case sidebar, filter, compose, reply, replyAll, forward, archive, trash, junk, folder, flag
	case moreDown, search, allInboxes, vip, remind, drafts, sent, smartMailbox, inbox
	case attachment, summarize, aiContent, chevronRight, chevronDown, clock, close, send, add, addCircle, check, signOut, appearance, settings, info, more, bell
	case crown, arrowLeft, sparkles, edit, colors, download, copy, label, unsubscribe, block, sourceCode, cancel, minimize, bold, italic, underline, strikethrough, bulletList, numberList, quote, link, clearFormat, undo, redo, support, markRead, markUnread, unflag
	case notificationOff, calendar, cart, money, person, work, travel, home, bookmark, parcel, refresh, expand, shrink
	case lock, downloadCircle, warning, arrowUp, editCircle, flagged, reorder
	case crop, arrowUpRight, text, square, rectangle, alignLeft, alignCenter, alignRight

	/// The image in `Assets.xcassets/Icons`.
	var assetName: String { "Icons/" + fileName }

	var appKitImage: NSImage? { NSImage(named: assetName) }

	private var fileName: String {
		switch self {
			case .sidebar: "sidebar-minimalistic"
			case .filter: "filter"
			case .compose: "pen-new-square"
			case .reply: "reply"
			case .replyAll: "multiple-forward-left"
			case .forward: "forward"
			case .archive: "archive-down"
			case .trash: "trash-bin-minimalistic"
			case .junk: "danger-triangle"
			case .folder: "folder"
			case .flag, .flagged: "flag"
			case .unflag: "flag-off"
			case .search: "magnifer"
			case .allInboxes: "mailbox"
			case .vip: "star"
			case .remind: "clock-circle"
			case .drafts: "file-text"
			case .sent, .send: "plane"
			case .smartMailbox: "bolt"
			case .inbox: "inbox"
			case .attachment: "paperclip"
			case .summarize: "document-text"
			case .sparkles: "stars"
			case .aiContent: "magic-stick"
			case .chevronRight: "alt-arrow-right"
			case .moreDown, .chevronDown: "alt-arrow-down"
			case .clock: "alarm"
			case .close, .cancel: "close"
			case .add: "add"
			case .addCircle: "add-circle"
			case .check: "check"
			case .signOut: "logout"
			case .appearance: "sun"
			case .settings: "settings"
			case .info: "info-circle"
			case .more: "menu-dots"
			case .bell: "bell"
			case .label: "tag"
			case .unsubscribe: "bell-x"
			case .block: "forbidden-circle"
			case .sourceCode: "code"
			case .minimize: "minus"
			case .bold: "text-bold"
			case .italic: "text-italic"
			case .underline: "text-underline"
			case .strikethrough: "text-cross"
			case .bulletList: "list-unordered"
			case .numberList: "list-ordered"
			case .arrowLeft: "arrow-left"
			case .edit, .editCircle: "pen"
			case .download: "download-minimalistic"
			case .copy: "copy"
			case .colors: "palette"
			case .crown: "crown"
			case .quote: "quote"
			case .link: "link"
			case .clearFormat: "eraser"
			case .undo: "undo-left"
			case .redo: "undo-right"
			case .support: "chat-line"
			case .markRead: "letter-opened"
			case .markUnread: "letter-unread"
			case .notificationOff: "bell-off"
			case .calendar: "calendar-minimalistic"
			case .cart: "cart-3"
			case .money: "dollar-minimalistic"
			case .person: "user"
			case .work: "case-minimalistic"
			case .travel: "airplane"
			case .home: "home-2"
			case .bookmark: "bookmark"
			case .parcel: "box"
			case .refresh: "refresh"
			case .expand: "full-screen"
			case .shrink: "quit-full-screen"
			case .lock: "lock-keyhole-minimalistic"
			case .downloadCircle: "arrow-down"
			case .warning: "danger-circle"
			case .arrowUp: "arrow-up"
			case .reorder: "hamburger-menu"
			case .crop: "crop"
			case .arrowUpRight: "arrow-right-up"
			case .text: "text-field"
			case .square: "stop"
			case .rectangle: "rectangle"
			case .alignLeft: "text-align-left"
			case .alignCenter: "text-align-center"
			case .alignRight: "text-align-right"
		}
	}
}

struct HIcon: View {
	let icon: AppIcon
	var size: CGFloat = 16

	init(_ icon: AppIcon, size: CGFloat = 16) {
		self.icon = icon
		self.size = size
	}

	var body: some View {
		Image(icon.assetName)
			.resizable()
			.renderingMode(.template)
			.scaledToFit()
			.frame(width: size, height: size)
	}
}
