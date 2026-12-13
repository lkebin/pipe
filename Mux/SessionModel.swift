import CitadelTransport
import Crypto
import Foundation
import MuxCore
import MuxTerminal
import SwiftUI
import UIKit

/// Owns one SSH connection: transport, control client, tmux state model,
/// per-pane output routing, and the single-pane zoom display policy.
///
/// Display policy (iPhone / compact): show one pane full-screen by zooming it
/// in tmux; a pane map mode temporarily unzooms to show the native layout.
/// Zoom is released when the app backgrounds, disconnects, or another client
/// (e.g. the desktop) shows input activity — so desktop work sees the normal
/// split layout. Explicit phone interaction re-asserts zoom.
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

    @Published var windows: [TmuxWindowInfo] = []
    @Published var currentWindowID: String?
    @Published var focusedPaneID: String?
    @Published var paneMapVisible = false

    /// Set from SwiftUI horizontalSizeClass: compact = single-pane zoom mode.
    var compactLayout = true

    private var paneTerminals: [String: VTerminal] = [:]
    private var clientCols = 80
    private var clientRows = 24
    private var paneRedraws: [String: () -> Void] = [:]
    private var transport: CitadelSSHTransport?
    private var client: TmuxControlClient?
    private var stateModel: TmuxStateModel?
    private var notificationTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    private var activityTask: Task<Void, Never>?
    private var shouldBeConnected = false
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempts = 0
    private var tearingDown = false
    private var connectAuth: SSHAuthentication = .password(username: "", password: "")
    private var lifecycleObservers: [NSObjectProtocol] = []

    private var myClientName: String?
    private var zoomBusy = false
    private var focusDebounceTask: Task<Void, Never>?
    private var zoomedWindows: Set<String> = []
    private var desktopActive = false
    private var didInitialZoom = false
    /// Last genuine phone input (unix seconds). Compared against other clients'
    /// activity to detect desktop use; our own polling must NOT refresh this.
    private var lastUserInput: Int = 0

    var canConnect: Bool {
        !host.isEmpty && !username.isEmpty && !password.isEmpty && state != .connecting
    }

    var currentWindow: TmuxWindowInfo? {
        windows.first { $0.id == currentWindowID }
    }

    /// The pane shown full-screen in compact mode.
    var displayedPaneID: String? {
        focusedPaneID ?? currentWindow?.activePaneID
    }

    init() {
        let center = NotificationCenter.default
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.releaseAllZooms() }
        })
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.state == .connected {
                    if self.desktopActive {
                        self.paneMapVisible = true
                    } else {
                        self.paneMapVisible = false
                        await self.ensureZoomed()
                        self.startActivityPoll()
                    }
                } else if self.shouldBeConnected {
                    // Connection dropped while backgrounded — reconnect.
                    self.scheduleReconnect()
                }
            }
        })
    }

    deinit {
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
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
        connectAuth = .password(username: username, password: password)
        await connect()
    }

    func connect() async {
        shouldBeConnected = true
        reconnectTask?.cancel()
        reconnectTask = nil
        state = .connecting
        let transport = CitadelSSHTransport(cols: 80, rows: 24)
        do {
            try await transport.connect(
                host: host,
                port: Int(port) ?? 22,
                authentication: connectAuth
            )
            let client = TmuxControlClient(transport: transport)
            self.transport = transport
            self.client = client

            let stateModel = TmuxStateModel(client: client)
            self.stateModel = stateModel

            notificationTask = Task { [weak self] in
                for await notification in await client.notifications {
                    await self?.stateModel?.handle(notification)
                    self?.handle(notification)
                }
                await self?.connectionLost()
            }
            stateTask = Task { [weak self] in
                for await _ in await stateModel.changes {
                    self?.refreshState()
                }
            }

            try await client.start(launchCommand: "tmux -CC new-session -A -s \(sessionName)")
            myClientName = try? await client.send(command: "display-message -p '#{client_name}'").lines.first
            state = .connected
            reconnectAttempts = 0
            desktopActive = false
            didInitialZoom = false
            lastUserInput = Int(Date().timeIntervalSince1970)
            await ensureZoomed()
            startActivityPoll()
        } catch {
            state = .failed(String(describing: error))
            await teardown()
        }
    }

    /// Connect using a saved host, loading its secret from the Keychain.
    func connect(to host: SavedHost, store: HostStore) async {
        self.host = host.host
        self.port = String(host.port)
        self.username = host.username
        self.sessionName = host.sessionName
        let secret = store.secret(for: host) ?? ""
        switch host.auth {
        case .password:
            self.password = secret
            connectAuth = .password(username: host.username, password: secret)
        case .key:
            if let data = Data(base64Encoded: secret),
               let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) {
                connectAuth = .ed25519(username: host.username, privateKey: key)
            } else {
                state = .failed("Invalid private key")
                return
            }
        }
        await connect()
    }

    func disconnect() async {
        shouldBeConnected = false
        reconnectTask?.cancel()
        reconnectTask = nil
        await releaseAllZooms()
        await teardown()
        state = .idle
    }

    // MARK: - Auto-reconnect

    private func connectionLost() async {
        guard shouldBeConnected, !tearingDown else { return }
        state = .failed("Connection lost")
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard shouldBeConnected, reconnectTask == nil else { return }
        reconnectAttempts += 1
        let delay = min(30, pow(2.0, Double(min(reconnectAttempts, 5))))
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, self.shouldBeConnected else { return }
            self.reconnectTask = nil
            await self.teardown()
            await self.connect()
            if self.state != .connected { self.scheduleReconnect() }
        }
    }

    // MARK: - Persistent pane terminals

    /// One long-lived VTerminal per pane, fed continuously regardless of which
    /// pane is visible. Switching panes rebinds the view to the already-correct
    /// terminal instead of re-capturing (which caused residual/dirty screens).
    func terminal(for paneID: String) -> VTerminal {
        if let existing = paneTerminals[paneID] { return existing }
        let term = try! VTerminal(cols: clientCols, rows: clientRows)
        term.onWritePty = { [weak self] bytes in
            Task { @MainActor in self?.sendInput(bytes, to: paneID) }
        }
        paneTerminals[paneID] = term
        // No static capture seed: a snapshot conflicts with the live cursor
        // position (duplicate prompts). Content arrives via live %output; tmux
        // redraws the pane into the stream when it is zoomed/resized on show.
        return term
    }

    func registerPaneRedraw(_ paneID: String, redraw: @escaping () -> Void) {
        paneRedraws[paneID] = redraw
        redraw()
    }

    func unregisterPaneRedraw(_ paneID: String) {
        paneRedraws[paneID] = nil
    }

    func capturePane(_ paneID: String) async -> String? {
        try? await client?.capturePane(pane: paneID)
    }

    // MARK: - Input

    func sendInput(_ bytes: [UInt8]) {
        guard let pane = displayedPaneID else { return }
        sendInput(bytes, to: pane)
    }

    func sendInput(_ bytes: [UInt8], to pane: String) {
        guard let client else { return }
        lastUserInput = Int(Date().timeIntervalSince1970)
        Task { try? await client.sendKeys(pane: pane, bytes: bytes) }
    }

    func resize(cols: Int, rows: Int) {
        guard let transport, let client, cols > 0, rows > 0 else { return }
        clientCols = cols
        clientRows = rows
        Task {
            try? await transport.resize(cols: cols, rows: rows)
            try? await client.setClientSize(cols: cols, rows: rows)
        }
    }

    // MARK: - Focus & navigation (explicit phone interaction re-asserts zoom)

    func focusPane(_ paneID: String) {
        desktopActive = false
        lastUserInput = Int(Date().timeIntervalSince1970)
        focusedPaneID = paneID
        if paneMapVisible { paneMapVisible = false }
        // Debounce rapid pane switches so zoom/capture commands don't overlap
        // (overlapping commands race the control-mode response FIFO).
        focusDebounceTask?.cancel()
        focusDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self, !Task.isCancelled else { return }
            try? await self.stateModel?.selectPane(paneID)
            await self.stateModel?.clearActivity(pane: paneID)
            await self.ensureZoomed()
            self.resyncPane(paneID)
            self.startActivityPoll()
        }
    }

    func selectWindow(_ windowID: String) {
        desktopActive = false
        lastUserInput = Int(Date().timeIntervalSince1970)
        focusedPaneID = nil
        Task {
            try? await stateModel?.selectWindow(windowID)
            await ensureZoomed()
            startActivityPoll()
        }
    }

    func selectAdjacentWindow(_ direction: Int) {
        guard let current = currentWindowID,
              let i = windows.firstIndex(where: { $0.id == current }) else { return }
        let next = windows[(i + direction + windows.count) % windows.count]
        selectWindow(next.id)
    }

    func adjacentPane(_ direction: Int) {
        guard let panes = currentWindow?.panes, panes.count > 1,
              let current = displayedPaneID,
              let i = panes.firstIndex(where: { $0.id == current }) else { return }
        let next = panes[(i + direction + panes.count) % panes.count]
        focusPane(next.id)
    }

    /// Swipe: pane switching in compact single-pane mode, window switching otherwise.
    func swipe(_ direction: Int) {
        if compactLayout && !paneMapVisible && (currentWindow?.panes.count ?? 0) > 1 {
            adjacentPane(direction)
        } else {
            selectAdjacentWindow(direction)
        }
    }

    func togglePaneMap() {
        if paneMapVisible {
            paneMapVisible = false
            Task { await ensureZoomed(); startActivityPoll() }
        } else {
            paneMapVisible = true
            Task { await releaseZoom(window: currentWindow) }
        }
    }

    // MARK: - Management

    func newWindow() {
        Task { try? await stateModel?.newWindow() }
    }

    func splitPane(horizontal: Bool) {
        guard let pane = displayedPaneID else { return }
        Task {
            try? await stateModel?.splitPane(horizontal: horizontal, targetPane: pane)
            // Splitting unzooms; re-assert zoom on the (new) active pane once the
            // layout settles. Explicit event, not a per-frame refresh trigger.
            try? await Task.sleep(nanoseconds: 300_000_000)
            await ensureZoomed()
            startActivityPoll()
        }
    }

    func closePane() {
        guard let pane = displayedPaneID else { return }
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

    // MARK: - Zoom policy

    /// Zoom the displayed pane so it fills the window (compact mode only).
    /// Idempotent; claims ownership of an existing zoom so we can release it.
    private func ensureZoomed() async {
        guard compactLayout, !paneMapVisible, !zoomBusy,
              let window = currentWindow, let target = displayedPaneID,
              let stateModel else { return }
        if window.isZoomed {
            zoomedWindows.insert(window.id)
            if window.activePaneID == target { return }
        }
        guard window.panes.count > 1 else { return }
        zoomBusy = true
        defer { zoomBusy = false }
        // One command selects + zooms (switches zoom directly, no flicker).
        try? await stateModel.zoomPane(target)
        zoomedWindows.insert(window.id)
    }

    private var resyncTask: Task<Void, Never>?
    private func resyncPane(_ paneID: String) {
        guard let term = paneTerminals[paneID] else { return }
        resyncTask?.cancel()
        resyncTask = Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            guard let content = try? await self.client?.capturePane(pane: paneID, includeEscapes: true) else { return }
            if let pane = self.currentWindow?.panes.first(where: { $0.id == paneID }),
               let l = pane.layout {
                term.resize(cols: l.width, rows: l.height,
                            cellWidthPx: Int(GhosttyTerminalView.cellWidth),
                            cellHeightPx: Int(GhosttyTerminalView.cellHeight))
            }
            term.feed(Array("\u{1b}[2J\u{1b}[H".utf8))
            term.feed(Array((content.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n").utf8))
            self.paneRedraws[paneID]?()
            self.objectWillChange.send()
        }
    }


    private func releaseZoom(window: TmuxWindowInfo?) async {
        guard let window, zoomedWindows.contains(window.id), window.isZoomed,
              let pane = window.activePaneID, let stateModel else { return }
        try? await stateModel.toggleZoom(pane)
        zoomedWindows.remove(window.id)
    }

    private func releaseAllZooms() async {
        activityTask?.cancel()
        activityTask = nil
        guard let stateModel else { return }
        for window in windows where zoomedWindows.contains(window.id) {
            await releaseZoom(window: window)
        }
        _ = stateModel
    }

    /// While zoomed, watch for other clients' input activity (desktop use):
    /// if another client acted more recently than us, release the zoom so the
    /// desktop sees the normal layout. Phone interaction re-asserts it.
    private func startActivityPoll() {
        guard activityTask == nil, compactLayout, !paneMapVisible else { return }
        activityTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, !Task.isCancelled else { return }
                await self.checkDesktopActivity()
            }
        }
    }

    private func checkDesktopActivity() async {
        guard let client, myClientName != nil,
              let window = currentWindow, window.isZoomed,
              zoomedWindows.contains(window.id) else { return }
        guard let response = try? await client.send(
            command: "list-clients -t \(sessionName) -F '#{client_name}\t#{client_activity}'") else { return }
        var otherLatest: Int = 0
        for line in response.lines {
            let f = line.split(separator: "\t").map(String.init)
            guard f.count >= 2, let activity = Int(f[1]) else { continue }
            if f[0] != myClientName { otherLatest = max(otherLatest, activity) }
        }
        // Desktop acted more recently than the phone's last genuine input.
        if otherLatest > lastUserInput {
            desktopActive = true
            await releaseZoom(window: window)
            paneMapVisible = true   // show the full split layout, matching the desktop
            activityTask?.cancel()
            activityTask = nil
        }
    }

    // MARK: - Internals

    private func handle(_ notification: ControlNotification) {
        switch notification {
        case .output(let pane, let bytes):
            terminal(for: pane).feed(bytes)
            paneRedraws[pane]?()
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
            // One-time zoom assertion once the initial state arrives (also claims
            // a zoom left by a previous instance). Later zooms are event-driven.
            if !self.didInitialZoom, self.compactLayout, !self.paneMapVisible,
               windows.contains(where: { $0.id == current }) {
                self.didInitialZoom = true
                await self.ensureZoomed()
                self.startActivityPoll()
            }
        }
    }

    private func teardown() async {
        tearingDown = true
        defer { tearingDown = false }
        notificationTask?.cancel()
        notificationTask = nil
        stateTask?.cancel()
        stateTask = nil
        activityTask?.cancel()
        activityTask = nil
        await stateModel?.stop()
        stateModel = nil
        await client?.stop()
        client = nil
        transport = nil
        paneTerminals.removeAll()
        paneRedraws.removeAll()
        myClientName = nil
        zoomedWindows.removeAll()
        desktopActive = false
        didInitialZoom = false
        paneMapVisible = false
        windows = []
        currentWindowID = nil
        focusedPaneID = nil
    }
}