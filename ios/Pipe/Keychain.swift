import Foundation
import Security

/// A saved pipe-bridge endpoint.
struct BridgeProfile: Identifiable, Codable, Hashable {
	var id: UUID = UUID()
	var name: String
	var host: String
	var port: String
	var token: String

	var displayName: String {
		name.isEmpty ? host : name
	}
}

/// Keychain storage for saved bridge profiles.
enum Keychain {
	private static let service = "cn.liukebin.pipe"
	private static let account = "bridges"

	private static func query(_ account: String) -> [String: Any] {
		[
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
		]
	}

	private static func read(_ account: String) -> Data? {
		var q = query(account)
		q[kSecReturnData as String] = true
		q[kSecMatchLimit as String] = kSecMatchLimitOne
		var item: CFTypeRef?
		guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
		return item as? Data
	}

	private static func write(_ account: String, _ data: Data) {
		let q = query(account)
		let attrs: [String: Any] = [kSecValueData as String: data]
		let status = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
		if status == errSecItemNotFound {
			var add = q
			add[kSecValueData as String] = data
			// Device-only: the bridge token grants control of the desktop agent
			// and must not leave the device via backups.
			add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
			SecItemAdd(add as CFDictionary, nil)
		}
	}

	// MARK: - Bridge profiles

	static func loadBridges() -> [BridgeProfile] {
		guard let data = read(account) else { return [] }
		return (try? JSONDecoder().decode([BridgeProfile].self, from: data)) ?? []
	}

	static func saveBridges(_ bridges: [BridgeProfile]) {
		guard let data = try? JSONEncoder().encode(bridges) else { return }
		write(account, data)
	}
}