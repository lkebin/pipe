import CitadelTransport
import Foundation
import MuxCore
import SwiftUI

/// Owns the SSH transport + tmux control client for one connection.
/// M1: renders a single pane (the first one that produces output); multi-pane
/// native layout arrives in M2.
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
    @Published var windowTitle = ""
    @Published var activePane: String?

    /// Set by the terminal bridge; feeds raw pane bytes into SwiftTerm.
    var terminalFeed: (([UInt8]) -> Void)?

    private var transport: CitadelSSHTransport?
    private var client: TmuxControlClient?
    private var notificationTask: Task<Void, Never>?

    var canConnect: Bool {
        !host.isEmpty && !username.isEmpty && !password.isEmpty && state != .connecting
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

            notificationTask = Task { [weak self] in
                for await notification in await client.notifications {
                    self?.handle(notification)
                }
            }

            // Attach to the session, creating it if absent.
            try await client.start(launchCommand: "tmux -CC new-session -A -s \(sessionName)")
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

    func sendInput(_ bytes: [UInt8]) {
        guard let client, let pane = activePane else { return }
        Task { try? await client.sendKeys(pane: pane, bytes: bytes) }
    }

    func resize(cols: Int, rows: Int) {
        guard let transport, let client, cols > 0, rows > 0 else { return }
        Task {
            try? await transport.resize(cols: cols, rows: rows)
            try? await client.setClientSize(cols: cols, rows: rows)
        }
    }

    // MARK: - Internals

    private func handle(_ notification: ControlNotification) {
        switch notification {
        case .output(let pane, let bytes):
            if activePane == nil { activePane = pane }
            if pane == activePane { terminalFeed?(bytes) }
        case .windowPaneChanged(_, let pane):
            // M2: redraw the newly active pane via capture-pane.
            activePane = pane
        case .windowRenamed(_, let name):
            windowTitle = name
        case .sessionChanged(_, let name):
            sessionName = name
        case .exit(let reason):
            state = .failed("tmux exited: \(reason ?? "unknown reason")")
        case .clientDetached:
            state = .failed("Detached by another client")
        default:
            break
        }
    }

    private func teardown() async {
        notificationTask?.cancel()
        notificationTask = nil
        await client?.stop()
        client = nil
        transport = nil
        activePane = nil
        terminalFeed = nil
    }
}