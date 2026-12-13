import SwiftUI

@main
struct MuxApp: App {
    @StateObject private var model = SessionModel()
    @StateObject private var store = HostStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(store)
                .task { await model.autoConnectFromEnvironmentIfPresent() }
        }
    }
}