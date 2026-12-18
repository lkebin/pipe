import Foundation
import Security

/// Minimal Keychain storage for the bridge connection credentials.
enum Keychain {
	private static let service = "cn.liukebin.pipechat"
	private static let account = "bridge"

	struct Credentials: Codable {
		var host: String
		var port: String
		var token: String
	}

	static func save(_ creds: Credentials) {
		guard let data = try? JSONEncoder().encode(creds) else { return }
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
		]
		SecItemDelete(query as CFDictionary)
		var add = query
		add[kSecValueData as String] = data
		add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
		SecItemAdd(add as CFDictionary, nil)
	}

	static func load() -> Credentials? {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
			kSecReturnData as String: true,
			kSecMatchLimit as String: kSecMatchLimitOne,
		]
		var item: CFTypeRef?
		guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
			  let data = item as? Data,
			  let creds = try? JSONDecoder().decode(Credentials.self, from: data) else { return nil }
		return creds
	}

	static func delete() {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
		]
		SecItemDelete(query as CFDictionary)
	}
}