import Foundation
import MailflareCore
import Security

extension CredentialStore {
	func read(accountId: String) throws -> String? { load(accountId: accountId) }
}

/// Account secrets (app passwords or device keys) live in the Keychain, keyed by the core's
/// account id. The core asks for them per request and never writes them to its database.
final class KeychainCredentialStore: CredentialStore {
	private let service: String

	init(service: String = "account") {
		self.service = "\(LocalProfile.identifier).\(service)"
	}

	private func query(_ accountId: String) -> [String: Any] {
		[kSecClass as String: kSecClassGenericPassword,
		 kSecAttrService as String: service,
		 kSecAttrAccount as String: accountId]
	}

	func load(accountId: String) -> String? {
		try? read(accountId: accountId)
	}

	func read(accountId: String) throws -> String? {
		var request = query(accountId)
		request[kSecReturnData as String] = true
		request[kSecMatchLimit as String] = kSecMatchLimitOne
		var item: CFTypeRef?
		let status = SecItemCopyMatching(request as CFDictionary, &item)
		if status == errSecItemNotFound { return nil }
		guard status == errSecSuccess, let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
			throw CoreError.Storage(message: "Sentlu couldn’t read the saved password from your keychain.")
		}
		return value
	}

	func save(accountId: String, secret: String) -> Bool {
		let data = Data(secret.utf8)
		let status = SecItemUpdate(query(accountId) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
		if status == errSecSuccess { return true }
		guard status == errSecItemNotFound else { return false }
		var insert = query(accountId)
		insert[kSecValueData as String] = data
		insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
		return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
	}

	func delete(accountId: String) {
		_ = remove(accountId: accountId)
	}

	func remove(accountId: String) -> Bool {
		let status = SecItemDelete(query(accountId) as CFDictionary)
		return status == errSecSuccess || status == errSecItemNotFound
	}
}
