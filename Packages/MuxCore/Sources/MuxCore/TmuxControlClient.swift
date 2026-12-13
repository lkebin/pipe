import Foundation

/// Byte-stream transport underneath the control mode client (an SSH PTY in production).
public protocol TmuxTransport: Sendable {
    var incoming: AsyncThrowingStream<[UInt8], Error> { get }
    func send(_ bytes: [UInt8]) async throws
    func close() async
}

public enum TmuxError: Error, Equatable {
    case commandError([String])
    case timeout
    case connectionLost
    case notStarted
}

/// Drives a tmux control mode session over a byte transport.
///
/// Commands are matched to `%begin/%end` response blocks in FIFO order (tmux
/// executes a client's command queue in order; block numbers are tmux's internal
/// counter and are not predictable). Notifications are surfaced as an AsyncStream.
public actor TmuxControlClient {
    private let transport: TmuxTransport
    private let commandTimeout: TimeInterval
    private var parser = ControlModeParser()
    private var pending: [PendingCommand] = []
    private var readTask: Task<Void, Never>?
    private var started = false
    private var closed = false

    private let notificationStream: AsyncStream<ControlNotification>
    private let notificationContinuation: AsyncStream<ControlNotification>.Continuation

    public init(transport: TmuxTransport, commandTimeout: TimeInterval = 10) {
        self.transport = transport
        self.commandTimeout = commandTimeout
        (notificationStream, notificationContinuation) = AsyncStream.makeStream()
    }

    public var notifications: AsyncStream<ControlNotification> { notificationStream }

    /// Launch tmux in control mode over the PTY. The launch command itself
    /// produces the first response block; `start` returns once it arrives.
    public func start(launchCommand: String) async throws {
        guard !started else { return }
        started = true
        readTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await chunk in await self.transport.incoming {
                    await self.process(chunk)
                }
                await self.handleEnd(error: nil)
            } catch {
                await self.handleEnd(error: error)
            }
        }
        _ = try await enqueue(line: launchCommand)
    }

    /// Send one tmux command and await its response block.
    /// Throws `TmuxError.commandError` for `%error` blocks.
    public func send(command: String) async throws -> CommandResponse {
        guard started, !closed else { throw TmuxError.notStarted }
        return try await enqueue(line: command)
    }

    /// Type raw bytes into a pane (hex-encoded `send-keys -H`).
    public func sendKeys(pane: String, bytes: [UInt8]) async throws {
        guard !bytes.isEmpty else { return }
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        _ = try await send(command: "send-keys -t \(pane) -H \(hex)")
    }

    /// Report the client's terminal size in cells; tmux recomputes layouts.
    public func setClientSize(cols: Int, rows: Int) async throws {
        _ = try await send(command: "refresh-client -C \(cols),\(rows)")
    }

    /// Capture a pane's visible content (optionally with scrollback history).
    public func capturePane(pane: String, includeEscapes: Bool = true, historyLines: Int? = nil) async throws -> String {
        var command = "capture-pane -p -t \(pane)"
        if includeEscapes { command += " -e" }
        if let historyLines { command += " -S -\(historyLines)" }
        let response = try await send(command: command)
        return response.lines.joined(separator: "\n")
    }

    public func stop() async {
        readTask?.cancel()
        readTask = nil
        await transport.close()
        handleEnd(error: nil)
    }

    // MARK: - Internals

    private func enqueue(line: String) async throws -> CommandResponse {
        let command = PendingCommand()
        pending.append(command)
        do {
            try await transport.send(Array((line + "\n").utf8))
        } catch {
            pending.removeAll { $0 === command }
            throw error
        }
        let timeoutNanoseconds = UInt64(commandTimeout * 1_000_000_000)
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            guard !Task.isCancelled else { return }
            await self?.expire(command)
        }
        defer { timeoutTask.cancel() }
        return try await command.value()
    }

    private func process(_ chunk: [UInt8]) {
        for event in parser.feed(chunk) {
            switch event {
            case .response(let response):
                guard !pending.isEmpty else { continue }  // unsolicited block
                let command = pending.removeFirst()
                if response.isError {
                    command.resume(with: .failure(TmuxError.commandError(response.lines)))
                } else {
                    command.resume(with: .success(response))
                }
            case .notification(let notification):
                notificationContinuation.yield(notification)
            }
        }
    }

    private func expire(_ command: PendingCommand) {
        guard let index = pending.firstIndex(where: { $0 === command }) else { return }
        pending.remove(at: index)
        command.resume(with: .failure(TmuxError.timeout))
    }

    private func handleEnd(error: Error?) {
        closed = true
        let failure = error ?? TmuxError.connectionLost
        for command in pending {
            command.resume(with: .failure(failure))
        }
        pending.removeAll()
        notificationContinuation.finish()
    }
}

/// One in-flight command. Resume is idempotent and safe before the awaiter
/// registers its continuation (response can arrive before `value()` is called).
private final class PendingCommand: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CommandResponse, Error>?
    private var result: Result<CommandResponse, Error>?

    func value() async throws -> CommandResponse {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func resume(with result: Result<CommandResponse, Error>) {
        lock.lock()
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        } else {
            self.result = result
            lock.unlock()
        }
    }
}