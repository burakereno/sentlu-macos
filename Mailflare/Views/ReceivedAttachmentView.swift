import AppKit
import MailflareCore
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

enum ReceivedFile {
	struct Key: Hashable {
		let account: String
		let blob: String
		let name: String?
	}

	static func name(_ attachment: Attachment) -> String {
		let forbidden = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
		let clean = attachment.displayName.components(separatedBy: forbidden).joined(separator: "_")
			.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
		return clean.isEmpty ? "attachment" : clean
	}

	static func save(_ cached: URL, to destination: URL) throws {
		let fm = FileManager.default
		if cached.standardizedFileURL == destination.standardizedFileURL { return }
		guard fm.fileExists(atPath: destination.path) else { try fm.copyItem(at: cached, to: destination); return }
		let dir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
		defer { try? fm.removeItem(at: dir) }
		let staged = dir.appendingPathComponent("attachment")
		try fm.copyItem(at: cached, to: staged)
		_ = try fm.replaceItemAt(destination, withItemAt: staged)
	}
}

struct ReceivedAttachmentView: View {
	@Environment(MailStore.self) private var store
	let attachment: Attachment
	let source: String
	@State private var focused = false
	@State private var previewURL: URL?
	@State private var previewTask: Task<Void, Never>?

	var body: some View {
		HStack(spacing: 6) {
			HStack(spacing: 6) {
				HIcon(.attachment, size: 14)
				Text(attachment.displayName).font(Typography.notice).lineLimit(1)
				Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: attachment.size), countStyle: .file))
					.font(Typography.meta).foregroundStyle(.secondary)
			}
			.accessibilityHidden(true)
			.overlay {
				AttachmentHandle(attachment: attachment, onFocus: { focused = $0 }, preview: showPreview,
								 save: { store.save(attachment, source: source) },
								 file: { try await store.attachmentURL(attachment, source: source) })
			}
			Button { store.save(attachment, source: source) } label: {
				Image(systemName: "arrow.down.to.line").imageScale(.small)
			}
			.buttonStyle(.borderless)
			.accessibilityLabel("Save \(attachment.displayName)")
			.help("Save attachment…")
		}
		.noticeSurface(radius: 10)
		.overlay { RoundedRectangle(cornerRadius: 10).stroke(focused ? Color.accentColor : .clear, lineWidth: 2).allowsHitTesting(false) }
		.quickLookPreview($previewURL)
		.onDisappear { previewTask?.cancel(); previewURL = nil }
	}

	private func showPreview() {
		previewTask?.cancel()
		previewTask = Task {
			do {
				let file = try await store.attachmentURL(attachment, source: source)
				if !Task.isCancelled { previewURL = file }
			} catch { if !Task.isCancelled { store.banner = describe(error) } }
		}
	}
}

/// A file promise lets Finder choose the final destination, even when the attachment needs downloading.
final class AttachmentFilePromise: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
	private let name: String
	private let load: @MainActor () async throws -> URL

	init(attachment: Attachment, load: @escaping @MainActor () async throws -> URL) {
		self.name = ReceivedFile.name(attachment)
		self.load = load
		super.init()
		fileType = (UTType(mimeType: attachment.mimeType) ?? UTType(filenameExtension: (name as NSString).pathExtension) ?? .data).identifier
		delegate = self
	}

	func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String { name }

	nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
		Task {
			do {
				let cached = try await load()
				try FileManager.default.copyItem(at: cached, to: url)
				completionHandler(nil)
			} catch { completionHandler(error) }
		}
	}
}

private struct AttachmentHandle: NSViewRepresentable {
	let attachment: Attachment
	let onFocus: (Bool) -> Void
	let preview: () -> Void
	let save: () -> Void
	let file: @MainActor () async throws -> URL

	func makeNSView(context: Context) -> Handle { Handle() }

	func updateNSView(_ view: Handle, context: Context) {
		view.actions = self
		view.setAccessibilityElement(true)
		view.setAccessibilityRole(.button)
		view.setAccessibilityLabel(attachment.displayName)
		view.toolTip = "Press Space to preview. Drag to Finder to save."
	}

	final class Handle: NSView, NSDraggingSource {
		var actions: AttachmentHandle?
		private var start: NSPoint?
		override var acceptsFirstResponder: Bool { true }
		override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
		override func becomeFirstResponder() -> Bool { actions?.onFocus(true); return true }
		override func resignFirstResponder() -> Bool { actions?.onFocus(false); return true }
		override func accessibilityPerformPress() -> Bool { actions?.preview(); return true }

		override func mouseDown(with event: NSEvent) {
			window?.makeFirstResponder(self)
			start = event.locationInWindow
			if event.clickCount == 2 { actions?.preview() }
		}
		override func mouseUp(with event: NSEvent) { start = nil }
		override func keyDown(with event: NSEvent) {
			if event.charactersIgnoringModifiers == " ", event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
				if !event.isARepeat { actions?.preview() }
			} else { super.keyDown(with: event) }
		}

		override func menu(for event: NSEvent) -> NSMenu? {
			let menu = NSMenu()
			menu.addItem(withTitle: "Quick Look", action: #selector(previewFile), keyEquivalent: "").target = self
			menu.addItem(withTitle: "Save Attachment…", action: #selector(saveFile), keyEquivalent: "").target = self
			return menu
		}

		@objc private func previewFile() { actions?.preview() }
		@objc private func saveFile() { actions?.save() }

		override func mouseDragged(with event: NSEvent) {
			guard let start, let actions, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) >= 4 else { return }
			self.start = nil
			let promise = AttachmentFilePromise(attachment: actions.attachment, load: actions.file)
			let item = NSDraggingItem(pasteboardWriter: promise)
			let icon = NSWorkspace.shared.icon(for: UTType(promise.fileType) ?? .data)
			let point = convert(start, from: nil)
			item.setDraggingFrame(NSRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32), contents: icon)
			beginDraggingSession(with: [item], event: event, source: self)
		}
		func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
	}
}
