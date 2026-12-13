import Citadel
import Crypto
import MuxCore
import NIO
import NIOSSH
import XCTest
@testable import CitadelTransport

func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { throw NSError(domain: "waitUntil", code: 1) }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
}

/// Full-stack test: real SSH connection (Citadel client ↔ Citadel server on
/// localhost) with a fake tmux speaking the control mode protocol behind a PTY.
final class CitadelTransportIntegrationTests: XCTestCase {

    private static let port = 22443

    // MARK: - Fake tmux shell

    final class FakeTmuxShell: ShellDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var commandNumber = 100
        private var _sizes: [(cols: Int, rows: Int)] = []
        var sizes: [(cols: Int, rows: Int)] {
            lock.lock(); defer { lock.unlock() }
            return _sizes
        }

        func startShell(
            inbound: AsyncStream<ShellClientEvent>,
            outbound: ShellOutboundWriter,
            context: SSHShellContext
        ) async throws {
            // Record SSH window-change requests.
            let sizeTask = Task { [weak self] in
                for await size in context.windowSize {
                    self?.lock.lock()
                    self?._sizes.append((size.columns, size.rows))
                    self?.lock.unlock()
                }
            }
            defer { sizeTask.cancel() }

            var buffer = ""
            for await event in inbound {
                guard case .stdin(let byteBuffer) = event else { continue }
                buffer += String(buffer: byteBuffer)
                while let newline = buffer.firstIndex(of: "\n") {
                    let line = String(buffer[buffer.startIndex..<newline])
                    buffer = String(buffer[buffer.index(after: newline)...])
                    if handle(line, outbound: outbound) { return }
                }
            }
        }

        private func handle(_ line: String, outbound: ShellOutboundWriter) -> Bool {
            if line.hasPrefix("tmux -CC") {
                outbound.write("\u{1B}P1000p")                       // DCS wrapper start
                block(outbound, lines: [])                            // launch command response
                outbound.write("%window-add @0\n")
                outbound.write("%session-changed $0 test\n")
                outbound.write("%output %0 hello-from-fake\\012\n")
                return false
            }
            if line == "list-sessions" {
                block(outbound, lines: ["test: 1 windows (attached)"])
                return false
            }
            if line.hasPrefix("send-keys") {
                block(outbound, lines: [])
                outbound.write("%output %0 typed-echo\\012\n")
                return false
            }
            if line == "kill-session" {
                block(outbound, lines: [])
                outbound.write("%exit\n")
                outbound.write("\u{1B}\\")                            // DCS wrapper end
                // Keep the shell open: Citadel's server closes the channel as
                // soon as startShell returns, which can race unflushed writes.
                // The client closes after observing %exit.
                return false
            }
            if line.hasPrefix("refresh-client") {
                block(outbound, lines: [])
                return false
            }
            block(outbound, lines: ["unknown command: \(line)"], error: true)
            return false
        }

        private func block(_ outbound: ShellOutboundWriter, lines: [String], error: Bool = false) {
            lock.lock()
            commandNumber += 1
            let number = commandNumber
            lock.unlock()
            outbound.write("%begin 1700000000 \(number) 1\n")
            for line in lines { outbound.write(line + "\n") }
            outbound.write("\(error ? "%error" : "%end") 1700000000 \(number) 1\n")
        }
    }

    final class PasswordAuth: NIOSSHServerUserAuthenticationDelegate, @unchecked Sendable {
        var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .password
        func requestReceived(
            request: NIOSSHUserAuthenticationRequest,
            responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
        ) {
            if case .password(let offer) = request.request,
               request.username == "tester", offer.password == "secret" {
                responsePromise.succeed(.success)
            } else {
                responsePromise.succeed(.failure)
            }
        }
    }

    private func startServer(shell: FakeTmuxShell) async throws -> SSHServer {
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: Self.port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: .init())],
            authenticationDelegate: PasswordAuth()
        )
        server.enableShell(withDelegate: shell)
        return server
    }

    // MARK: - Tests

    func testFullStackAttachCommandInputResize() async throws {
        let shell = FakeTmuxShell()
        let server = try await startServer(shell: shell)
        let transport = CitadelSSHTransport(cols: 80, rows: 24)
        let client = TmuxControlClient(transport: transport, commandTimeout: 5)

        do {
            try await transport.connect(
                host: "127.0.0.1", port: Self.port,
                authentication: .password(username: "tester", password: "secret"))
            try await client.start(launchCommand: "tmux -CC new-session -A -s mux")

            // Notifications from the fake attach.
            var notifications: [ControlNotification] = []
            let collector = Task {
                for await notification in await client.notifications {
                    notifications.append(notification)
                    if notifications.count == 3 { break }
                }
            }
            try await waitUntil { notifications.count == 3 }
            collector.cancel()
            XCTAssertTrue(notifications.contains(.windowAdd(window: "@0")))
            XCTAssertTrue(notifications.contains(.sessionChanged(session: "$0", name: "test")))
            XCTAssertTrue(notifications.contains(.output(pane: "%0", bytes: Array("hello-from-fake\n".utf8))))

            // Command round-trip.
            let response = try await client.send(command: "list-sessions")
            XCTAssertEqual(response.lines, ["test: 1 windows (attached)"])

            // Input round-trip.
            print("STEP: sendKeys"); try await client.sendKeys(pane: "%0", bytes: Array("ls\r".utf8)); print("STEP: sent keys")
            var sawEcho = false
            let echoCollector = Task {
                for await notification in await client.notifications {
                    if case .output(_, let bytes) = notification,
                       String(decoding: bytes, as: UTF8.self).contains("typed-echo") {
                        sawEcho = true
                        break
                    }
                }
            }
            try await waitUntil { sawEcho }
            echoCollector.cancel()

            // SSH window-change reaches the server.
            try await transport.resize(cols: 100, rows: 30)
            try await waitUntil { shell.sizes.contains { $0.cols == 100 && $0.rows == 30 } }

            // kill-session → %exit.
            var sawExit = false
            let exitCollector = Task {
                for await notification in await client.notifications {
                    if case .exit = notification { sawExit = true; break }
                }
            }
            _ = try await client.send(command: "kill-session")
            try await waitUntil { sawExit }
            exitCollector.cancel()

            await client.stop()
            try await server.close()
        } catch {
            await client.stop()
            try? await server.close()
            throw error
        }
    }

    func testWrongPasswordFails() async throws {
        let shell = FakeTmuxShell()
        let server = try await startServer(shell: shell)
        let transport = CitadelSSHTransport()
        do {
            try await transport.connect(
                host: "127.0.0.1", port: Self.port,
                authentication: .password(username: "tester", password: "wrong"))
            XCTFail("connect should fail with wrong password")
        } catch {
            // expected
        }
        await transport.close()
        try await server.close()
    }
}