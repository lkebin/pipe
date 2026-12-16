import SwiftUI

@main
struct MuxChatApp: App {
	@StateObject private var client = BridgeClient()
	var body: some Scene {
		WindowGroup {
			ContentView().environmentObject(client)
				.task {
					if let t = ProcessInfo.processInfo.environment["MUX_BRIDGE_TOKEN"], !t.isEmpty {
						client.token = t
						if let h = ProcessInfo.processInfo.environment["MUX_BRIDGE_HOST"] { client.host = h }
						client.connect()
					}
				}
		}
	}
}