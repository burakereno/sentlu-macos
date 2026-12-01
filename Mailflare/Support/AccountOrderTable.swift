import SwiftUI
import MailflareCore

struct AccountOrderList<Row: View>: View {
	let accounts: [Account]
	let name: (Account) -> String
	let move: (String, String, Bool) -> Bool
	@ViewBuilder var row: (Account) -> Row

	var body: some View {
		#if compiler(>=6.4)
		if #available(macOS 27, *) {
			reorderableRows
		} else {
			table
		}
		#else
		table
		#endif
	}

	private var table: some View {
		AccountOrderTable(accounts: accounts, name: name, move: move, row: row)
	}

	#if compiler(>=6.4)
	@available(macOS 27, *)
	private var reorderableRows: some View {
		VStack(spacing: 0) {
			ForEach(accounts) { account in
				HStack(spacing: 0) {
					if accounts.count > 1 {
						Image(systemName: "line.3.horizontal")
							.foregroundStyle(.secondary)
							.frame(width: 42, height: 58)
							.contentShape(Rectangle())
							.pointerStyle(.grabIdle)
							.help("Drag to reorder")
							.accessibilityLabel("Reorder \(name(account))")
							.accessibilityActions {
								if let index = accounts.firstIndex(where: { $0.id == account.id }) {
									if index > 0 {
										Button("Move Up") { _ = move(account.id, accounts[index - 1].id, true) }
									}
									if index + 1 < accounts.count {
										Button("Move Down") { _ = move(account.id, accounts[index + 1].id, false) }
									}
								}
							}
					}
					row(account)
				}
				.frame(height: 58)
				.contentShape(Rectangle())
				.overlay(alignment: .bottom) {
					if account.id != accounts.last?.id { SettingsDivider().allowsHitTesting(false) }
				}
			}
			.reorderable()
		}
		.reorderContainer(for: Account.self, isEnabled: accounts.count > 1) { difference in
			guard difference.sources.count == 1, let source = difference.sources.first else { return }
			switch difference.destination.position {
			case .before(let target): _ = move(source, target, true)
			case .end:
				if let last = accounts.last { _ = move(source, last.id, false) }
			}
		}
	}
	#endif
}

/// Compatibility path for systems without SwiftUI reorderable containers.
struct AccountOrderTable<Row: View>: NSViewRepresentable {
	let accounts: [Account]
	let name: (Account) -> String
	let move: (String, String, Bool) -> Bool
	@ViewBuilder var row: (Account) -> Row

	private static var rowHeight: CGFloat { 58 }
	private static var pasteboardType: NSPasteboard.PasteboardType { .init("com.sentlu.account-order") }

	func makeCoordinator() -> Coordinator { Coordinator(self) }

	func makeNSView(context: Context) -> NSScrollView {
		let table = NSTableView()
		table.style = .plain
		table.headerView = nil
		table.backgroundColor = .clear
		table.selectionHighlightStyle = .none
		table.draggingDestinationFeedbackStyle = .gap
		table.rowHeight = Self.rowHeight
		table.intercellSpacing = .zero
		table.gridStyleMask = .solidHorizontalGridLineMask
		table.gridColor = .separatorColor
		table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
		table.autoresizingMask = [.width]
		table.setAccessibilityLabel("Accounts")
		let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("account"))
		column.resizingMask = .autoresizingMask
		table.addTableColumn(column)
		table.dataSource = context.coordinator
		table.delegate = context.coordinator
		table.registerForDraggedTypes([Self.pasteboardType])
		table.setDraggingSourceOperationMask(.move, forLocal: true)
		table.setDraggingSourceOperationMask([], forLocal: false)

