import Foundation
import MailflareCore
@testable import Sentlu

@main
struct AssistantTests {
	@MainActor
	static func wait(_ condition: () -> Bool) async throws {
		for _ in 0..<250 {
			if condition() { return }
			try await Task.sleep(for: .milliseconds(20))
		}
		throw AIError(message: "Timed out waiting for the assistant.")
	}

	@MainActor
	static func request(_ chat: AIChatModel) async throws -> UUID {
		try await wait { chat.messages.last?.tools.last?.status == .waiting }
		return chat.messages.last!.tools.last!.approval!.requestID!
	}

	@MainActor
	static func main() async throws {
		let url = CommandLine.arguments[1]
		let directory = ChatFiles.supportDirectory
		precondition(directory.path == ProcessInfo.processInfo.environment["SENTLU_DATA_DIR"])
		let a = Account(id: UUID().uuidString, email: "a@fixture.invalid", displayName: "A", serverUrl: url)
		let b = Account(id: UUID().uuidString, email: "b@fixture.invalid", displayName: "B", serverUrl: url)

		let defaults = UserDefaults.standard
		defaults.setVolatileDomain(["ai.providers": Data("[]".utf8), "mcp.servers": Data("[]".utf8)], forName: UserDefaults.argumentDomain)
		defer { if let domain = Bundle.main.bundleIdentifier { defaults.removePersistentDomain(forName: domain) } }
		let store = MailStore()
		store.account = a
		var provider = AIProviderConfig(preset: .custom)
		provider.model = "fixture"
		provider.customBaseURL = url
		store.ai.save(provider, key: "fixture-key")
		defer { store.ai.remove(provider.id) }

		var server = MCPServer(name: "Fixture", url: url + "/mcp", auth: .none)
		precondition(store.mcp.save(server, secret: "") == nil)
		defer { store.mcp.remove(server.id) }
		let advertised = try await store.mcp.tools(of: server)
		precondition(advertised.first?.readOnly == true)
		let chat = store.chat

		let original = directory.appendingPathComponent("note.txt")
		try Data("Account A attachment".utf8).write(to: original)
		let aFile = try ChatFiles.ingest(original, account: a.id)
		let bFile = try ChatFiles.ingest(original, account: b.id)
		let bFileURL = directory.appendingPathComponent("ChatFiles/\(b.id)/\(bFile.id)/note.txt")
		chat.send("First request", attachments: [aFile], store: store)
		let stale = try await request(chat)
		let firstChat = chat.history.first!
		store.account = b
		chat.loadHistory(accountID: b.id)
		chat.send("Second request", store: store)
		let current = try await request(chat)
		precondition(current != stale)
		chat.decide(stale, .always)
		chat.decide(current, .denied)
		try await wait { !chat.busy }
		precondition(chat.messages.first?.text == "Second request")
		precondition(chat.history.count == 1)
		precondition(store.mcp.server(named: "Fixture")!.allowedTools.isEmpty)

		store.account = a
		chat.loadHistory(accountID: a.id)
		chat.open(firstChat)
		chat.send("Changed connection", store: store)
		let change = try await request(chat)
		server.url = url + "/changed"
		precondition(store.mcp.save(server, secret: "") == nil)
		chat.decide(change, .always)
		try await wait { !chat.busy }
		precondition(store.mcp.server(named: "Fixture")!.allowedTools.isEmpty)

		server.url = url + "/mcp"
		precondition(store.mcp.save(server, secret: "") == nil)
		chat.send("Allowed request", store: store)
		chat.decide(try await request(chat), .allowed)
		try await wait { !chat.busy }

		chat.send("Open another chat", store: store)
		let switching = try await request(chat)
		chat.open(firstChat)
		chat.decide(switching, .allowed)
		chat.send("Delete while waiting", store: store)
		let deleting = try await request(chat)
		chat.delete(chat.history.first!)
		chat.decide(deleting, .allowed)
		try await Task.sleep(for: .milliseconds(30))
		precondition(chat.history.isEmpty && chat.messages.isEmpty && !chat.busy)

		let fileOnLogout = try ChatFiles.ingest(original, account: a.id)
		chat.send("Sign out while waiting", attachments: [fileOnLogout], store: store)
		let logout = try await request(chat)
		try chat.forget(account: a.id)
		chat.decide(logout, .always)
		try await Task.sleep(for: .milliseconds(30))
		let files = FileManager.default
		precondition(!files.fileExists(atPath: directory.appendingPathComponent("ai-chats-\(a.id).json").path))
		precondition(!files.fileExists(atPath: directory.appendingPathComponent("ChatFiles/\(a.id)").path))
		precondition(files.fileExists(atPath: bFileURL.path))
		precondition(files.fileExists(atPath: directory.appendingPathComponent("ai-chats-\(b.id).json").path))

		let legacy = directory.appendingPathComponent("ChatFiles/\(UUID().uuidString)")
		try files.createDirectory(at: legacy, withIntermediateDirectories: true)
		try Data("unreferenced old copy".utf8).write(to: legacy.appendingPathComponent("note.txt"))
		let corrupt = directory.appendingPathComponent("ai-chats-\(b.id).json")
		try Data("corrupt archive".utf8).write(to: corrupt)
		try chat.forget(account: b.id)
		precondition(!files.fileExists(atPath: legacy.path) && !files.fileExists(atPath: bFileURL.path))
	}
}
