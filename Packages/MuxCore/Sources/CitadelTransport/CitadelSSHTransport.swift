import Citadel
import Crypto
import Foundation
import MuxCore
import NIO
import NIOSSH

/// SSH authentication methods supported by Mux.
public enum SSHAuthentication: Sendable {
    case password(username: String, password: String)
    case ed25519(username: String, privateKey: Curve25519.Signing.PrivateKey)
}

/// TmuxTransport over a Citadel SSH PTY channel.
///
/// `connect` establishes SSH and opens a shell with a PTY; incoming bytes are
/// surfaced via `incoming`, `send` writes to the remote stdin, `resize` sends
/// SSH window-change requests. `close` tears everything down.
public final class CitadelSSHTransport: TmuxTransport, @unchecked Sendable {
    public let incoming: AsyncThrowingStream<[UInt8], Error>
    private let incomingContinuation: AsyncThrowingStream<[UInt8], Error>.Continuation
    private let writerBox = WriterBox()
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let initialSize: (cols: Int, rows: Int)
    private var client: SSHClient?
    private var ptyTask: Task<Void, Never>?
    private let lock = NSLock()
    private var closed = false

    public init(cols: Int = 80, rows: Int = 24) {
        self.initialSize = (cols, rows)
        (incoming, incomingContinuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .unbounded)
    }

    public func connect(
        host: String,
        port: Int = 22,
        authentication: SSHAuthentication,
        hostKeyValidator: SSHHostKeyValidator = .acceptAnything()  // TODO(M3): TOFU with Keychain-stored keys
    ) async throws {
        let method: SSHAuthenticationMethod
        switch authentication {
        case .password(let username, let password):
            method = .passwordBased(username: username, password: password)
        case .ed25519(let username, let privateKey):
            method = .ed25519(username: username, privateKey: privateKey)
        }

        let client = try await SSHClient.connect(
            host: host,
            port: port,
            authenticationMethod: method,
            hostKeyValidator: hostKeyValidator,
            reconnect: .never,
            group: group
        )
        self.client = client

        let request = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: "xterm-256color",
            terminalCharacterWidth: initialSize.cols,
            terminalRowHeight: initialSize.rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: .init([:])
        )

        ptyTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await client.withPTY(request) { inbound, outbound in
                    self.writerBox.store(outbound)
                    for try await output in inbound {
                        switch output {
                        case .stdout(let buffer), .stderr(let buffer):
                            self.incomingContinuation.yield(Array(buffer.readableBytesView))
                        }
                    }
                    self.incomingContinuation.finish()
                }
            } catch {
                self.writerBox.fail(error)
                self.incomingContinuation.finish(throwing: error)
            }
        }
    }

    public func send(_ bytes: [UInt8]) async throws {
        let writer = try await writerBox.get()
        try await writer.write(ByteBuffer(bytes: bytes))
    }

    /// SSH window-change: tells the remote PTY (and thus tmux) the new size.
    public func resize(cols: Int, rows: Int) async throws {
        let writer = try await writerBox.get()
        try await writer.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0)
    }

    public func close() async {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        lock.unlock()

        try? await client?.close()
        incomingContinuation.finish()
        writerBox.fail(TmuxError.connectionLost)
        ptyTask?.cancel()
        try? await group.shutdownGracefully()
    }
}

/// Holds the PTY writer once the shell channel is up; `send` calls before that
/// moment suspend until the writer is available (or the connection fails).
private final class WriterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var writer: TTYStdinWriter?
    private var error: Error?
    private var waiters: [CheckedContinuation<TTYStdinWriter, Error>] = []

    func store(_ writer: TTYStdinWriter) {
        lock.lock()
        self.writer = writer
        let waiters = self.waiters
        self.waiters = []
        lock.unlock()
        for waiter in waiters { waiter.resume(returning: writer) }
    }

    func fail(_ error: Error) {
        lock.lock()
        if writer == nil { self.error = error }
        let waiters = self.waiters
        self.waiters = []
        lock.unlock()
        for waiter in waiters { waiter.resume(throwing: error) }
    }

    func get() async throws -> TTYStdinWriter {
        lock.lock()
        if let writer {
            lock.unlock()
            return writer
        }
        if let error {
            lock.unlock()
            throw error
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
            lock.unlock()
        }
    }
}