		let scroll = AccountScrollView()
		scroll.drawsBackground = false
		scroll.hasVerticalScroller = false
		scroll.hasHorizontalScroller = false
		scroll.automaticallyAdjustsContentInsets = false
		scroll.documentView = table
		return scroll
	}

	func updateNSView(_ scroll: NSScrollView, context: Context) {
		guard let table = scroll.documentView as? NSTableView else { return }
		let changed = context.coordinator.parent.accounts != accounts
		context.coordinator.parent = self
		if changed { table.reloadData() }
		table.sizeLastColumnToFit()
	}

	func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
		guard let width = proposal.width else { return nil }
		return CGSize(width: width, height: CGFloat(accounts.count) * Self.rowHeight)
	}

	final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
		var parent: AccountOrderTable
		private var drag: (account: String, token: String)?
		private let cellID = NSUserInterfaceItemIdentifier("account-cell")

		init(_ parent: AccountOrderTable) { self.parent = parent }

		func numberOfRows(in tableView: NSTableView) -> Int { parent.accounts.count }

		func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
			guard parent.accounts.indices.contains(index) else { return nil }
			let account = parent.accounts[index]
			let row = parent.row(account)
			let cell = tableView.makeView(withIdentifier: cellID, owner: nil) as? Cell ?? Cell(row: row, identifier: cellID)
			cell.update(row: row, table: tableView, name: parent.name(account), canReorder: parent.accounts.count > 1)
			var actions: [NSAccessibilityCustomAction] = []
			if index > 0 {
				actions.append(NSAccessibilityCustomAction(name: "Move Up") { [weak self] in
					self?.move(account.id, by: -1) ?? false
				})
			}
			if index + 1 < parent.accounts.count {
				actions.append(NSAccessibilityCustomAction(name: "Move Down") { [weak self] in
					self?.move(account.id, by: 1) ?? false
				})
			}
			cell.grip.setAccessibilityCustomActions(actions)
			return cell
		}

		func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
			guard parent.accounts.count > 1, parent.accounts.indices.contains(row) else { return nil }
			let token = UUID().uuidString
			drag = (parent.accounts[row].id, token)
			let item = NSPasteboardItem()
			item.setString(token, forType: AccountOrderTable.pasteboardType)
			return item
		}

		func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
					   endedAt screenPoint: NSPoint, operation: NSDragOperation) {
			drag = nil
			tableView.deselectAll(nil)
		}

		func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
					   proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
			guard let sourceID = source(for: info, table: tableView),
				  let sourceRow = parent.accounts.firstIndex(where: { $0.id == sourceID }) else { return [] }
			var insertion = row
			if operation == .on, parent.accounts.indices.contains(row) {
				if row > sourceRow { insertion += 1 }
			}
			guard (0...parent.accounts.count).contains(insertion) else { return [] }
			tableView.setDropRow(insertion, dropOperation: .above)
			return .move
		}

		func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
					   dropOperation: NSTableView.DropOperation) -> Bool {
			guard dropOperation == .above, let account = source(for: info, table: tableView),
				  let destination = Self.destination(for: row, accounts: parent.accounts) else { return false }
			return parent.move(account, destination.id, destination.before)
		}

		private static func destination(for row: Int, accounts: [Account]) -> (id: String, before: Bool)? {
			if accounts.indices.contains(row) { return (accounts[row].id, true) }
			if row == accounts.count, let last = accounts.last { return (last.id, false) }
			return nil
		}

		private func source(for info: any NSDraggingInfo, table: NSTableView) -> String? {
			guard info.draggingSource as? NSTableView === table, let drag,
				  info.draggingPasteboard.string(forType: AccountOrderTable.pasteboardType) == drag.token,
				  parent.accounts.contains(where: { $0.id == drag.account }) else { return nil }
			return drag.account
		}

		private func move(_ account: String, by step: Int) -> Bool {
			guard let index = parent.accounts.firstIndex(where: { $0.id == account }),
				  parent.accounts.indices.contains(index + step) else { return false }
			return parent.move(account, parent.accounts[index + step].id, step < 0)
		}
	}

	private final class Cell: NSTableCellView {
		let grip = AccountDragGrip()
		private let host: NSHostingView<Row>
		private let gripWidth: NSLayoutConstraint

		init(row: Row, identifier: NSUserInterfaceItemIdentifier) {
			host = NSHostingView(rootView: row)
			gripWidth = grip.widthAnchor.constraint(equalToConstant: 42)
			super.init(frame: .zero)
			self.identifier = identifier
			grip.translatesAutoresizingMaskIntoConstraints = false
			host.translatesAutoresizingMaskIntoConstraints = false
			addSubview(grip)
			addSubview(host)
			NSLayoutConstraint.activate([
				grip.leadingAnchor.constraint(equalTo: leadingAnchor), grip.topAnchor.constraint(equalTo: topAnchor),
				grip.bottomAnchor.constraint(equalTo: bottomAnchor), gripWidth,
				host.leadingAnchor.constraint(equalTo: grip.trailingAnchor), host.trailingAnchor.constraint(equalTo: trailingAnchor),
				host.topAnchor.constraint(equalTo: topAnchor), host.bottomAnchor.constraint(equalTo: bottomAnchor),
			])
		}

		required init?(coder: NSCoder) { nil }

		func update(row: Row, table: NSTableView, name: String, canReorder: Bool) {
			host.rootView = row
			grip.table = table
			grip.setAccessibilityLabel("Reorder \(name)")
			grip.isHidden = !canReorder
			gripWidth.constant = canReorder ? 42 : 0
		}
	}
}

private final class AccountDragGrip: NSView {
	weak var table: NSTableView?

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		let icon = NSImageView()
		icon.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)
		icon.contentTintColor = .secondaryLabelColor
		icon.translatesAutoresizingMaskIntoConstraints = false
		addSubview(icon)
		NSLayoutConstraint.activate([icon.centerXAnchor.constraint(equalTo: centerXAnchor), icon.centerYAnchor.constraint(equalTo: centerYAnchor)])
		toolTip = "Drag to reorder"
		setAccessibilityElement(true)
		setAccessibilityRole(.button)
	}

	required init?(coder: NSCoder) { nil }
	override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point).map { _ in self } }
	override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
	override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
	override func mouseDown(with event: NSEvent) {
		NSCursor.closedHand.push()
		defer { NSCursor.pop() }
		table?.mouseDown(with: event)
	}
}

/// The outer Settings view scrolls the card. The table displays every row.
private final class AccountScrollView: NSScrollView {
	override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }
}
