import SwiftUI

/// Add-bridge form (name / host / port / token).
struct BridgeEditView: View {
	@EnvironmentObject private var client: BridgeClient
	@Environment(\.dismiss) private var dismiss
	@State private var name: String
	@State private var host: String
	@State private var port: String
	@State private var token: String

	init(name: String = "", host: String = "", port: String = "7777", token: String = "") {
		_name = State(initialValue: name)
		_host = State(initialValue: host)
		_port = State(initialValue: port)
		_token = State(initialValue: token)
	}

	private var valid: Bool {
		!host.trimmingCharacters(in: .whitespaces).isEmpty &&
		!port.trimmingCharacters(in: .whitespaces).isEmpty &&
		!token.trimmingCharacters(in: .whitespaces).isEmpty
	}

	var body: some View {
		NavigationStack {
			Form {
				Section("Bridge") {
					TextField("Name (optional)", text: $name)
					TextField("Host", text: $host)
						.textInputAutocapitalization(.never).autocorrectionDisabled()
						.keyboardType(.URL)
					TextField("Port", text: $port).keyboardType(.numberPad)
					TextField("Token", text: $token)
						.textInputAutocapitalization(.never).autocorrectionDisabled()
				}
				Section {
					Button("Save & Connect") { save(connect: true) }
						.disabled(!valid)
						.accessibilityIdentifier("saveAndConnect")
					Button("Save") { save(connect: false) }
						.disabled(!valid)
				}
			}
			.navigationTitle("Add Bridge")
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button("Cancel") { dismiss() }
				}
			}
		}
	}

	private func save(connect: Bool) {
		let profile = client.addBridge(
			name: name.trimmingCharacters(in: .whitespaces),
			host: host.trimmingCharacters(in: .whitespaces),
			port: port.trimmingCharacters(in: .whitespaces),
			token: token.trimmingCharacters(in: .whitespaces)
		)
		dismiss()
		if connect { client.connect(to: profile) }
	}
}