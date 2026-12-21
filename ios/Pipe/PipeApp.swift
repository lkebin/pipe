import SwiftUI

@main
struct PipeApp: App {
	@StateObject private var client = BridgeClient()
	var body: some Scene {
		WindowGroup {
			ContentView()
				.environmentObject(client)
				.tint(PipeTheme.accentColor)
		}
	}
}