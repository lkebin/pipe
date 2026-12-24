import SwiftUI

/// Sessions for one bridge. Connection attempts (and retries) happen only while
/// this screen is on top; leaving it (back to the bridge list) stops them.
struct SessionsView: View {
	@EnvironmentObject private var client: BridgeClient
	let bridge: BridgeProfile
	@State private var showNewSession = false

	var body: some View {
		Group {
			switch client.state {
			case .connected:
				sessionList
			case .failed(let msg):
				ContentUnavailableView {
					Label("Can't connect", systemImage: "exclamationmark.triangle")
				} description: {
					Text(msg)
				} actions: {
					Button("Retry") { client.connect(to: bridge) }
				}
			default: // connecting / disconnected
				VStack(spacing: 12) {
					ProgressView()
					Text("Connecting to \(bridge.displayName)…")
						.font(.callout)
						.foregroundStyle(.secondary)
				}
				.frame(maxWidth: .infinity, maxHeight: .infinity)
			}
		}
		.navigationTitle("")
		.navigationBarTitleDisplayMode(.inline)
		.toolbar {
			if client.state == .connected {
				ToolbarItem(placement: .primaryAction) {
					Button {
						showNewSession = true
					} label: {
						Image(systemName: "plus")
					}
					.accessibilityLabel("New session")
					.accessibilityIdentifier("newSession")
				}
			}
			ToolbarItem(placement: .principal) {
				VStack(spacing: 1) {
					Text(bridge.displayName).font(.headline).lineLimit(1)
					Text("\(bridge.host):\(bridge.port)")
						.font(.caption2)
						.foregroundStyle(.secondary)
						.lineLimit(1)
				}
			}
		}
		.sheet(isPresented: $showNewSession) {
			NewSessionView()
				.environmentObject(client)
		}
		.onAppear {
			// Connect when entering (or re-entering after a failure); keep the
			// existing connection when just popping back from a chat.
			if client.currentBridgeID != bridge.id || (client.state != .connected && client.state != .connecting) {
				client.connect(to: bridge)
			}
		}
	}

	private var sessionList: some View {
		List {
			if client.sessions.isEmpty {
				ContentUnavailableView("No sessions", systemImage: "bubble.left.and.bubble.right",
									   description: Text("Run pi with the pi-pipe extension to register a session."))
			}
			ForEach(client.sessions) { s in
				NavigationLink(value: Route.chat(s)) {
					HStack(spacing: 10) {
						VStack(alignment: .leading, spacing: 3) {
							Text(s.title).font(.headline).lineLimit(1)
							if let sub = s.subtitle { Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
						}
						Spacer(minLength: 0)
						Circle()
							.fill(Self.statusColor(s.status))
							.frame(width: 10, height: 10)
							.accessibilityLabel(s.status ?? "offline")
					}
				}
			}
		}
		.refreshable {
			client.refresh()
			// Give the bridge a beat to answer before the spinner retracts.
			try? await Task.sleep(nanoseconds: 400_000_000)
		}
	}

	private static func statusColor(_ status: String?) -> Color {
		switch status {
		case "running": return PipeTheme.successColor
		case "idle": return .yellow
		default: return .gray
		}
	}
}