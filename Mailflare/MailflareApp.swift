import SwiftUI

@main
struct SentluApp: App {
	@State private var store: MailStore
	@State private var updater: AppUpdater
	@NSApplicationDelegateAdaptor(ComposeQuitDelegate.self) private var lifecycle

	init() {
		#if DEBUG
		LocalProfile.claimDevelopmentInstance()
		#endif
		AppAppearance.applySaved()
		let store = MailStore()
		let updater = AppUpdater()
		_store = State(initialValue: store)
		_updater = State(initialValue: updater)
		let composeWindow = lifecycle.composer
		lifecycle.store = store
		updater.prepareForRestart = { [weak store] in
			guard let store else { return false }
			return await composeWindow.prepareForExit(store: store)
		}
		store.updateComposeWindow = { [weak store] draft in
			if let store { composeWindow.show(draft, store: store) }
		}
		store.focusComposeWindow = { composeWindow.focus() }
	}

	var body: some Scene {
		// The mail window. It stays hidden until an account is signed in.
		WindowGroup(id: "main") {
			RootView()
				.environment(store)
				.environment(updater)
				.task { await store.restore() }
				.task { await updater.checkPeriodically() }
				.frame(minWidth: 540, minHeight: 560)
		}
		// The window draws its own titlebar band; the content runs to the top of the window.
		.windowStyle(.hiddenTitleBar)
		.windowToolbarStyle(.unifiedCompact)
		.defaultSize(width: 1180, height: 740)
		.commands {
			CommandGroup(replacing: .newItem) {
				Button("New Message") { store.newMessage() }
					.keyboardShortcut("n")
					.disabled(store.phase != .ready)
				Button("Add Account…") { store.showAddAccount = true }
					.disabled(store.phase != .ready)
			}
			CommandGroup(replacing: .appSettings) {
				Button("Settings…") { store.settingsPage = store.settingsPage ?? .general }
					.keyboardShortcut(",")
					.disabled(store.phase != .ready)
			}
			CommandGroup(after: .appInfo) {
				Button("Check for Updates…") { Task { await updater.check() } }
			}
		}
	}
}
