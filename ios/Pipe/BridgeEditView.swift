import SwiftUI

/// Add / edit bridge form (name / host / port / token).
struct BridgeEditView: View {
	@EnvironmentObject private var client: BridgeClient
	@Environment(\.dismiss) private var dismiss
	@State private var name: String
	@State private var host: String
	@State private var port: String
	@State private var token: String
	@State private var insecure: Bool
	@State private var showToken = false
	private let editing: BridgeProfile?

	init(name: String = "", host: String = "", port: String = "7473", token: String = "") {
		editing = nil
		_name = State(initialValue: name)
		_host = State(initialValue: host)
		_port = State(initialValue: port)
		_token = State(initialValue: token)
		_insecure = State(initialValue: true)
	}

	init(editing profile: BridgeProfile) {
		editing = profile
		_name = State(initialValue: profile.name)
		_host = State(initialValue: profile.host)
		_port = State(initialValue: profile.port)
		_token = State(initialValue: profile.token)
		_insecure = State(initialValue: profile.insecure)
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
					HStack(spacing: 8) {
						Group {
							if showToken {
								TextField("Token", text: $token)
							} else {
								SecureField("Token", text: $token)
							}
						}
						.textInputAutocapitalization(.never).autocorrectionDisabled()
						// .oneTimeCode opts out of password AutoFill / the "Save Password?" prompt.
						.textContentType(.oneTimeCode)
						.accessibilityIdentifier("tokenField")
						Button {
							showToken.toggle()
						} label: {
							Image(systemName: showToken ? "eye.slash" : "eye")
								.foregroundStyle(.secondary)
						}
						.buttonStyle(.borderless)
						.accessibilityLabel(showToken ? "Hide token" : "Show token")
						.accessibilityIdentifier("toggleTokenVisibility")
					}
				}
				Section {
					Toggle("Allow insecure certificates", isOn: $insecure)
						.accessibilityIdentifier("insecureToggle")
				} footer: {
					Text("On by default: accepts the bridge's self-signed certificate without verification. Turn off to require normal TLS verification.")
				}
				Section {
					Button("Save & Connect") { save(connect: true) }
						.disabled(!valid)
						.accessibilityIdentifier("saveAndConnect")
					Button("Save") { save(connect: false) }
						.disabled(!valid)
				}
			}
			.navigationTitle(editing == nil ? "Add Bridge" : "Edit Bridge")
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button("Cancel") { dismiss() }
				}
			}
		}
	}

	private func save(connect: Bool) {
		let trimmedName = name.trimmingCharacters(in: .whitespaces)
		let trimmedHost = host.trimmingCharacters(in: .whitespaces)
		let trimmedPort = port.trimmingCharacters(in: .whitespaces)
		let trimmedToken = token.trimmingCharacters(in: .whitespaces)

		let profile: BridgeProfile
		if var existing = editing {
			// If the name was auto-derived from the old host, keep it in sync.
			let nameWasHost = existing.name.isEmpty || existing.name == existing.host
			let nameUnchanged = trimmedName == existing.name
			existing.name = trimmedName.isEmpty ? trimmedHost : ((nameWasHost && nameUnchanged) ? trimmedHost : trimmedName)
			existing.host = trimmedHost
			existing.port = trimmedPort
			existing.token = trimmedToken
			existing.insecure = insecure
			client.updateBridge(existing)
			profile = existing
		} else {
			profile = client.addBridge(name: trimmedName, host: trimmedHost, port: trimmedPort, token: trimmedToken, insecure: insecure)
		}
		dismiss()
		if connect { client.connect(to: profile) }
	}
}