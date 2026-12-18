import SwiftUI

struct ContentView: View {
	@EnvironmentObject private var client: BridgeClient
	@StateObject private var discovery = BridgeDiscovery()
	@Environment(\.scenePhase) private var scenePhase

	var body: some View {
		NavigationStack {
			Group {
				switch client.state {
				case .connected:
					sessionList
				default:
					connectForm
				}
			}
			// Destination registered at stack level so it survives root content
			// switches (state flaps during reconnect) — avoids the yellow
			// "no matching navigationDestination" placeholder.
			.navigationDestination(for: SessionInfo.self) { s in
				ChatView(session: s)
			}
		}
		.onChange(of: scenePhase) { _, phase in
			if phase == .active {
				client.checkConnection()
				if client.state != .connected { discovery.start() } // refresh Bonjour browse
			}
		}
	}

	private var connectForm: some View {
		Form {
			if !discovery.services.isEmpty {
				Section("Discovered on LAN") {
					ForEach(discovery.services) { s in
						Button {
							client.host = s.host
							client.port = s.port
						} label: {
							HStack {
								VStack(alignment: .leading, spacing: 2) {
									Text(s.name).font(.body)
									Text("\(s.host):\(s.port)").font(.caption).foregroundStyle(.secondary)
								}
								Spacer()
								if client.host == s.host && client.port == s.port {
									Image(systemName: "checkmark").foregroundStyle(.tint)
								}
							}
						}
					}
				}
			}
			Section("pipe-bridge") {
				TextField("Host", text: $client.host)
					.textInputAutocapitalization(.never).autocorrectionDisabled()
				TextField("Port", text: $client.port).keyboardType(.numberPad)
				TextField("Token", text: $client.token)
					.textInputAutocapitalization(.never).autocorrectionDisabled()
			}
			Section {
				Button("Connect") { client.connect() }
				if !client.token.isEmpty {
					Button("Forget saved credentials", role: .destructive) { client.forgetCredentials() }
				}
			} footer: {
				if case .failed(let msg) = client.state {
					Text(msg).foregroundStyle(.red)
				} else if client.state == .connecting {
					Text("Connecting…")
				}
			}
		}
		.navigationTitle("Pipe")
		.task { discovery.start() }
		.onDisappear { discovery.stop() }
	}

	private var sessionList: some View {
		List {
			if client.sessions.isEmpty {
				ContentUnavailableView("No sessions", systemImage: "bubble.left.and.bubble.right",
									   description: Text("Run pi with the pi-pipe extension to register a session."))
			}
			ForEach(client.sessions) { s in
				NavigationLink(value: s) {
					VStack(alignment: .leading, spacing: 3) {
						HStack {
							Text(s.title).font(.headline).lineLimit(1)
							Spacer()
							Text(s.status ?? "")
								.font(.caption)
								.foregroundStyle(s.status == "idle" ? .green : .secondary)
						}
						if let sub = s.subtitle { Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
					}
				}
			}
		}
		.navigationTitle("Sessions")
		.toolbar {
			ToolbarItem(placement: .topBarTrailing) {
				Button("Refresh") { client.refresh() }
			}
			ToolbarItem(placement: .topBarLeading) {
				Button("Disconnect") { client.disconnect() }
			}
		}
	}
}