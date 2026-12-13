import XCTest
@testable import MuxCore

func waitUntilAsync(timeout: TimeInterval = 2, _ condition: @escaping () async -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while await !condition() {
        if Date() > deadline { throw NSError(domain: "waitUntilAsync", code: 1) }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}

final class TmuxStateModelTests: XCTestCase {

    private func makeStack() async throws -> (TmuxControlClient, TmuxStateModel, FakeTransport) {
        let transport = FakeTransport()
        let client = TmuxControlClient(transport: transport, commandTimeout: 2)
        transport.push("%begin 100 1 0\n%end 100 1 0\n")
        try await client.start(launchCommand: "tmux -CC attach")
        let model = TmuxStateModel(client: client)
        await model.start()
        return (client, model, transport)
    }

    private func respond(_ transport: FakeTransport, command: String, lines: [String]) async throws {
        try await waitUntil { transport.sentText.contains(command) }
        let body = lines.map { $0 + "\n" }.joined()
        transport.push("%begin 100 900 1\n\(body)%end 100 900 1\n")
    }

    private let windowLine = "@0\t0\tshell\t1\t0\tb25f,80x24,0,0,0"
    private let paneLine = "%0\t0\t0\t80\t24\t1\t0\tzsh\tmy title"

    private func attach(_ model: TmuxStateModel, _ transport: FakeTransport,
                        panes: [String]? = nil) async throws {
        transport.push("%session-changed $0 test\n")
        try await respond(transport, command: "list-windows", lines: [windowLine])
        try await respond(transport, command: "list-panes", lines: panes ?? [paneLine])
        try await waitUntilAsync { await model.windows.first?.panes.first?.currentCommand.isEmpty == false }
    }

    func testAttachPopulatesWindowsAndPanes() async throws {
        let (_, model, transport) = try await makeStack()
        try await attach(model, transport)

        let windows = await model.windows
        XCTAssertEqual(windows.count, 1)
        let window = windows[0]
        XCTAssertEqual(window.id, "@0")
        XCTAssertEqual(window.name, "shell")
        XCTAssertEqual(window.index, 0)
        XCTAssertTrue(window.isActive)
        let current = await model.currentWindowID
        XCTAssertEqual(current, "@0")
        let session = await model.sessionName
        XCTAssertEqual(session, "test")
        let pane = window.panes[0]
        XCTAssertEqual(pane.id, "%0")
        XCTAssertEqual(pane.currentCommand, "zsh")
        XCTAssertEqual(pane.title, "my title")
        XCTAssertEqual(pane.layout, PaneLayout(paneID: "%0", x: 0, y: 0, width: 80, height: 24))
        XCTAssertEqual(window.activePaneID, "%0")
        await model.stop()
    }

    func testLayoutChangeUpdatesGeometry() async throws {
        let (_, model, transport) = try await makeStack()
        try await attach(model, transport)

        transport.push("%layout-change @0 c195,80x24,0,0[80x12,0,0,0,80x11,0,13,1] *\n")
        try await respond(transport, command: "list-panes", lines: [
            "%0\t0\t0\t80\t12\t1\t0\tzsh\tt0",
            "%1\t0\t13\t80\t11\t0\t0\tzsh\tt1",
        ])
        try await waitUntilAsync { await model.windows.first?.panes.count == 2 }
        let panes = await model.windows[0].panes
        XCTAssertEqual(panes[0].layout?.height, 12)
        XCTAssertEqual(panes[1].layout, PaneLayout(paneID: "%1", x: 0, y: 13, width: 80, height: 11))
        await model.stop()
    }

    func testWindowCloseRemovesWindow() async throws {
        let (_, model, transport) = try await makeStack()
        try await attach(model, transport)

        transport.push("%window-close @0\n")
        try await waitUntilAsync { await model.windows.isEmpty }
        let current = await model.currentWindowID
        XCTAssertNil(current)
        await model.stop()
    }

    func testWindowRenamedAndPaneChanged() async throws {
        let (_, model, transport) = try await makeStack()
        try await attach(model, transport, panes: [paneLine, "%1\t0\t0\t80\t24\t0\t0\tvim\tt1"])
        try await waitUntilAsync { await model.windows.first?.panes.count == 2 }

        transport.push("%window-renamed @0 new name\n")
        transport.push("%window-pane-changed @0 %1\n")
        try await waitUntilAsync { await model.windows.first?.activePaneID == "%1" }
        let window = await model.windows[0]
        XCTAssertEqual(window.name, "new name")
        XCTAssertTrue(window.panes[1].isActive)
        XCTAssertFalse(window.panes[0].isActive)
        await model.stop()
    }

    func testOutputMarksActivity() async throws {
        let (_, model, transport) = try await makeStack()
        try await attach(model, transport)

        transport.push("%output %0 data\n")
        try await waitUntilAsync { await model.windows.first?.panes.first?.hasActivity == true }
        await model.clearActivity(pane: "%0")
        let pane = await model.windows[0].panes[0]
        XCTAssertFalse(pane.hasActivity)
        await model.stop()
    }

    func testZoomFlagTracked() async throws {
        let (_, model, transport) = try await makeStack()
        transport.push("%session-changed $0 test\n")
        try await respond(transport, command: "list-windows",
                          lines: ["@0\t0\tshell\t1\t1\tc195,80x24,0,0[80x12,0,0,0,80x11,0,13,1]"])
        try await respond(transport, command: "list-panes", lines: [
            "%0\t0\t0\t80\t24\t1\t0\tzsh\tt0",
            "%1\t0\t13\t80\t11\t0\t0\tzsh\tt1",
        ])
        try await waitUntilAsync { await model.windows.first?.isZoomed == true }

        // %layout-change flags carry "Z" when zoomed ("*" means current window).
        transport.push("%layout-change @0 c195,80x24,0,0[80x12,0,0,0,80x11,0,13,1] c195,80x24,0,0[80x12,0,0,0,80x11,0,13,1] ,\n")
        try await respond(transport, command: "list-panes", lines: [
            "%0\t0\t0\t80\t12\t1\t0\tzsh\tt0",
            "%1\t0\t13\t80\t11\t0\t0\tzsh\tt1",
        ])
        try await waitUntilAsync { await model.windows.first?.isZoomed == false }
        await model.stop()
    }

    func testToggleZoomCommand() async throws {
        let (_, model, transport) = try await makeStack()
        async let z: Void = model.toggleZoom("%1")
        try await waitUntil { transport.sentText.contains("resize-pane -Z -t %1\n") }
        transport.push("%begin 100 910 1\n%end 100 910 1\n")
        try await z
        await model.stop()
    }

    func testManagementCommands() async throws {
        let (_, model, transport) = try await makeStack()

        async let nw: Void = model.newWindow(name: "my win")
        try await waitUntil { transport.sentText.contains("new-window -a -n \"my win\"\n") }
        transport.push("%begin 100 901 1\n%end 100 901 1\n")
        try await nw

        async let sp: Void = model.splitPane(horizontal: true, targetPane: "%0")
        try await waitUntil { transport.sentText.contains("split-window -h -t %0\n") }
        transport.push("%begin 100 902 1\n%end 100 902 1\n")
        try await sp

        async let rn: Void = model.renameWindow("@0", name: "a\"b$c")
        try await waitUntil { transport.sentText.contains("rename-window -t @0 \"a\\\"b\\$c\"\n") }
        transport.push("%begin 100 903 1\n%end 100 903 1\n")
        try await rn

        async let kp: Void = model.killPane("%1")
        try await waitUntil { transport.sentText.contains("kill-pane -t %1\n") }
        transport.push("%begin 100 904 1\n%end 100 904 1\n")
        try await kp

        await model.stop()
    }
}