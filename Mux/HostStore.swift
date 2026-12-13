import Foundation
import SwiftUI

/// A saved SSH destination. Secrets live in the Keychain, not in this model.
struct SavedHost: Identifiable, Codable, Equatable {
    enum Auth: String, Codable, Equatable {
        case password
        case key
    }

    var id: UUID = UUID()
    var name: String
    var host: String
    var port: Int = 22
    var username: String
    var sessionName: String = "mux"
    var auth: Auth = .password

    var displayTitle: String { name.isEmpty ? host : name }
    var secretKey: String { "host.\(id.uuidString).secret" }
}

/// Persisted host list (JSON in Application Support) + Keychain-backed secrets.
@MainActor
final class HostStore: ObservableObject {
    @Published var hosts: [SavedHost] = []

    private let fileURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("hosts.json")
    }()

    init() {
        load()
        // Dev/test convenience: seed a local host when MUX_SEED_HOST is set.
        if ProcessInfo.processInfo.environment["MUX_SEED_HOST"] != nil,
           !hosts.contains(where: { $0.host == "127.0.0.1" && $0.port == 2222 }) {
            let host = SavedHost(name: "Local Test", host: "127.0.0.1", port: 2222,
                                 username: "test", sessionName: "uitest", auth: .password)
            hosts.append(host)
            save()
        }
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([SavedHost].self, from: data) else { return }
        hosts = decoded
    }

    func save() {
        guard let data = try? JSONEncoder().encode(hosts) else { return }
        try? data.write(to: fileURL)
    }

    func upsert(_ host: SavedHost) {
        if let i = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[i] = host
        } else {
            hosts.append(host)
        }
        save()
    }

    func delete(_ host: SavedHost) {
        KeychainHelper.delete(host.secretKey)
        hosts.removeAll { $0.id == host.id }
        save()
    }

    func secret(for host: SavedHost) -> String? {
        KeychainHelper.readString(host.secretKey)
    }

    func setSecret(_ secret: String, for host: SavedHost) {
        KeychainHelper.saveString(secret, for: host.secretKey)
    }
}