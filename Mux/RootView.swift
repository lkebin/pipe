import MuxCore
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
                .accessibilityIdentifier("connectButton")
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
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showRename = false
    @State private var renameText = ""

    private var compact: Bool { sizeClass == .compact }

    var body: some View {
        VStack(spacing: 0) {
            windowTabBar
            if compact && !model.paneMapVisible && (model.currentWindow?.panes.count ?? 0) > 1 {
                paneBar
            }
            PaneContainerBridge(
                panes: model.currentWindow?.panes ?? [],
                focusedPaneID: model.focusedPaneID ?? model.currentWindow?.activePaneID,
                singlePaneID: compact && !model.paneMapVisible ? model.displayedPaneID : nil,
                model: model
            )
            .ignoresSafeArea(.container, edges: .bottom)
            .accessibilityIdentifier("terminalContainer")
        }
        .onAppear { model.compactLayout = compact }
        .onChange(of: sizeClass) { _, new in
            model.compactLayout = new == .compact
        }
        .navigationTitle(model.sessionName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    model.togglePaneMap()
                } label: {
                    Image(systemName: model.paneMapVisible
                          ? "rectangle.compress.vertical"
                          : "square.grid.2x2")
                }
                .accessibilityIdentifier("paneMapButton")
                .accessibilityValue(model.paneMapVisible ? "map" : "single")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("New Window", systemImage: "plus.rectangle.on.rectangle") { model.newWindow() }
                    Button("Split Right", systemImage: "rectangle.split.2x1") { model.splitPane(horizontal: true) }
                    Button("Split Down", systemImage: "rectangle.split.1x2") { model.splitPane(horizontal: false) }
                    Divider()
                    Button("Rename Window…", systemImage: "pencil") {
                        renameText = model.currentWindow?.name ?? ""
                        showRename = true
                    }
                    Button("Close Pane", systemImage: "xmark.square", role: .destructive) { model.closePane() }
                    Button("Close Window", systemImage: "trash", role: .destructive) { model.closeWindow() }
                    Divider()
                    Button("Disconnect", systemImage: "power", role: .destructive) {
                        Task { await model.disconnect() }
                    }
                } label: {
                    Image(systemName: "plus.circle")
                }
                .accessibilityIdentifier("plusMenu")
            }
        }
        .alert("Rename Window", isPresented: $showRename) {
            TextField("Name", text: $renameText)
                .textInputAutocapitalization(.never)
            Button("Rename") { model.renameWindow(renameText) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var paneBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array((model.currentWindow?.panes ?? []).enumerated()), id: \.element.id) { index, pane in
                    Button {
                        model.focusPane(pane.id)
                    } label: {
                        Text(paneLabel(pane, index: index))
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(pane.id == model.displayedPaneID
                                          ? Color.accentColor.opacity(0.3)
                                          : Color.gray.opacity(0.15))
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("paneChip-\(index)")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
        }
        .background(Color(.secondarySystemBackground))
    }

    private func paneLabel(_ pane: TmuxPaneInfo, index: Int) -> String {
        let cmd = pane.currentCommand.isEmpty ? "pane" : pane.currentCommand
        return "\(index):\(cmd)"
    }

    private var windowTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(model.windows) { window in
                    Button {
                        model.selectWindow(window.id)
                    } label: {
                        HStack(spacing: 4) {
                            if window.panes.contains(where: { $0.hasActivity }) {
                                Circle()
                                    .fill(.orange)
                                    .frame(width: 6, height: 6)
                            }
                            Text("\(window.index): \(window.name)")
                                .font(.footnote.monospaced())
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(window.id == model.currentWindowID
                                      ? Color.accentColor.opacity(0.25)
                                      : Color.gray.opacity(0.12))
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("windowTab-\(window.index)")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .background(Color(.systemBackground))
    }
}