import Foundation
import Security

/// A saved pipe-bridge endpoint.
struct BridgeProfile: Identifiable, Codable, Hashable {
	var id: UUID = UUID()
	var name: String
	var host: String
	var port: String
	var token: String
	/// When true (default) the bridge's self-signed certificate is accepted
	/// without verification. Disable to require normal TLS verification.
	var insecure: Bool = true

	init(id: UUID = UUID(), name: String, host: String, port: String, token: String, insecure: Bool = true) {
		self.id = id
		self.name = name
		self.host = host
		self.port = port
		self.token = token
		self.insecure = insecure
	}

	enum CodingKeys: String, CodingKey { case id, name, host, port, token, insecure }

	init(from decoder: Decoder) throws {
		let c = try decoder.container(keyedBy: CodingKeys.self)
		id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
		name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
		host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
		port = try c.decodeIfPresent(String.self, forKey: .port) ?? "7473"
		token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
		// Profiles saved before this field existed default to insecure.
		insecure = try c.decodeIfPresent(Bool.self, forKey: .insecure) ?? true
	}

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