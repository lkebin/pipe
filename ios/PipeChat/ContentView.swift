import SwiftUI

struct ContentView: View {
	@EnvironmentObject private var client: BridgeClient
	@StateObject private var discovery = BridgeDiscovery()
	@Environment(\.scenePhase) private var scenePhase
	@State private var showAddBridge = false
	@State private var addPrefill: (name: String, host: String, port: String) = ("", "", "7777")

	var body: some View {
		NavigationStack {
			Group {
				switch client.state {
				case .connected:
					sessionList
				default:
					bridgeList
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
		.sheet(isPresented: $showAddBridge) {
			BridgeEditView(name: addPrefill.name, host: addPrefill.host, port: addPrefill.port)
				.environmentObject(client)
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
						client.connect(to: b)
					} label: {
						HStack {
							VStack(alignment: .leading, spacing: 2) {
								Text(b.displayName).font(.body)
								Text("\(b.host):\(b.port)").font(.caption).foregroundStyle(.secondary)
							}
							Spacer()
							if client.currentBridgeID == b.id {
								switch client.state {
								case .connecting:
									ProgressView()
								case .failed:
									Image(systemName: "exclamationmark.circle")
										.foregroundStyle(.red)
										.accessibilityLabel("unreachable")
								default:
									EmptyView()
								}
							}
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

			if case .failed(let msg) = client.state {
				Section {
					Text(msg).foregroundStyle(.red)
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

	private func statusColor(_ status: String?) -> Color {
		switch status {
		case "running": return .green
		case "idle": return .yellow
		default: return .gray
		}
	}

	private var sessionList: some View {
		List {
			if client.sessions.isEmpty {
				ContentUnavailableView("No sessions", systemImage: "bubble.left.and.bubble.right",
									   description: Text("Run pi with the pi-pipe extension to register a session."))
			}
			ForEach(client.sessions) { s in
				NavigationLink(value: s) {
					HStack(spacing: 10) {
						VStack(alignment: .leading, spacing: 3) {
							Text(s.title).font(.headline).lineLimit(1)
							if let sub = s.subtitle { Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
						}
						Spacer(minLength: 0)
						Circle()
							.fill(statusColor(s.status))
							.frame(width: 10, height: 10)
							.accessibilityLabel(s.status ?? "offline")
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