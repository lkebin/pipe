import CitadelTransport
import Foundation
import MuxCore
import SwiftUI

/// Owns one SSH connection: transport, control client, tmux state model,
/// and per-pane output routing. M2: multi-window/pane with native layout.
@MainActor
final class SessionModel: ObservableObject {
    enum State: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
    }

    @Published var state: State = .idle
    @Published var host = ""
    @Published var port = "22"
    @Published var username = ""
    @Published var password = ""
    @Published var sessionName = "mux"

    // Published tmux state (mirrored from TmuxStateModel on each change).
    @Published var windows: [TmuxWindowInfo] = []
    @Published var currentWindowID: String?
    @Published var focusedPaneID: String?

    /// Per-pane output feeds, registered by pane views.
    private var paneFeeds: [String: ([UInt8]) -> Void] = [:]

    private var transport: CitadelSSHTransport?
    private var client: TmuxControlClient?
    private var stateModel: TmuxStateModel?
    private var notificationTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    /// Our tmux client name; %client-detached is broadcast for ALL clients,
    /// so only react when it names us.
    private var myClientName: String?

    var canConnect: Bool {
        !host.isEmpty && !username.isEmpty && !password.isEmpty && state != .connecting
    }

    var currentWindow: TmuxWindowInfo? {
        windows.first { $0.id == currentWindowID }
    }

    /// Dev convenience: `SIMCTL_CHILD_MUX_HOST=… simctl launch` auto-connects.
    func autoConnectFromEnvironmentIfPresent() async {
        let env = ProcessInfo.processInfo.environment
        guard let envHost = env["MUX_HOST"], !envHost.isEmpty, state == .idle else { return }
        host = envHost
        port = env["MUX_PORT"] ?? "22"
        username = env["MUX_USER"] ?? "test"
        password = env["MUX_PASSWORD"] ?? "test"
        sessionName = env["MUX_SESSION"] ?? "mux"
        await connect()
    }

    func connect() async {
        state = .connecting
        let transport = CitadelSSHTransport(cols: 80, rows: 24)
        do {
            try await transport.connect(
                host: host,
                port: Int(port) ?? 22,
                authentication: .password(username: username, password: password)
            )
            let client = TmuxControlClient(transport: transport)
            self.transport = transport
            self.client = client

            let stateModel = TmuxStateModel(client: client)
            self.stateModel = stateModel

            notificationTask = Task { [weak self] in
                for await notification in await client.notifications {
                    // Single consumer: forward to the state model, then route output.
                    await self?.stateModel?.handle(notification)
                    self?.handle(notification)
                }
            }
            stateTask = Task { [weak self] in
                for await _ in await stateModel.changes {
                    self?.refreshState()
                }
            }

            try await client.start(launchCommand: "tmux -CC new-session -A -s \(sessionName)")
            myClientName = try? await client.send(command: "display-message -p '#{client_name}'").lines.first
            state = .connected
        } catch {
            state = .failed(String(describing: error))
            await teardown()
        }
    }

    func disconnect() async {
        await teardown()
        state = .idle
    }

    // MARK: - Pane feed registry

    func registerPaneFeed(_ paneID: String, feed: @escaping ([UInt8]) -> Void) {
        paneFeeds[paneID] = feed
    }

    func unregisterPaneFeed(_ paneID: String) {
        paneFeeds[paneID] = nil
    }

    /// Initial screen content for a newly attached pane view.
    func capturePane(_ paneID: String) async -> String? {
        try? await client?.capturePane(pane: paneID)
    }

    // MARK: - Input

    func sendInput(_ bytes: [UInt8]) {
        guard let client else { return }
        let pane = focusedPaneID ?? currentWindow?.activePaneID
        guard let pane else { return }
        Task { try? await client.sendKeys(pane: pane, bytes: bytes) }
    }

    /// Window-level size report: SSH window-change + tmux client size.
    func resize(cols: Int, rows: Int) {
        guard let transport, let client, cols > 0, rows > 0 else { return }
        Task {
            try? await transport.resize(cols: cols, rows: rows)
            try? await client.setClientSize(cols: cols, rows: rows)
        }
    }

    // MARK: - Focus & navigation

    func focusPane(_ paneID: String) {
        focusedPaneID = paneID
        Task {
            try? await stateModel?.selectPane(paneID)
            await stateModel?.clearActivity(pane: paneID)
        }
    }

    func selectWindow(_ windowID: String) {
        focusedPaneID = nil
        Task { try? await stateModel?.selectWindow(windowID) }
    }

    func selectAdjacentWindow(_ direction: Int) {
        guard let current = currentWindowID,
              let i = windows.firstIndex(where: { $0.id == current }) else { return }
        let next = windows[(i + direction + windows.count) % windows.count]
        selectWindow(next.id)
    }

    // MARK: - Management

    func newWindow() {
        Task { try? await stateModel?.newWindow() }
    }

    func splitPane(horizontal: Bool) {
        guard let pane = focusedPaneID ?? currentWindow?.activePaneID else { return }
        Task { try? await stateModel?.splitPane(horizontal: horizontal, targetPane: pane) }
    }

    func closePane() {
        guard let pane = focusedPaneID ?? currentWindow?.activePaneID else { return }
        focusedPaneID = nil
        Task { try? await stateModel?.killPane(pane) }
    }

    func closeWindow() {
        guard let window = currentWindowID else { return }
        focusedPaneID = nil
        Task { try? await stateModel?.closeWindow(window) }
    }

    func renameWindow(_ name: String) {
        guard let window = currentWindowID, !name.isEmpty else { return }
        Task { try? await stateModel?.renameWindow(window, name: name) }
    }

    // MARK: - Internals

    private func handle(_ notification: ControlNotification) {
        switch notification {
        case .output(let pane, let bytes):
            paneFeeds[pane]?(bytes)
        case .windowPaneChanged(_, let pane):
            if focusedPaneID == nil { focusedPaneID = pane }
        case .exit(let reason):
            state = .failed("tmux exited: \(reason ?? "unknown reason")")
        case .clientDetached(let client):
            if client == myClientName {
                state = .failed("Detached by another client")
            }
        default:
            break
        }
    }

    private func refreshState() {
        guard let stateModel else { return }
        Task {
            let windows = await stateModel.windows
            let current = await stateModel.currentWindowID
            let name = await stateModel.sessionName
            self.windows = windows
            self.currentWindowID = current
            if !name.isEmpty { self.sessionName = name }
            if let focused = self.focusedPaneID,
               !(windows.first { $0.id == current }?.panes.contains { $0.id == focused } ?? false) {
                self.focusedPaneID = nil
            }
        }
    }

    private func teardown() async {
        notificationTask?.cancel()
        notificationTask = nil
        stateTask?.cancel()
        stateTask = nil
        await stateModel?.stop()
        stateModel = nil
        await client?.stop()
        client = nil
        transport = nil
        paneFeeds.removeAll()
        myClientName = nil
        windows = []
        currentWindowID = nil
        focusedPaneID = nil
    }
}