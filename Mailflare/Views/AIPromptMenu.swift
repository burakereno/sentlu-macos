import SwiftUI
import MailflareCore

struct AIPromptMenu: View {
	@Environment(MailStore.self) private var store

	let controller: ComposerController
	/// The reply as it stands, as HTML.
	let html: String
	let message: MessageSummary
	/// Keep the reply expanded while the prompt editor is open or a rewrite is running.
	@Binding var isOpen: Bool
	@Binding var isRunning: Bool

	/// The popup for a new prompt (nil target) or an edited one.
	@State private var editTarget: AIPrompt?
	@State private var task: Task<Void, Never>?
	var body: some View {
		TitlebarMenu(icon: .sparkles, help: isRunning ? "Rewriting…" : "Rewrite with AI", isEnabled: !isRunning) {
			if store.ai.isConfigured {
				let prompts = store.aiPrompts.prompts
				Section("Rewrite reply") {
					ForEach(prompts) { prompt in Button(prompt.name) { run(prompt) } }
				}
				if !prompts.isEmpty {
					Menu("Edit Prompt") {
						ForEach(prompts) { prompt in Button(prompt.name) { openEditor(prompt) } }
					}
					Menu("Delete Prompt") {
						ForEach(prompts) { prompt in
							Button(prompt.name, role: .destructive) { store.aiPrompts.remove(prompt.id) }
						}
					}
				}
			} else {
				Text("Add an AI provider in Settings to rewrite replies.")
			}
			Divider()
			Button("Add your own prompt…") { openEditor(nil) }
		}
		.opacity(isRunning ? 0 : 1)
		.overlay {
			if isRunning { ProgressView("Rewriting…").labelsHidden().controlSize(.small) }
		}
		.sheet(isPresented: $isOpen) { AIPromptEditor(editing: editTarget) }
	}

	private func openEditor(_ prompt: AIPrompt?) {
		editTarget = prompt
		isOpen = true
	}

	private func run(_ prompt: AIPrompt) {
		let text = PreviewText.plain(html).trimmingCharacters(in: .whitespacesAndNewlines)
		guard !isRunning, !text.isEmpty else {
			if text.isEmpty { store.banner = "Write something in the reply first; AI rewrites what is there." }
			return
		}
		guard let client = store.ai.writerClient(providerID: prompt.providerID, model: prompt.model) else {
			store.banner = "Add an AI provider in Settings to rewrite replies."
			return
		}
		var draft = ComposeDraft()
		draft.subject = "Re: \(message.subject)"
		draft.to = message.fromEmail
		draft.body = html
		draft.quotedHTML = store.detail.flatMap { $0.summary.id == message.id ? $0.html : nil } ?? ""
		let instructions = store.ai.writerInstructions
		let instruction = "\(prompt.prompt)\nReturn the whole revised reply. Keep the same language unless asked to change it."
		isRunning = true
		task = Task {
			defer { isRunning = false }
			do {
				let result = try await AIWriter.write(client: client, prompt: instruction, draft: draft, instructions: instructions)
				guard !Task.isCancelled else { return }
				controller.replaceAll(html: result)
			} catch is CancellationError {
			} catch {
				store.banner = "AI couldn't rewrite your reply: \((error as? AIError)?.message ?? error.localizedDescription)"
			}
		}
	}
}

/// The popup that adds a rewrite prompt: its name, the instruction, and the model to run it on.
struct AIPromptEditor: View {
	@Environment(MailStore.self) private var store
	@Environment(\.dismiss) private var dismiss

	/// The prompt being edited; nil adds a new one.
	var editing: AIPrompt?

	@State private var name = ""
	@State private var prompt = ""
	/// "" follows AI Writer's model; otherwise "providerID|model".
	@State private var modelChoice = ""
	@FocusState private var nameFocused: Bool

	private var isValid: Bool {
		!name.trimmingCharacters(in: .whitespaces).isEmpty && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
	}

	var body: some View {
		ModalScaffold(title: editing == nil ? "New AI Prompt" : "Edit AI Prompt", width: 440) {
			VStack(alignment: .leading, spacing: 16) {
				VStack(alignment: .leading, spacing: 6) {
					label("Name")
					TextField("Make it firmer", text: $name)
						.textFieldStyle(.card)
						.focused($nameFocused)
				}
				VStack(alignment: .leading, spacing: 6) {
					label("Prompt")
					TextField("Rewrite the reply so it declines politely but firmly…", text: $prompt, axis: .vertical)
						.lineLimit(4...10)
						.textFieldStyle(.card)
				}
				VStack(alignment: .leading, spacing: 6) {
					label("AI model")
					Picker("", selection: $modelChoice) {
						Text("Same as AI Writer").tag("")
						ForEach(store.ai.readyProviders) { provider in
							ForEach(provider.choices, id: \.self) { model in
								Text(store.ai.readyProviders.count > 1 ? "\(provider.name) · \(model)" : model).tag("\(provider.id)|\(model)")
							}
						}
					}
					.labelsHidden()
					.pickerStyle(.menu)
				}
			}
		} footer: {
			HStack(spacing: 8) {
				Spacer()
				Button("Cancel") { dismiss() }.buttonStyle(.pill).keyboardShortcut(.cancelAction)
				Button(editing == nil ? "Add" : "Save") { save() }.buttonStyle(.pillProminent).disabled(!isValid).keyboardShortcut(.defaultAction)
			}
		}
		.onAppear {
			nameFocused = true
			guard let editing else { return }
			name = editing.name
			prompt = editing.prompt
			if let provider = editing.providerID, let model = editing.model { modelChoice = "\(provider)|\(model)" }
		}
	}

	private func label(_ text: String) -> some View {
		Text(text).font(Typography.meta.weight(.medium)).foregroundStyle(.secondary)
	}

	private func save() {
		let parts = modelChoice.split(separator: "|", maxSplits: 1).map(String.init)
		var result = editing ?? AIPrompt(name: "", prompt: "")
		result.name = name.trimmingCharacters(in: .whitespaces)
		result.prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
		result.providerID = parts.count == 2 ? parts[0] : nil
		result.model = parts.count == 2 ? parts[1] : nil
		if editing == nil { store.aiPrompts.add(result) } else { store.aiPrompts.update(result) }
		dismiss()
	}
}
