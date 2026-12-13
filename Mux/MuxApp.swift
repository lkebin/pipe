import SwiftUI

@main
struct MuxApp: App {
    @StateObject private var model = SessionModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .task { await model.autoConnectFromEnvironmentIfPresent() }
        }
    }
}