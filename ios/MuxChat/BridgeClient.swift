import Foundation
import SwiftUI

struct SessionInfo: Identifiable, Decodable, Equatable {
	let id: String
	var name: String?
	var cwd: String?
	var model: String?
	var status: String?
	var displayName: String { name ?? cwd ?? id }
}

/// WebSocket client to mux-bridge. M1: connect + list sessions.
@MainActor
final class BridgeClient: ObservableObject {
	enum State: Equatable { case disconnected, connecting, connected, failed(String) }

	@Published var state: State = .disconnected
	@Published var sessions: [SessionInfo] = []
	@Published var host = "127.0.0.1"
	@Published var port = "7777"
	@Published var token = ""

	private var task: URLSessionWebSocketTask?
	private let session = URLSession(configuration: .default)

	func connect() {
		state = .connecting
		let url = URL(string: "ws://\(host):\(port)/ws")!
		task = session.webSocketTask(with: url)
		task?.resume()
		receive()
		send(["type": "hello", "role": "client", "token": token])
	}

	func disconnect() {
		task?.cancel(with: .normalClosure, reason: nil)
		task = nil
		state = .disconnected
		sessions = []
	}

	func refresh() { send(["type": "list_sessions"]) }

	private func send(_ obj: [String: Any]) {
		guard let data = try? JSONSerialization.data(withJSONObject: obj),
			  let str = String(data: data, encoding: .utf8) else { return }
		task?.send(.string(str)) { _ in }
	}

	private func receive() {
		task?.receive { [weak self] result in
			Task { @MainActor in
				guard let self else { return }
				switch result {
				case .failure(let error):
					self.state = .failed(error.localizedDescription)
				case .success(let message):
					if case .string(let text) = message { self.handle(text) }
					self.receive()
				}
			}
		}
	}

	private func handle(_ text: String) {
		guard let data = text.data(using: .utf8),
			  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			  let type = obj["type"] as? String else { return }
		switch type {
		case "hello_ack":
			state = .connected
			refresh()
		case "sessions":
			if let arr = obj["sessions"] {
				let d = try? JSONSerialization.data(withJSONObject: arr)
				sessions = (try? JSONDecoder().decode([SessionInfo].self, from: d ?? Data())) ?? []
			}
		case "error":
			state = .failed(obj["error"] as? String ?? "error")
		default:
			break
		}
	}
}