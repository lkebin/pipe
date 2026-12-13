import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: SessionModel

    var body: some View {
        NavigationStack {
            switch model.state {
            case .idle, .connecting, .failed:
                ConnectView()
            case .connected:
                TerminalScreen()
            }
        }
    }
}

struct ConnectView: View {
    @EnvironmentObject private var model: SessionModel

    var body: some View {
        Form {
            Section("Server") {
                TextField("Host", text: $model.host)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("Port", text: $model.port)
                    .keyboardType(.numberPad)
                TextField("Username", text: $model.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Password", text: $model.password)
            }
            Section("tmux") {
                TextField("Session name", text: $model.sessionName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            Section {
                Button {
                    Task { await model.connect() }
                } label: {
                    if model.state == .connecting {
                        HStack {
                            ProgressView()
                            Text("Connecting…")
                        }
                    } else {
                        Text("Connect")
                    }
                }
                .disabled(!model.canConnect)
            } footer: {
                if case .failed(let message) = model.state {
                    Text(message)
                        .foregroundStyle(.red)
                } else {
                    Text("Attaches to the tmux session over SSH, creating it if needed.")
                }
            }
        }
        .navigationTitle("Mux")
    }
}

struct TerminalScreen: View {
    @EnvironmentObject private var model: SessionModel

    var body: some View {
        TerminalViewBridge(model: model)
            .ignoresSafeArea(.container, edges: .bottom)
            .navigationTitle(model.windowTitle.isEmpty ? model.sessionName : model.windowTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Disconnect") {
                        Task { await model.disconnect() }
                    }
                }
            }
    }
}