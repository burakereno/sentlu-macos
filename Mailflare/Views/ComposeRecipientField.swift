import SwiftUI
import MailflareCore

struct ComposeRecipientField: View {
	@Binding var text: String
	var title = "To"
	var contacts: (String) -> [EmailAddress]

	@FocusState private var focused: Bool
	private var list: Addresses.List { Addresses.List(text) }

	private var suggestions: [EmailAddress] {
		guard focused else { return [] }
		let query = list.entries.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
		guard query.count >= 2 else { return [] }
		let added = Set(list.addresses.map { $0.email.lowercased() })
		return contacts(query).filter { !added.contains($0.email.lowercased()) }
	}

	var body: some View {
		let matches = suggestions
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
	}

	private func completion(for address: EmailAddress) -> String {
		let start = list.entries.last?.startIndex ?? text.startIndex
		let prefix = text[..<start]
		return prefix + (prefix.isEmpty ? "" : " ") + Addresses.format([address]) + ", "
	}
}
