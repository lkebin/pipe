import SwiftUI

@main
struct PipeChatApp: App {
	@StateObject private var client = BridgeClient()
	var body: some Scene {
		WindowGroup {
			ContentView().environmentObject(client)
				.task { client.autoConnect() }
		}
	}
}