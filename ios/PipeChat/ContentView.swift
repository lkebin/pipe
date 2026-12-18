import SwiftUI

/// Navigation route within the app.
enum Route: Hashable {
	case bridge(BridgeProfile)
	case chat(SessionInfo)
}

struct ContentView: View {
	@EnvironmentObject private var client: BridgeClient
	@StateObject private var discovery = BridgeDiscovery()
	@Environment(\.scenePhase) private var scenePhase
	@State private var showAddBridge = false
	@State private var addPrefill: (name: String, host: String, port: String) = ("", "", "7777")
	@State private var path: [Route] = []
	@State private var didHandleEnv = false

	var body: some View {
		NavigationStack(path: $path) {
			bridgeList
				.navigationDestination(for: Route.self) { route in
					switch route {
					case .bridge(let b):
						SessionsView(bridge: b)
					case .chat(let s):
						ChatView(session: s)
					}
				}
		}
		.onChange(of: scenePhase) { _, phase in
			if phase == .active {
				client.checkConnection() // no-op unless a bridge screen is open
				if path.isEmpty { discovery.start() }
			}
		}
		.onChange(of: path) { _, newPath in
			// Leaving the bridge (back to the list) stops connection attempts.
			if newPath.isEmpty { client.disconnect() }
		}
		.sheet(isPresented: $showAddBridge) {
			BridgeEditView(name: addPrefill.name, host: addPrefill.host, port: addPrefill.port)
				.environmentObject(client)
		}
		.task {
			// Dev / UI-test convenience: PIPE_BRIDGE_TOKEN opens that bridge directly.
			guard !didHandleEnv, let env = BridgeClient.envProfile() else { return }
			didHandleEnv = true
			let bridge = client.ensureBridge(env)
			if path.isEmpty { path = [.bridge(bridge)] }
		}
	}

	private var bridgeList: some View {
		List {
			Section("Bridges") {
				if client.bridges.isEmpty {
					Text("No bridges yet. Add one with + or pick a discovered bridge below.")
						.font(.caption)
						.foregroundStyle(.secondary)
				}
				ForEach(client.bridges) { b in
					Button {
						path.append(.bridge(b))
					} label: {
						HStack {
							VStack(alignment: .leading, spacing: 2) {
								Text(b.displayName).font(.body)
								Text("\(b.host):\(b.port)").font(.caption).foregroundStyle(.secondary)
							}
							Spacer()
							Image(systemName: "chevron.right")
								.font(.caption.weight(.semibold))
								.foregroundStyle(.tertiary)
						}
					}
					.foregroundStyle(.primary)
				}
				.onDelete { offsets in
					offsets.forEach { client.removeBridge(client.bridges[$0]) }
				}
			}

			if !discovery.services.isEmpty {
				Section("Discovered on LAN") {
					ForEach(discovery.services) { s in
						Button {
							addPrefill = (name: s.name, host: s.host, port: s.port)
							showAddBridge = true
						} label: {
							VStack(alignment: .leading, spacing: 2) {
								Text(s.name).font(.body)
								Text("\(s.host):\(s.port)").font(.caption).foregroundStyle(.secondary)
							}
						}
						.foregroundStyle(.primary)
					}
				}
			}
		}
		.navigationTitle("Pipe")
		.toolbar {
			ToolbarItem(placement: .topBarTrailing) {
				Button {
					addPrefill = ("", "", "7777")
					showAddBridge = true
				} label: {
					Image(systemName: "plus")
				}
				.accessibilityIdentifier("addBridge")
			}
		}
		.task { discovery.start() }
		.onDisappear { discovery.stop() }
	}
}