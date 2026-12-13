import Foundation

public struct TmuxPaneInfo: Identifiable, Equatable, Sendable {
    public let id: String               // "%N"
    public var title: String = ""
    public var currentCommand: String = ""
    public var isActive: Bool = false
    public var isDead: Bool = false
    public var hasActivity: Bool = false
    public var layout: PaneLayout?

    public init(id: String) { self.id = id }
}

public struct TmuxWindowInfo: Identifiable, Equatable, Sendable {
    public let id: String               // "@N"
    public var index: Int = 0
    public var name: String = ""
    public var isActive: Bool = false
    public var isZoomed: Bool = false
    public var activePaneID: String?
    public var panes: [TmuxPaneInfo] = []

    public init(id: String) { self.id = id }

    public func pane(_ id: String) -> TmuxPaneInfo? { panes.first { $0.id == id } }
}

/// Tracks the attached session's windows/panes from control mode notifications,
/// refreshing metadata with targeted list commands. Publishes a coalesced
/// `changes` signal for the UI.
public actor TmuxStateModel {
    public private(set) var windows: [TmuxWindowInfo] = []
    public private(set) var currentWindowID: String?
    public private(set) var sessionName: String = ""

    public let changes: AsyncStream<Void>
    private let changesContinuation: AsyncStream<Void>.Continuation
    private let client: TmuxControlClient
    private var notificationTask: Task<Void, Never>?

    private static let windowFormat = "#{window_id}\t#{window_index}\t#{window_name}\t#{window_active}\t#{window_zoomed_flag}\t#{window_layout}"
    private static let paneFormat = "#{pane_id}\t#{pane_left}\t#{pane_top}\t#{pane_width}\t#{pane_height}\t#{pane_active}\t#{pane_dead}\t#{pane_current_command}\t#{pane_title}"

    public init(client: TmuxControlClient) {
        self.client = client
        (changes, changesContinuation) = AsyncStream.makeStream()
    }

    /// Begin consuming notifications. Call after the control client has started.
    public func start() {
        guard notificationTask == nil else { return }
        notificationTask = Task { [weak self] in
            guard let self else { return }
            for await notification in await client.notifications {
                await self.handle(notification)
            }
        }
    }

    public func stop() {
        notificationTask?.cancel()
        notificationTask = nil
    }

    public var currentWindow: TmuxWindowInfo? {
        windows.first { $0.id == currentWindowID }
    }

    // MARK: - Notification handling

    public func handle(_ notification: ControlNotification) async {
        switch notification {
        case .sessionChanged(_, let name):
            sessionName = name
            await refreshWindows()
        case .windowAdd:
            await refreshWindows()
        case .windowClose(let window):
            windows.removeAll { $0.id == window }
            if currentWindowID == window { currentWindowID = nil }
            signal()
        case .windowRenamed(let window, let name):
            updateWindow(window) { $0.name = name }
        case .windowPaneChanged(let window, let pane):
            updateWindow(window) { w in
                w.activePaneID = pane
                for i in w.panes.indices { w.panes[i].isActive = w.panes[i].id == pane }
            }
        case .sessionWindowChanged(_, let window):
            currentWindowID = window
            updateWindow(window) { $0.isActive = true }
            for i in windows.indices where windows[i].id != window { windows[i].isActive = false }
            signal()
        case .layoutChange(let window, let layout, _, let flags):
            applyLayout(layout, to: window)
            // tmux window flags: Z = zoomed (* = current window, not zoom).
            updateWindow(window) { $0.isZoomed = flags.contains("Z") }
            await refreshPaneMetadata(window)
        case .output(let pane, _):
            markActivity(pane: pane)
        case .sessionRenamed(let name):
            sessionName = name
            signal()
        default:
            break
        }
    }

    private func applyLayout(_ layout: String, to windowID: String) {
        let geometries = TmuxLayout.panes(layout)
        guard !geometries.isEmpty else { return }
        updateWindow(windowID) { w in
            var kept: [TmuxPaneInfo] = []
            for g in geometries {
                var pane = w.panes.first { $0.id == g.paneID } ?? TmuxPaneInfo(id: g.paneID)
                pane.layout = g
                kept.append(pane)
            }
            w.panes = kept
            if w.activePaneID == nil { w.activePaneID = kept.first?.id }
        }
    }

    private func markActivity(pane: String) {
        for wi in windows.indices {
            if let pi = windows[wi].panes.firstIndex(where: { $0.id == pane }) {
                if !windows[wi].panes[pi].hasActivity {
                    windows[wi].panes[pi].hasActivity = true
                    signal()
                }
                return
            }
        }
    }

    /// Clear the activity flag when the user looks at a pane.
    public func clearActivity(pane: String) {
        for wi in windows.indices {
            if let pi = windows[wi].panes.firstIndex(where: { $0.id == pane }) {
                windows[wi].panes[pi].hasActivity = false
                signal()
                return
            }
        }
    }

    private func updateWindow(_ id: String, _ mutate: (inout TmuxWindowInfo) -> Void) {
        guard let i = windows.firstIndex(where: { $0.id == id }) else { return }
        mutate(&windows[i])
        signal()
    }

    private func signal() { changesContinuation.yield(()) }

    // MARK: - Metadata refresh

    private func refreshWindows() async {
        guard let response = try? await client.send(command: "list-windows -F '\(Self.windowFormat)'") else { return }
        var refreshed: [TmuxWindowInfo] = []
        for line in response.lines {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 6 else { continue }
            var w = windows.first { $0.id == f[0] } ?? TmuxWindowInfo(id: f[0])
            w.index = Int(f[1]) ?? 0
            w.name = f[2]
            w.isActive = f[3] == "1"
            w.isZoomed = f[4] == "1"
            if w.isActive { currentWindowID = w.id }
            let geometries = TmuxLayout.panes(f[5])
            if !geometries.isEmpty {
                var kept: [TmuxPaneInfo] = []
                for g in geometries {
                    var pane = w.panes.first { $0.id == g.paneID } ?? TmuxPaneInfo(id: g.paneID)
                    pane.layout = g
                    kept.append(pane)
                }
                w.panes = kept
                if w.activePaneID == nil { w.activePaneID = kept.first?.id }
            }
            refreshed.append(w)
        }
        windows = refreshed.sorted { $0.index < $1.index }
        signal()
        for w in windows { await refreshPaneMetadata(w.id) }
    }

    private func refreshPaneMetadata(_ windowID: String) async {
        guard let response = try? await client.send(
            command: "list-panes -t \(windowID) -F '\(Self.paneFormat)'") else { return }
        var byID: [String: TmuxPaneInfo] = [:]
        for line in response.lines {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 9 else { continue }
            var pane = TmuxPaneInfo(id: f[0])
            pane.layout = PaneLayout(paneID: f[0], x: Int(f[1]) ?? 0, y: Int(f[2]) ?? 0,
                                     width: Int(f[3]) ?? 0, height: Int(f[4]) ?? 0)
            pane.isActive = f[5] == "1"
            pane.isDead = f[6] == "1"
            pane.currentCommand = f[7]
            pane.title = f[8]
            byID[f[0]] = pane
        }
        guard !byID.isEmpty else { return }
        updateWindow(windowID) { w in
            // Reconcile: list-panes is authoritative for which panes exist.
            // Preserve activity flags and prefer layout ordering.
            var rebuilt: [TmuxPaneInfo] = []
            let orderedIDs = w.panes.map(\.id).filter { byID[$0] != nil }
                + byID.keys.filter { id in !w.panes.contains { $0.id == id } }.sorted()
            for id in orderedIDs {
                guard var fresh = byID[id] else { continue }
                fresh.hasActivity = w.panes.first { $0.id == id }?.hasActivity ?? false
                rebuilt.append(fresh)
            }
            w.panes = rebuilt
            if let active = rebuilt.first(where: { $0.isActive }) {
                w.activePaneID = active.id
            } else if w.activePaneID == nil {
                w.activePaneID = rebuilt.first?.id
            }
        }
    }

    // MARK: - Management commands

    public func newWindow(name: String? = nil) async throws {
        var command = "new-window -a"
        if let name { command += " -n \(Self.quote(name))" }
        _ = try await client.send(command: command)
    }

    public func splitPane(horizontal: Bool, targetPane: String) async throws {
        _ = try await client.send(command: "split-window \(horizontal ? "-h" : "-v") -t \(targetPane)")
    }

    public func killPane(_ id: String) async throws {
        _ = try await client.send(command: "kill-pane -t \(id)")
    }

    public func closeWindow(_ id: String) async throws {
        _ = try await client.send(command: "kill-window -t \(id)")
    }

    public func renameWindow(_ id: String, name: String) async throws {
        _ = try await client.send(command: "rename-window -t \(id) \(Self.quote(name))")
    }

    public func selectWindow(_ id: String) async throws {
        _ = try await client.send(command: "select-window -t \(id)")
    }

    public func selectPane(_ id: String) async throws {
        _ = try await client.send(command: "select-pane -t \(id)")
    }

    /// Toggle zoom of a pane. Note: when the window is zoomed on a DIFFERENT
    /// pane, `-Z` unzooms instead of switching; callers must sequence.
    public func toggleZoom(_ paneID: String) async throws {
        _ = try await client.send(command: "resize-pane -Z -t \(paneID)")
    }

    /// Select AND zoom a pane in one command. Unlike resize-pane -Z, this
    /// switches the zoom directly when another pane is zoomed (no intermediate
    /// unzoom), so the display does not flicker through the split layout.
    public func zoomPane(_ paneID: String) async throws {
        _ = try await client.send(command: "select-pane -Z -t \(paneID)")
    }

    /// tmux double-quote escaping for user-provided arguments.
    static func quote(_ s: String) -> String {
        var out = "\""
        for c in s {
            if c == "\\" || c == "\"" || c == "$" || c == "`" { out.append("\\") }
            out.append(c)
        }
        out.append("\"")
        return out
    }
}