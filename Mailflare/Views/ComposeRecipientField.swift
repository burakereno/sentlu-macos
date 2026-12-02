import SwiftUI
import MailflareCore

struct ComposeRecipientField: View {
	@Binding var text: String
	var title = "To"
	var suppressed = false
	var contacts: (String) -> [EmailAddress]

	@FocusState private var focused: Bool
	@State private var dismissedText: String?
	@State private var highlightedID: String?
	@State private var fieldHeight: CGFloat = 0

	private var list: Addresses.List { Addresses.List(text) }

	private var suggestions: [EmailAddress] {
		guard focused, !suppressed, dismissedText != text else { return [] }
		let query = list.entries.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
		guard query.count >= 2 else { return [] }
		let added = Set(list.addresses.map { $0.email.lowercased() })
		return contacts(query).filter { !added.contains($0.email.lowercased()) }
	}

	var body: some View {
		let matches = suggestions
		VStack(alignment: .leading, spacing: 4) {
			input(matches)
			if let invalid = list.firstInvalid(includingLast: !focused) {
				Label("Check the address “\(invalid)”.", systemImage: "exclamationmark.circle")
					.font(Typography.meta).foregroundStyle(.primary).lineLimit(2)
					.accessibilityLabel("Invalid address in \(title): \(invalid)")
			}
		}
	}

	private func input(_ matches: [EmailAddress]) -> some View {
		TextField("Name or email address", text: $text, axis: .vertical)
			.lineLimit(1...4)
			.textFieldStyle(.plain).font(Typography.body)
			.accessibilityLabel(title)
			.focused($focused)
			.onKeyPress(keys: [.upArrow, .downArrow, .return, .escape], phases: .down) { press in
				guard focused, dismissedText != text, !matches.isEmpty,
					  press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
				if press.key == .escape {
					dismissedText = text
					highlightedID = nil
				} else if press.key == .return {
					guard let selected = matches.first(where: { $0.id == highlightedID }) else { return .ignored }
					choose(selected)
				} else {
					let step = press.key == .downArrow ? 1 : -1
					let current = matches.firstIndex { $0.id == highlightedID } ?? (step > 0 ? -1 : matches.count)
					highlightedID = matches[min(max(current + step, 0), matches.count - 1)].id
				}
				return .handled
			}
			.onChange(of: text) { _, _ in
				dismissedText = nil
				highlightedID = nil
			}
			.onChange(of: focused) { _, _ in highlightedID = nil }
			.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fieldHeight = $0 }
			.overlay(alignment: .topLeading) {
				if !matches.isEmpty {
					DropdownCard(width: 440, anchor: .topLeading) {
						ForEach(matches) { address in
							RecipientSuggestionRow(address: address, highlighted: address.id == highlightedID) { choose(address) }
						}
					}
					.fixedSize(horizontal: false, vertical: true)
					.offset(y: fieldHeight + 8)
				}
			}
			.preference(key: DropdownOpenKey.self, value: !matches.isEmpty)
	}

	private func choose(_ address: EmailAddress) {
		let start = list.entries.last?.startIndex ?? text.startIndex
		let prefix = text[..<start]
		text = prefix + (prefix.isEmpty ? "" : " ") + Addresses.format([address]) + ", "
		focused = true
	}
}

private struct RecipientSuggestionRow: View {
	var address: EmailAddress
	var highlighted: Bool
	var action: () -> Void

	@State private var hovering = false

	var body: some View {
		Button(action: action) {
			VStack(alignment: .leading, spacing: 2) {
				Text(address.display).font(Typography.notice.weight(.medium)).lineLimit(1)
				if address.display != address.email {
					Text(address.email).font(Typography.meta).foregroundStyle(.secondary).lineLimit(1)
				}
			}
			.padding(.horizontal, 10).padding(.vertical, 6)
			.frame(maxWidth: .infinity, alignment: .leading)
			.background(highlighted ? AppTheme.railSelection : (hovering ? AppTheme.rowHighlight : .clear),
						in: RoundedRectangle(cornerRadius: 9, style: .continuous))
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.accessibilityLabel(address.formatted)
		.accessibilityAddTraits(highlighted ? .isSelected : [])
		.onHover { hovering = $0 }
	}
}
