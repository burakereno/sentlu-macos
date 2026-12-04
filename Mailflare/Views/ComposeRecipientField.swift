import SwiftUI
import MailflareCore

struct ComposeRecipientField: View {
	@Binding var text: String
	var title = "To"
	var accountID: String
	var contacts: (String) async -> [EmailAddress]
	@State private var matches: [EmailAddress] = []

	@FocusState private var focused: Bool
	private var list: Addresses.List { Addresses.List(text) }

	private struct Lookup: Equatable {
		let account: String
		let text: String
		let focused: Bool
	}

	var body: some View {
		let lookup = Lookup(account: accountID, text: text, focused: focused)
		VStack(alignment: .leading, spacing: 4) {
			TextField("Name or email address", text: $text, axis: .vertical)
				.lineLimit(1...4)
				.textFieldStyle(.plain).font(Typography.body)
				.accessibilityLabel(title)
				.focused($focused)
				.textInputSuggestions(matches) { address in
					Text(address.formatted)
						.textInputCompletion(completion(for: address))
				}
			if let invalid = list.firstInvalid(includingLast: !focused) {
				Label {
					Text("Check the address “\(invalid)”.")
				} icon: {
					HIcon(.warning, size: 13)
				}
					.font(Typography.meta).foregroundStyle(.primary).lineLimit(2)
					.accessibilityLabel("Invalid address in \(title): \(invalid)")
			}
		}
		.task(id: lookup) {
			matches = []
			let query = list.entries.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
			guard lookup.focused, query.count >= 2 else { return }
			do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
			let added = Set(list.addresses.map { $0.email.lowercased() })
			let results = await contacts(query)
			guard !Task.isCancelled else { return }
			matches = results.filter { !added.contains($0.email.lowercased()) }
		}
	}

	private func completion(for address: EmailAddress) -> String {
		let start = list.entries.last?.startIndex ?? text.startIndex
		let prefix = text[..<start]
		return prefix + (prefix.isEmpty ? "" : " ") + Addresses.format([address]) + ", "
	}
}
