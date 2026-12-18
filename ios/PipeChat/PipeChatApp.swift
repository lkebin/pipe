import SwiftUI

@main
struct PipeChatApp: App {
	@StateObject private var client = BridgeClient()
	var body: some Scene {
		WindowGroup {
			ContentView().environmentObject(client)
				.task {
					if let t = ProcessInfo.processInfo.environment["PIPE_BRIDGE_TOKEN"], !t.isEmpty {
						client.token = t
						if let h = ProcessInfo.processInfo.environment["PIPE_BRIDGE_HOST"] { client.host = h }
						client.connect()
					}
				}
		}
	}
}