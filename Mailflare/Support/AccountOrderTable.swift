import SwiftUI
import MailflareCore

struct AccountOrderList<Row: View>: NSViewRepresentable {
	let accounts: [Account]
	let name: (Account) -> String
	let move: (String, String, Bool) -> Bool
	@ViewBuilder var row: (Account) -> Row

	private static var rowHeight: CGFloat { 58 }
	private static var pasteboardType: NSPasteboard.PasteboardType { .init("com.sentlu.account-order") }

	func makeCoordinator() -> Coordinator { Coordinator(self) }

	func makeNSView(context: Context) -> NSScrollView {
		let table = DragTable()
		table.style = .plain
		table.headerView = nil
		table.backgroundColor = .clear
		table.selectionHighlightStyle = .none
		table.draggingDestinationFeedbackStyle = .none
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
		context.coordinator.update(self, table: table)
		table.sizeLastColumnToFit()
	}

	func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
		guard let width = proposal.width else { return nil }
		return CGSize(width: width, height: CGFloat(accounts.count) * Self.rowHeight)
	}

	final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
		var parent: AccountOrderList
		// AppKit displays this temporary order until the drop succeeds or is cancelled.
		private var rows: [Account]
		private var drag: (id: String, token: String, firstRowTop: CGFloat)?
		private let cellID = NSUserInterfaceItemIdentifier("account-cell")

		init(_ parent: AccountOrderList) {
			self.parent = parent
			rows = parent.accounts
		}

		func update(_ next: AccountOrderList, table: NSTableView) {
			let previous = parent.accounts
			parent = next
			guard previous != next.accounts else { return }
			drag = nil
			rows = next.accounts
			table.reloadData()
		}

		func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

		func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
			guard rows.indices.contains(index) else { return nil }
			let account = rows[index]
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
			cell.isHidden = drag?.id == account.id
			return cell
		}

		func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
			guard parent.accounts.count > 1, parent.accounts.indices.contains(row) else { return nil }
			let token = UUID().uuidString
			drag = (rows[row].id, token, tableView.rect(ofRow: 0).minY)
			let item = NSPasteboardItem()
			item.setString(token, forType: AccountOrderList.pasteboardType)
			return item
		}

		func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
					   willBeginAt screenPoint: NSPoint, forRowIndexes indexes: IndexSet) {
			guard let source = indexes.first,
				  let cell = tableView.view(atColumn: 0, row: source, makeIfNecessary: true) as? Cell else { return }
			// Anchor the full-size preview to the row in the table's flipped coordinates.
			let frame = tableView.rect(ofRow: source)
			let preview = cell.draggingImageComponents.first?.contents
			session.enumerateDraggingItems(options: [], for: tableView, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
				item.setDraggingFrame(frame, contents: preview)
			}
			cell.isHidden = true
		}

		func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
					   endedAt screenPoint: NSPoint, operation: NSDragOperation) {
			if drag != nil {
				drag = nil
				rows = parent.accounts
				tableView.reloadData()
			}
			tableView.deselectAll(nil)
		}

		func previewDrag(in tableView: NSTableView, at point: NSPoint) {
			guard let drag, let current = rows.firstIndex(where: { $0.id == drag.id }) else { return }
			let hovered = Int(floor((point.y - drag.firstRowTop) / AccountOrderList.rowHeight))
			let slot = min(max(hovered, 0), rows.count - 1)
			guard current != slot else { return }
			let account = rows.remove(at: current)
			rows.insert(account, at: slot)
			NSAnimationContext.runAnimationGroup { context in
				context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.16
				tableView.moveRow(at: current, to: slot)
			}
		}

		func finishDrop(in tableView: NSTableView, info: any NSDraggingInfo) -> Bool {
			guard isLocalDrag(info, table: tableView) else { return false }
			previewDrag(in: tableView, at: tableView.convert(info.draggingLocation, from: nil))
			guard let drag,
				  let slot = rows.firstIndex(where: { $0.id == drag.id }),
				  let source = parent.accounts.firstIndex(where: { $0.id == drag.id }) else { return false }
			if slot != source, !parent.move(drag.id, parent.accounts[slot].id, slot < source) { return false }
			self.drag = nil
			tableView.view(atColumn: 0, row: slot, makeIfNecessary: false)?.isHidden = false
			let frame = tableView.rect(ofRow: slot)
			info.enumerateDraggingItems(options: [], for: tableView, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
				item.draggingFrame = frame
			}
			return true
		}

		func isLocalDrag(_ info: any NSDraggingInfo, table: NSTableView) -> Bool {
			guard let drag, info.draggingSource as? NSTableView === table else { return false }
			return info.draggingPasteboard.string(forType: AccountOrderList.pasteboardType) == drag.token
		}

		private func move(_ account: String, by step: Int) -> Bool {
			guard let index = parent.accounts.firstIndex(where: { $0.id == account }),
				  parent.accounts.indices.contains(index + step) else { return false }
			return parent.move(account, parent.accounts[index + step].id, step < 0)
		}
	}

	// NSTableView can skip validating a drop over the original row. Track the
	// native drag updates over the whole table so a held row can always move back.
	final class DragTable: NSTableView {
		private var coordinator: Coordinator? { dataSource as? Coordinator }

		override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
			draggingUpdated(sender)
		}

		override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
			guard let coordinator, coordinator.isLocalDrag(sender, table: self) else { return [] }
			coordinator.previewDrag(in: self, at: convert(sender.draggingLocation, from: nil))
			sender.animatesToDestination = true
			return .move
		}

		override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
			coordinator?.isLocalDrag(sender, table: self) == true
		}

		override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
			coordinator?.finishDrop(in: self, info: sender) == true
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

		// The system default uses NSTableCellView.imageView and textField.
		// This cell hosts SwiftUI, so give the native drag session its visible row.
		override var draggingImageComponents: [NSDraggingImageComponent] {
			guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return [] }
			cacheDisplay(in: bounds, to: rep)
			let content = NSImage(size: bounds.size)
			content.addRepresentation(rep)
			let image = NSImage(size: bounds.size, flipped: false) { rect in
				let shape = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
				NSColor.controlBackgroundColor.setFill()
				shape.fill()
				content.draw(in: rect)
				return true
			}
			let component = NSDraggingImageComponent(key: .icon)
			component.contents = image
			component.frame = bounds
			return [component]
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
