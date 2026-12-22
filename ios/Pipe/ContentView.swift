import SwiftUI

/// Navigation route within the app.
enum Route: Hashable {
	case bridge(BridgeProfile)
	case chat(SessionInfo)
}

/// Sheet being presented on the bridge list (add or edit).
private enum BridgeSheet: Identifiable {
	case add(name: String, host: String, port: String)
	case edit(BridgeProfile)

	var id: String {
		switch self {
		case .add(let name, let host, let port): return "add-\(name)-\(host)-\(port)"
		case .edit(let b): return "edit-\(b.id.uuidString)"
		}
	}
}

struct ContentView: View {
	@EnvironmentObject private var client: BridgeClient
	@StateObject private var discovery = BridgeDiscovery()
	@Environment(\.scenePhase) private var scenePhase
	@State private var bridgeSheet: BridgeSheet?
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
		.sheet(item: $bridgeSheet) { sheet in
			switch sheet {
			case .add(let name, let host, let port):
				BridgeEditView(name: name, host: host, port: port)
					.environmentObject(client)
			case .edit(let profile):
				BridgeEditView(editing: profile)
					.environmentObject(client)
			}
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
					.swipeActions(edge: .trailing, allowsFullSwipe: false) {
						Button(role: .destructive) {
							client.removeBridge(b)
						} label: {
							Label("Delete", systemImage: "trash")
						}
					}
					.swipeActions(edge: .leading) {
						Button {
							bridgeSheet = .edit(b)
						} label: {
							Label("Edit", systemImage: "pencil")
						}
						.tint(.blue)
					}
				}
			}

			if !discovery.services.isEmpty {
				Section("Discovered on LAN") {
					ForEach(discovery.services) { s in
						Button {
							bridgeSheet = .add(name: s.name, host: s.host, port: s.port)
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
					bridgeSheet = .add(name: "", host: "", port: "7473")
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