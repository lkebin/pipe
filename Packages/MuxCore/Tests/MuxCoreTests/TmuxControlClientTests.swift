import XCTest
@testable import MuxCore

/// In-memory transport for testing the control client without SSH.
final class FakeTransport: TmuxTransport, @unchecked Sendable {
    let incoming: AsyncThrowingStream<[UInt8], Error>
    private let continuation: AsyncThrowingStream<[UInt8], Error>.Continuation
    private let lock = NSLock()
    private var _sent: [[UInt8]] = []

    var sent: [[UInt8]] {
        lock.lock(); defer { lock.unlock() }
        return _sent
    }
    var sentText: String { sent.map { String(decoding: $0, as: UTF8.self) }.joined() }

    init() {
        (incoming, continuation) = AsyncThrowingStream.makeStream()
    }

    func send(_ bytes: [UInt8]) async throws {
        recordSent(bytes)
    }

    private func recordSent(_ bytes: [UInt8]) {
        lock.lock(); _sent.append(bytes); lock.unlock()
    }

    func close() async { continuation.finish() }

    func push(_ text: String) { continuation.yield(Array(text.utf8)) }
    func finish() { continuation.finish() }
    func fail(_ error: Error) { continuation.finish(throwing: error) }
}

func waitUntil(timeout: TimeInterval = 2, _ condition: @escaping () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { throw NSError(domain: "waitUntil", code: 1) }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}

final class TmuxControlClientTests: XCTestCase {

    private func makeClient() -> (TmuxControlClient, FakeTransport) {
        let transport = FakeTransport()
        let client = TmuxControlClient(transport: transport, commandTimeout: 2)
        return (client, transport)
    }

    func testStartSendsLaunchCommandAndAwaitsFirstBlock() async throws {
        let (client, transport) = makeClient()
        async let started: Void = client.start(launchCommand: "tmux -CC new-session -A -s mux")
        try await waitUntil { transport.sentText.contains("tmux -CC new-session -A -s mux\n") }
        transport.push("%begin 100 449 0\n%end 100 449 0\n")
        try await started
        await client.stop()
    }

    func testCommandResponseFIFO() async throws {
        let (client, transport) = makeClient()
        transport.push("%begin 100 1 0\n%end 100 1 0\n")
        try await client.start(launchCommand: "tmux -CC attach")

        async let first = client.send(command: "list-sessions")
        try await waitUntil { transport.sentText.contains("list-sessions\n") }
        async let second = client.send(command: "list-windows")
        try await waitUntil { transport.sentText.contains("list-windows\n") }

        // Responses arrive in send order; numbers are tmux's own counter.
        transport.push("%begin 100 500 1\nsession list\n%end 100 500 1\n")
        transport.push("%begin 100 501 1\nwindow list\n%end 100 501 1\n")

        let r1 = try await first
        let r2 = try await second
        XCTAssertEqual(r1.lines, ["session list"])
        XCTAssertEqual(r2.lines, ["window list"])
        await client.stop()
    }

    func testErrorResponseThrows() async throws {
        let (client, transport) = makeClient()
        transport.push("%begin 100 1 0\n%end 100 1 0\n")
        try await client.start(launchCommand: "tmux -CC attach")

        async let result = client.send(command: "bogus-command")
        try await waitUntil { transport.sentText.contains("bogus-command\n") }
        transport.push("%begin 100 2 1\nunknown command: bogus-command\n%error 100 2 1\n")

        do {
            _ = try await result
            XCTFail("expected error")
        } catch let TmuxError.commandError(lines) {
            XCTAssertEqual(lines, ["unknown command: bogus-command"])
        }
        await client.stop()
    }

    func testNotificationsDeliveredToStream() async throws {
        let (client, transport) = makeClient()
        transport.push("%begin 100 1 0\n%end 100 1 0\n")
        try await client.start(launchCommand: "tmux -CC attach")

        var received: [ControlNotification] = []
        let collector = Task {
            for await notification in await client.notifications {
                received.append(notification)
                if received.count == 2 { break }
            }
        }
        transport.push("%window-add @0\n%output %0 hi\n")
        try await waitUntil { received.count == 2 }
        XCTAssertEqual(received, [.windowAdd(window: "@0"), .output(pane: "%0", bytes: Array("hi".utf8))])
        collector.cancel()
        await client.stop()
    }

    func testEOFFailsPendingCommands() async throws {
        let (client, transport) = makeClient()
        transport.push("%begin 100 1 0\n%end 100 1 0\n")
        try await client.start(launchCommand: "tmux -CC attach")

        async let result = client.send(command: "list-sessions")
        try await waitUntil { transport.sentText.contains("list-sessions\n") }
        transport.finish()

        do {
            _ = try await result
            XCTFail("expected error")
        } catch is TmuxError {
            // connectionLost or similar
        }
        await client.stop()
    }

    func testCommandTimeout() async throws {
        let transport = FakeTransport()
        let client = TmuxControlClient(transport: transport, commandTimeout: 0.2)
        transport.push("%begin 100 1 0\n%end 100 1 0\n")
        try await client.start(launchCommand: "tmux -CC attach")

        do {
            _ = try await client.send(command: "never-answered")
            XCTFail("expected timeout")
        } catch TmuxError.timeout {
            // expected
        }
        await client.stop()
    }

    func testSendKeysHexEncoding() async throws {
        let (client, transport) = makeClient()
        transport.push("%begin 100 1 0\n%end 100 1 0\n")
        try await client.start(launchCommand: "tmux -CC attach")

        async let done: Void = client.sendKeys(pane: "%0", bytes: Array("ls\r".utf8))
        try await waitUntil { transport.sentText.contains("send-keys") }
        XCTAssertTrue(transport.sentText.contains("send-keys -t %0 -H 6c730d\n"))
        transport.push("%begin 100 2 1\n%end 100 2 1\n")
        try await done
        await client.stop()
    }
}