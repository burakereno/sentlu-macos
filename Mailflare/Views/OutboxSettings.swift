import SwiftUI
import MailflareCore

struct OutboxSettings: View {
	@Environment(MailStore.self) private var store
	private struct Choice: Identifiable {
		let account: String
		let item: OutboxItem
		let retry: Bool
		var id: String { item.clientId }
	}
	@State private var choice: Choice?

	var body: some View {
		ForEach(store.displayedAccounts) { account in
			let items = store.outboxes[account.id] ?? []
			SettingsGroup(title: "\(MailProviders.name(for: account)) · \(account.email)") {
				if store.lockedAccounts.contains(account.id) {
					SettingsRow {
						Text(store.unavailableKeychains.contains(account.id) ? "Unlock your keychain to resume sending." : "Sign in again to resume sending.").foregroundStyle(.secondary)
						Spacer()
						Button(store.unavailableKeychains.contains(account.id) ? "Retry Keychain" : "Sign In Again") { store.requestSignIn(for: account) }.buttonStyle(.pill)
					}
				} else if items.isEmpty {
					SettingsRow { Text("Nothing queued").foregroundStyle(.secondary) }
				}
				ForEach(items, id: \.clientId) { item in
					SettingsRow {
						VStack(alignment: .leading, spacing: 4) {
							Text(item.subject.isEmpty ? "(No Subject)" : item.subject).font(Typography.bodySemibold)
							if !item.recipients.isEmpty { Text(item.recipients).font(Typography.meta).foregroundStyle(.secondary) }
							Text(item.stalled ? "Needs attention" : (item.kind == .draft ? "Waiting to save draft" : "Waiting to send")).font(Typography.meta)
							if let reason = item.error { Text(reason).font(Typography.meta).textSelection(.enabled) }
						}
						Spacer()
						if item.stalled {
							Button("Retry") { choice = Choice(account: account.id, item: item, retry: true) }.buttonStyle(.pill)
							Button("Discard") { choice = Choice(account: account.id, item: item, retry: false) }.buttonStyle(.pill)
						}
					}
				}
			}
		}
		.onChange(of: store.lockedAccounts) { _, locked in
			if let account = choice?.account, locked.contains(account) { choice = nil }
		}
		.confirmationDialog(choice?.retry == true ? "Retry this item?" : "Discard this item?",
			isPresented: Binding(get: { choice != nil }, set: { if !$0 { choice = nil } }), titleVisibility: .visible, presenting: choice) { action in
			if action.retry { Button("Retry") { store.retryOutbox(account: action.account, item: action.item) } }
			else { Button("Discard", role: .destructive) { store.discardOutbox(account: action.account, item: action.item) } }
		} message: { action in
			if action.retry && action.item.kind == .send { Text("Check Sent first. If the server accepted the earlier attempt, retrying can send a second copy.") }
			else if !action.retry { Text("This removes the queued item from this Mac.") }
		}
	}
}
