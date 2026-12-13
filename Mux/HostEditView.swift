import Crypto
import SwiftUI

struct HostEditView: View {
    @EnvironmentObject private var store: HostStore
    @Environment(\.dismiss) private var dismiss

    @State var host: SavedHost
    @State private var secret: String = ""
    @State private var publicKey: String = ""
    @State private var portText: String
    @State private var isNew: Bool

    init(host: SavedHost) {
        _host = State(initialValue: host)
        _portText = State(initialValue: String(host.port))
        _isNew = State(initialValue: host.name.isEmpty && host.host.isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    TextField("Name (optional)", text: $host.name)
                    TextField("Host", text: $host.host)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Port", text: $portText)
                        .keyboardType(.numberPad)
                    TextField("Username", text: $host.username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("tmux session", text: $host.sessionName)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Section("Authentication") {
                    Picker("Method", selection: $host.auth) {
                        Text("Password").tag(SavedHost.Auth.password)
                        Text("Ed25519 key").tag(SavedHost.Auth.key)
                    }
                    .pickerStyle(.segmented)
                    if host.auth == .password {
                        SecureField("Password", text: $secret)
                    } else {
                        Button("Generate new Ed25519 key") { generateKey() }
                        if !publicKey.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Add this public key to the server's ~/.ssh/authorized_keys:")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(publicKey)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                Button("Copy public key") {
                                    UIPasteboard.general.string = publicKey
                                }
                                .font(.caption)
                            }
                        }
                    }
                }
            }
            .navigationTitle(isNew ? "New Host" : "Edit Host")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        host.port = Int(portText) ?? 22
                        store.upsert(host)
                        if !secret.isEmpty { store.setSecret(secret, for: host) }
                        dismiss()
                    }
                    .disabled(host.host.isEmpty || host.username.isEmpty)
                }
            }
            .onAppear {
                secret = store.secret(for: host) ?? ""
                if host.auth == .key, let data = Data(base64Encoded: secret),
                   let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) {
                    publicKey = Self.sshPublicKey(key.publicKey)
                }
            }
        }
    }

    private func generateKey() {
        let key = Curve25519.Signing.PrivateKey()
        secret = key.rawRepresentation.base64EncodedString()
        publicKey = Self.sshPublicKey(key.publicKey)
    }

    static func sshPublicKey(_ key: Curve25519.Signing.PublicKey) -> String {
        func appendString(_ data: inout Data, _ s: Data) {
            var len = UInt32(s.count).bigEndian
            withUnsafeBytes(of: &len) { data.append(contentsOf: $0) }
            data.append(s)
        }
        var blob = Data()
        appendString(&blob, Data("ssh-ed25519".utf8))
        appendString(&blob, key.rawRepresentation)
        return "ssh-ed25519 " + blob.base64EncodedString()
    }
}