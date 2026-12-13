// Local dev SSH server that runs REAL tmux in a PTY, for simulator smoke tests.
// Accepts any password. Usage: swift run MuxTestServer [port]
import Citadel
import Crypto
import Darwin
import Foundation
import NIO
import NIOSSH

final class TmuxShell: ShellDelegate, @unchecked Sendable {
    func startShell(
        inbound: AsyncStream<ShellClientEvent>,
        outbound: ShellOutboundWriter,
        context: SSHShellContext
    ) async throws {
        // Wait for the client's launch line ("tmux -CC …") and run it via sh.
        var launchLine: String?
        var buffer = ""
        for await event in inbound {
            if case .stdin(let buf) = event {
                buffer += String(buffer: buf)
                if let nl = buffer.firstIndex(of: "\n") {
                    launchLine = String(buffer[buffer.startIndex..<nl])
                    break
                }
            }
        }
        let command = launchLine?.isEmpty == false ? launchLine! : "tmux -CC new-session -A -s mux"

        var master: Int32 = 0
        var slave: Int32 = 0
        guard openpty(&master, &slave, nil, nil, nil) == 0 else {
            outbound.write("openpty failed\r\n")
            return
        }
        var win = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, TIOCSWINSZ, &win)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = [
            "TERM": "xterm-256color",
            "HOME": NSHomeDirectory(),
            "PATH": "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
        ]
        let slaveHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        process.standardInput = slaveHandle
        process.standardOutput = slaveHandle
        process.standardError = slaveHandle
        try process.run()
        close(slave)

        // Window-change requests → PTY winsize.
        let sizeTask = Task {
            for await size in context.windowSize {
                var w = winsize(ws_row: UInt16(size.rows), ws_col: UInt16(size.columns),
                                ws_xpixel: 0, ws_ypixel: 0)
                _ = ioctl(master, TIOCSWINSZ, &w)
            }
        }

        // PTY master → SSH outbound.
        let readTask = Task {
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = read(master, &buf, buf.count)
                if n <= 0 { break }
                outbound.write(Array(buf[0..<n]))
            }
        }

        // SSH stdin → PTY master (remaining lines after launch).
        for await event in inbound {
            if case .stdin(let buf) = event {
                var bytes = Array(buf.readableBytesView)
                bytes.withUnsafeMutableBufferPointer { p in
                    _ = write(master, p.baseAddress, p.count)
                }
            }
        }

        readTask.cancel()
        sizeTask.cancel()
        process.terminate()
        close(master)
    }
}

final class AnyPassword: NIOSSHServerUserAuthenticationDelegate, @unchecked Sendable {
    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .password
    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        responsePromise.succeed(.success)
    }
}

let port = CommandLine.arguments.count > 1 ? Int(CommandLine.arguments[1]) ?? 2222 : 2222
let server = try await SSHServer.host(
    host: "127.0.0.1",
    port: port,
    hostKeys: [NIOSSHPrivateKey(ed25519Key: .init())],
    authenticationDelegate: AnyPassword()
)
server.enableShell(withDelegate: TmuxShell())
print("MuxTestServer listening on 127.0.0.1:\(port) (any password, real tmux in PTY)")
try await server.closeFuture.get()