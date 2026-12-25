import Foundation
import SwiftUI
import UIKit

/// Server-trust delegate: accepts any certificate while `acceptAny` is true
/// (insecure mode, default); otherwise falls back to system TLS verification.
final class TLSAcceptAllDelegate: NSObject, URLSessionDelegate {
	private let lock = NSLock()
	private var _acceptAny = true

	var acceptAny: Bool {
		get { lock.lock(); defer { lock.unlock() }; return _acceptAny }
		set { lock.lock(); _acceptAny = newValue; lock.unlock() }
	}

	func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
	                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
		if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
		   let trust = challenge.protectionSpace.serverTrust {
			if acceptAny {
				completionHandler(.useCredential, URLCredential(trust: trust))
			} else {
				completionHandler(.performDefaultHandling, nil)
			}
		} else {
			completionHandler(.performDefaultHandling, nil)
		}
	}
}

struct SessionInfo: Identifiable, Decodable, Equatable, Hashable {
	let id: String
	var name: String?
	var cwd: String?
	var model: String?
	var status: String?
	var displayName: String { name ?? cwd ?? id }
	var title: String { name ?? (cwd.map { ($0 as NSString).lastPathComponent }) ?? id }
	var subtitle: String? { cwd }

	/// Stable display order: by title (case-insensitive), then id. Status changes
	/// must not reorder the list (rows would jump around).
	static func sorted(_ list: [SessionInfo]) -> [SessionInfo] {
		list.sorted { a, b in
			let ka = a.title.lowercased(), kb = b.title.lowercased()
			if ka != kb { return ka < kb }
			return a.id < b.id
		}
	}
}

struct DirListing: Equatable {
	var path: String
	var parent: String
	var dirs: [String]
}

struct ModelInfo: Decodable, Equatable, Hashable {
	var provider: String
	var id: String
	var name: String?
	var contextWindow: Int?
	var reasoning: Bool?
	var key: String { "\(provider)/\(id)" }
	var displayName: String { (name?.isEmpty == false) ? (name ?? id) : id }
}

struct ModelList: Equatable {
	var current: String?
	var models: [ModelInfo]
}

/// Error text from a bridge one-shot request (dirs / mkdir / create_session).
struct BridgeRequestError: Error, Equatable {
	let message: String
}

struct UsageInfo: Decodable, Equatable {
	var tokens: Int?
	var contextWindow: Int
	var percent: Double?
	var estimated: Bool?
}

/// WebSocket client to pipe-bridge. M1: connect + list sessions.
@MainActor
final class BridgeClient: ObservableObject {
	enum State: Equatable { case disconnected, connecting, connected, failed(String) }

	@Published var state: State = .disconnected
	@Published var sessions: [SessionInfo] = []
	@Published var host = "127.0.0.1"
	@Published var port = "7473"
	@Published var token = ""
	/// Accept any server certificate (default true; mirrored from the profile's insecure flag).
	var insecure = true
	@Published var currentSessionID: String?
	@Published var bridges: [BridgeProfile] = []
	@Published var currentBridgeID: UUID?
	@Published var chatItems: [ChatItem] = []
	@Published var isRunning = false
	@Published var usage: UsageInfo?
	@Published var histHasMore = false
	@Published var histLoading = false
	@Published var histInitialLoading = false
	private var histBefore: String?
	var pendingHistory: [String: (session: String, mode: String)] = [:]
	private var imageFetchRequested: Set<String> = []
	private var visibleItemIDs: Set<String> = []
	private var memoryWarningObserver: NSObjectProtocol?

	private var task: URLSessionWebSocketTask?
	private let tlsDelegate = TLSAcceptAllDelegate()
	private lazy var session = URLSession(configuration: .default, delegate: tlsDelegate, delegateQueue: nil)
	private var reconnectTimer: Timer?
	private var reconnectDelay: TimeInterval = 1
	private var userDisconnected = false
	// Pending one-shot requests (dir browsing / mkdir / new session), keyed by reqId.
	private var pendingDirs: [String: (Result<DirListing, BridgeRequestError>) -> Void] = [:]
	private var pendingMkdirs: [String: (Result<String, BridgeRequestError>) -> Void] = [:]
	private var pendingCreate: [String: (Result<String, BridgeRequestError>) -> Void] = [:]
	private var pendingModels: [String: (Result<ModelList, BridgeRequestError>) -> Void] = [:]
	private var pendingSetModel: [String: (Result<Void, BridgeRequestError>) -> Void] = [:]
	private var pendingTimers: [String: Timer] = [:]
	/// Timeout for one-shot requests so slow/stalled bridges never leave the UI spinning.
	var requestTimeout: TimeInterval = 10
	// Give up (show an error) after this many consecutive failed attempts.
	var connectTimeoutNanos: UInt64 = 6_000_000_000
	var maxConnectFailures = 2
	private var failureCount = 0
	private var connectTimeoutTask: Task<Void, Never>?

	init() {
		bridges = Keychain.loadBridges()
		memoryWarningObserver = NotificationCenter.default.addObserver(
			forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
		) { [weak self] _ in
			Task { @MainActor in self?.releaseOffscreenImageMemory() }
		}
	}

	deinit {
		if let o = memoryWarningObserver { NotificationCenter.default.removeObserver(o) }
	}

	/// Memory warning: drop decoded bitmaps for rows that aren't on screen.
	private func releaseOffscreenImageMemory() {
		ImageStore.shared.clearMemory()
		for i in chatItems.indices where !visibleItemIDs.contains(chatItems[i].id) {
			for j in chatItems[i].images.indices where chatItems[i].images[j].image != nil {
				chatItems[i].images[j].image = nil
				chatItems[i].images[j].loading = false
			}
		}
	}
	// Coalesced streaming: buffer text_delta and publish at most every 50ms.
	private var pendingDelta = ""
	private var deltaFlushTask: Task<Void, Never>?

	private func scheduleDeltaFlush() {
		guard deltaFlushTask == nil else { return }
		deltaFlushTask = Task { @MainActor [weak self] in
			try? await Task.sleep(nanoseconds: 50_000_000)
			guard !Task.isCancelled else { return }
			self?.deltaFlushTask = nil
			self?.flushDeltas()
		}
	}

	private func flushDeltas() {
		deltaFlushTask?.cancel()
		deltaFlushTask = nil
		guard !pendingDelta.isEmpty else { return }
		let chunk = pendingDelta
		pendingDelta = ""
		if let last = chatItems.last, last.kind == .assistant, last.streaming {
			chatItems[chatItems.count - 1].text += chunk
		} else {
			chatItems.append(ChatItem(id: UUID().uuidString, kind: .assistant, text: chunk, streaming: true))
		}
	}

	private func discardPendingDelta() {
		deltaFlushTask?.cancel()
		deltaFlushTask = nil
		pendingDelta = ""
	}

	static func bridgeURL(host: String, port: String) -> URL? {
		let h = host.trimmingCharacters(in: .whitespaces)
		guard !h.isEmpty, let p = Int(port), (1...65535).contains(p) else { return nil }
		let hostPart: String
		if h.hasPrefix("[") && h.hasSuffix("]") {
			hostPart = h
		} else {
			let colons = h.filter { $0 == ":" }.count
			if colons >= 2 { hostPart = "[\(h)]" }        // IPv6 literal
			else if colons == 1 { return nil }              // e.g. pasted "host:port"
			else { hostPart = h }
		}
		let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-[]:")
		guard hostPart.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
		return URL(string: "wss://\(hostPart):\(p)/ws")
	}

	func connect() {
		if state == .connected { failPendingRequests("Connection reset") }
		userDisconnected = false
		reconnectTimer?.invalidate(); reconnectTimer = nil
		connectTimeoutTask?.cancel(); connectTimeoutTask = nil
		task?.cancel(with: .normalClosure, reason: nil)
		let url: URL
		guard let u = Self.bridgeURL(host: host, port: port) else {
			state = .failed("Invalid host:port")
			return
		}
		url = u
		tlsDelegate.acceptAny = insecure
		state = .connecting
		let t = session.webSocketTask(with: url)
		task = t
		t.resume()
		receive(on: t)
		send(["type": "hello", "role": "client", "token": token])
		// Don't spin forever on an unreachable bridge: abort the attempt after a timeout.
		let timeout = connectTimeoutNanos
		connectTimeoutTask = Task { @MainActor [weak self] in
			try? await Task.sleep(nanoseconds: timeout)
			guard let self, !Task.isCancelled, self.state == .connecting, self.task === t else { return }
			t.cancel(with: .normalClosure, reason: nil)
			self.task = nil
			self.handleConnectionFailure()
		}
	}

	private func handleConnectionFailure() {
		connectTimeoutTask?.cancel(); connectTimeoutTask = nil
		failPendingRequests("Connection lost")
		// Do NOT mark locally-sent items failed here: a steer/follow-up whose
		// write succeeded is already queued in pi even if the socket then drops,
		// and pi only confirms it via message_end when it is consumed (possibly
		// minutes later, after the current tool finishes). Transport-level send
		// failures mark the item failed in sendLocal's completion instead.
		failureCount += 1
		if failureCount >= maxConnectFailures {
			reconnectTimer?.invalidate(); reconnectTimer = nil
			state = .failed("Can't reach \(host):\(port)")
		} else {
			scheduleReconnect()
		}
	}

	func disconnect() {
		userDisconnected = true
		reconnectTimer?.invalidate(); reconnectTimer = nil
		connectTimeoutTask?.cancel(); connectTimeoutTask = nil
		failureCount = 0
		task?.cancel(with: .normalClosure, reason: nil)
		task = nil
		failPendingRequests("Disconnected")
		state = .disconnected
		sessions = []
		currentBridgeID = nil
		currentSessionID = nil
		chatItems = []
	}

	/// Connect to a saved bridge profile.
	func connect(to bridge: BridgeProfile) {
		host = bridge.host; port = bridge.port; token = bridge.token
		insecure = bridge.insecure
		currentBridgeID = bridge.id
		failureCount = 0
		reconnectDelay = 1
		connect()
	}

	/// Save (or update) a bridge profile.
	@discardableResult
	func addBridge(name: String, host: String, port: String, token: String, insecure: Bool = true) -> BridgeProfile {
		let profile = BridgeProfile(name: name.isEmpty ? host : name, host: host, port: port, token: token, insecure: insecure)
		bridges.append(profile)
		Keychain.saveBridges(bridges)
		return profile
	}

	func updateBridge(_ profile: BridgeProfile) {
		guard let idx = bridges.firstIndex(where: { $0.id == profile.id }) else { return }
		bridges[idx] = profile
		Keychain.saveBridges(bridges)
		if currentBridgeID == profile.id { disconnect() }
	}

	func removeBridge(_ bridge: BridgeProfile) {
		bridges.removeAll { $0.id == bridge.id }
		Keychain.saveBridges(bridges)
		if currentBridgeID == bridge.id { disconnect() }
	}

	/// Save or update the profile for the currently connected bridge.
	private func saveCurrentBridge() {
		if let id = currentBridgeID, let idx = bridges.firstIndex(where: { $0.id == id }) {
			bridges[idx].host = host; bridges[idx].port = port; bridges[idx].token = token
		} else if let idx = bridges.firstIndex(where: { $0.host == host && $0.port == port }) {
			bridges[idx].token = token
			currentBridgeID = bridges[idx].id
		} else {
			let profile = BridgeProfile(name: host, host: host, port: port, token: token)
			bridges.append(profile)
			currentBridgeID = profile.id
		}
		Keychain.saveBridges(bridges)
	}

	/// Reconnect if not already connected/connecting (e.g. after foreground).
	func reconnectIfNeeded() {
		guard !userDisconnected, state != .connected, state != .connecting else { return }
		if case .failed = state { failureCount = 0; reconnectDelay = 1 } // fresh attempt
		connect()
	}

	/// Foreground liveness check: ping a live socket; reconnect if dead or down.
	/// Only applies while a bridge is open (sessions screen is showing).
	func checkConnection() {
		guard !userDisconnected, currentBridgeID != nil else { return }
		if state == .connected, let t = task {
			t.sendPing { [weak self] error in
				Task { @MainActor in
					guard let self, self.task === t else { return }
					if error != nil { self.connect() }
				}
			}
		} else {
			reconnectIfNeeded()
		}
	}

	private func scheduleReconnect() {
		guard !userDisconnected, reconnectTimer == nil else { return }
		state = .disconnected
		reconnectTimer = Timer.scheduledTimer(withTimeInterval: reconnectDelay, repeats: false) { [weak self] _ in
			Task { @MainActor in
				guard let self else { return }
				self.reconnectTimer = nil
				self.connect()
			}
		}
		reconnectDelay = min(reconnectDelay * 2, 15)
	}

	func refresh() { send(["type": "list_sessions"]) }

	/// Bridge profile derived from launch environment (dev / UI tests).
	static func envProfile() -> BridgeProfile? {
		guard let t = ProcessInfo.processInfo.environment["PIPE_BRIDGE_TOKEN"], !t.isEmpty else { return nil }
		let host = ProcessInfo.processInfo.environment["PIPE_BRIDGE_HOST"].flatMap { $0.isEmpty ? nil : $0 } ?? "127.0.0.1"
		let port = ProcessInfo.processInfo.environment["PIPE_BRIDGE_PORT"].flatMap { $0.isEmpty ? nil : $0 } ?? "7473"
		return BridgeProfile(name: host, host: host, port: port, token: t)
	}

	/// Return an existing profile matching host/port (updating its token) or add a new one.
	func ensureBridge(_ profile: BridgeProfile) -> BridgeProfile {
		if let idx = bridges.firstIndex(where: { $0.host == profile.host && $0.port == profile.port }) {
			bridges[idx].token = profile.token
			Keychain.saveBridges(bridges)
			return bridges[idx]
		}
		bridges.append(profile)
		Keychain.saveBridges(bridges)
		return profile
	}

	/// Persist connection credentials after a successful handshake.
	func saveCredentials() {
		saveCurrentBridge()
	}

	func openSession(_ id: String) {
		currentSessionID = id
		discardPendingDelta()
		chatItems = []
		isRunning = false
		usage = nil
		histHasMore = false; histBefore = nil; histLoading = false
		histInitialLoading = true
		pendingHistory.removeAll()
		imageFetchRequested.removeAll()
		visibleItemIDs.removeAll()
		send(["type": "open_session", "sessionID": id])
		requestHistory(id, mode: "replace")
		send(["type": "get_usage", "sessionID": id])
	}

	private func requestHistory(_ id: String, mode: String, before: String? = nil) {
		let reqId = UUID().uuidString
		pendingHistory[reqId] = (session: id, mode: mode)
		startTimeout(reqId) { [weak self] in
			guard let self else { return }
			self.pendingTimers.removeValue(forKey: reqId)
			guard self.pendingHistory.removeValue(forKey: reqId) != nil else { return }
			self.histLoading = false
			self.histInitialLoading = false
			self.chatItems.append(ChatItem(id: UUID().uuidString, kind: .notice, text: "✗ History request timed out"))
		}
		var req: [String: Any] = ["type": "get_history", "sessionID": id, "limit": 50, "reqId": reqId]
		if let b = before { req["before"] = b }
		send(req)
	}

	@discardableResult
	// MARK: - New session helpers (dir browsing, mkdir, tmux create)

	func listDirs(_ path: String?, completion: @escaping (Result<DirListing, BridgeRequestError>) -> Void) {
		guard state == .connected else { completion(.failure(BridgeRequestError(message: "Not connected"))); return }
		let reqId = UUID().uuidString
		pendingDirs[reqId] = completion
		startTimeout(reqId) { [weak self] in
			guard let self else { return }
			self.pendingTimers.removeValue(forKey: reqId)
			guard let cb = self.pendingDirs.removeValue(forKey: reqId) else { return }
			cb(.failure(BridgeRequestError(message: "Request timed out")))
		}
		var req: [String: Any] = ["type": "list_dirs", "reqId": reqId]
		if let path, !path.isEmpty { req["path"] = path }
		send(req)
	}

	func makeDirectory(parent: String, name: String, completion: @escaping (Result<String, BridgeRequestError>) -> Void) {
		guard state == .connected else { completion(.failure(BridgeRequestError(message: "Not connected"))); return }
		let reqId = UUID().uuidString
		pendingMkdirs[reqId] = completion
		startTimeout(reqId) { [weak self] in
			guard let self else { return }
			self.pendingTimers.removeValue(forKey: reqId)
			guard let cb = self.pendingMkdirs.removeValue(forKey: reqId) else { return }
			cb(.failure(BridgeRequestError(message: "Request timed out")))
		}
		send(["type": "mkdir", "reqId": reqId, "parent": parent, "name": name])
	}

	func createSession(cwd: String, name: String = "",
	                   completion: @escaping (Result<String, BridgeRequestError>) -> Void) {
		guard state == .connected else { completion(.failure(BridgeRequestError(message: "Not connected"))); return }
		let reqId = UUID().uuidString
		pendingCreate[reqId] = completion
		startTimeout(reqId) { [weak self] in
			guard let self else { return }
			self.pendingTimers.removeValue(forKey: reqId)
			guard let cb = self.pendingCreate.removeValue(forKey: reqId) else { return }
			cb(.failure(BridgeRequestError(message: "Request timed out")))
		}
		var req: [String: Any] = ["type": "create_session", "reqId": reqId, "path": cwd]
		if !name.isEmpty { req["name"] = name }
		send(req)
	}

	func listModels(sessionID: String, completion: @escaping (Result<ModelList, BridgeRequestError>) -> Void) {
		guard state == .connected else { completion(.failure(BridgeRequestError(message: "Not connected"))); return }
		let reqId = UUID().uuidString
		pendingModels[reqId] = completion
		startTimeout(reqId) { [weak self] in
			guard let self else { return }
			self.pendingTimers.removeValue(forKey: reqId)
			guard let cb = self.pendingModels.removeValue(forKey: reqId) else { return }
			cb(.failure(BridgeRequestError(message: "Request timed out")))
		}
		send(["type": "list_models", "sessionID": sessionID, "reqId": reqId])
	}

	func setModel(sessionID: String, provider: String, modelID: String,
	              completion: @escaping (Result<Void, BridgeRequestError>) -> Void) {
		guard state == .connected else { completion(.failure(BridgeRequestError(message: "Not connected"))); return }
		let reqId = UUID().uuidString
		pendingSetModel[reqId] = completion
		startTimeout(reqId) { [weak self] in
			guard let self else { return }
			self.pendingTimers.removeValue(forKey: reqId)
			guard let cb = self.pendingSetModel.removeValue(forKey: reqId) else { return }
			cb(.failure(BridgeRequestError(message: "Request timed out")))
		}
		send(["type": "set_model", "sessionID": sessionID, "reqId": reqId,
		      "provider": provider, "modelId": modelID])
	}

	private func startTimeout(_ reqId: String, onTimeout: @escaping () -> Void) {
		let t = Timer.scheduledTimer(withTimeInterval: requestTimeout, repeats: false) { _ in
			Task { @MainActor in onTimeout() }
		}
		pendingTimers[reqId] = t
	}

	private func finishRequest(_ reqId: String) {
		pendingTimers.removeValue(forKey: reqId)?.invalidate()
	}

	private func failPendingRequests(_ msg: String) {
		let err = BridgeRequestError(message: msg)
		let dirs = pendingDirs; pendingDirs.removeAll()
		dirs.values.forEach { $0(.failure(err)) }
		let mkdirs = pendingMkdirs; pendingMkdirs.removeAll()
		mkdirs.values.forEach { $0(.failure(err)) }
		let creates = pendingCreate; pendingCreate.removeAll()
		creates.values.forEach { $0(.failure(err)) }
		let models = pendingModels; pendingModels.removeAll()
		models.values.forEach { $0(.failure(err)) }
		let sets = pendingSetModel; pendingSetModel.removeAll()
		sets.values.forEach { $0(.failure(err)) }
		pendingTimers.values.forEach { $0.invalidate() }
		pendingTimers.removeAll()
		pendingHistory.removeAll()
		histLoading = false
		histInitialLoading = false
	}

	func loadOlder() -> Bool {
		guard let id = currentSessionID, histHasMore, !histLoading, let before = histBefore else { return false }
		histLoading = true
		requestHistory(id, mode: "prepend", before: before)
		return true
	}

	func closeSession() {
		if let id = currentSessionID { send(["type": "close_session", "sessionID": id]) }
		currentSessionID = nil
		discardPendingDelta()
		chatItems = []
		usage = nil
		pendingHistory.removeAll()
		imageFetchRequested.removeAll()
		visibleItemIDs.removeAll()
		histLoading = false
		histInitialLoading = false
	}

	private func wireImages(_ images: [Data]) -> [[String: Any]] {
		images.map { ["data": $0.base64EncodedString(), "mimeType": "image/jpeg"] }
	}

	private func localChatImages(_ images: [Data]) -> [ChatImage] {
		images.enumerated().map { idx, data in
			ChatImage(id: "local-\(UUID().uuidString)-\(idx)", mimeType: "image/jpeg",
					  bytes: data.count, image: ImageUtil.downsample(data: data, maxPixel: 700), local: true)
		}
	}

	private func outbound(_ type: String, sessionID: String, text: String, images: [Data]) -> [String: Any] {
		var req: [String: Any] = ["type": type, "sessionID": sessionID, "message": text]
		if !images.isEmpty { req["images"] = wireImages(images) }
		return req
	}

	func sendPrompt(_ text: String, images: [Data] = []) {
		guard let id = currentSessionID, !text.isEmpty || !images.isEmpty else { return }
		// Optimistic bubble: shows immediately (even on a slow network) with a
		// "Sending…" state until pi confirms it via message_end.
		let localId = "local-\(UUID().uuidString)"
		chatItems.append(ChatItem(id: localId, kind: .user, text: text,
								  localKind: "prompt", sendState: "sending",
								  images: localChatImages(images), uploadImages: images))
		sendLocal(outbound("prompt", sessionID: id, text: text, images: images), localId: localId)
	}

	func compact(_ instructions: String = "") {
		guard let id = currentSessionID else { return }
		var req: [String: Any] = ["type": "compact", "sessionID": id]
		if !instructions.isEmpty { req["message"] = instructions }
		send(req)
	}

	func reloadExtensions() {
		guard let id = currentSessionID else { return }
		send(["type": "reload", "sessionID": id])
	}

	func setName(_ name: String) {
		guard let id = currentSessionID, !name.isEmpty else { return }
		send(["type": "name", "sessionID": id, "message": name])
	}

	func steer(_ text: String, images: [Data] = []) {
		guard let id = currentSessionID, !text.isEmpty || !images.isEmpty else { return }
		// Show it right away at the bottom until pi delivers the real user message.
		let localId = "local-\(UUID().uuidString)"
		chatItems.append(ChatItem(id: localId, kind: .user, text: text, pending: "steer",
								  localKind: "steer", sendState: "sending",
								  images: localChatImages(images), uploadImages: images))
		sendLocal(outbound("steer", sessionID: id, text: text, images: images), localId: localId)
	}

	/// Queue a message to be processed after the current agent run finishes.
	func followUp(_ text: String, images: [Data] = []) {
		guard let id = currentSessionID, !text.isEmpty || !images.isEmpty else { return }
		let localId = "local-\(UUID().uuidString)"
		chatItems.append(ChatItem(id: localId, kind: .user, text: text, pending: "followup",
								  localKind: "followup", sendState: "sending",
								  images: localChatImages(images), uploadImages: images))
		sendLocal(outbound("followup", sessionID: id, text: text, images: images), localId: localId)
	}

	/// Re-send a failed local message (same bubble, back to "sending").
	func retryLocal(_ localId: String) {
		guard let idx = chatItems.firstIndex(where: { $0.id == localId }),
			  let sid = currentSessionID,
			  !chatItems[idx].text.isEmpty || !chatItems[idx].uploadImages.isEmpty else { return }
		let item = chatItems[idx]
		chatItems[idx].sendState = "sending"
		let type: String
		if item.pending == "steer" || item.localKind == "steer" { type = "steer" }
		else if item.pending == "followup" || item.localKind == "followup" { type = "followup" }
		else { type = "prompt" }
		sendLocal(outbound(type, sessionID: sid, text: item.text, images: item.uploadImages), localId: localId)
	}

	private func markLocalFailed(_ localId: String) {
		guard let idx = chatItems.firstIndex(where: { $0.id == localId }) else { return }
		if !chatItems[idx].localKind.isEmpty { chatItems[idx].sendState = "failed" }
	}

	/// Record outbound messages (bounded) so unit tests can verify what was sent.
	var sentForTesting: [[String: Any]] = []

	private func recordSent(_ obj: [String: Any]) {
		#if DEBUG
		var copy = obj
		copy["token"] = nil // never retain the bearer token in the test buffer
		sentForTesting.append(copy)
		if sentForTesting.count > 100 { sentForTesting.removeFirst(sentForTesting.count - 100) }
		#endif
	}

	/// Test hook: replaces the WebSocket send path for locally-tracked messages.
	var testTransport: ((String, @escaping (Error?) -> Void) -> Void)?

	private func sendLocal(_ obj: [String: Any], localId: String) {
		guard let data = try? JSONSerialization.data(withJSONObject: obj),
			  let str = String(data: data, encoding: .utf8) else {
			markLocalFailed(localId)
			return
		}
		recordSent(obj)
		if let transport = testTransport {
			transport(str) { [weak self] error in
				guard error != nil else { return }
				Task { @MainActor in self?.markLocalFailed(localId) }
			}
			return
		}
		guard state == .connected, let t = task else {
			markLocalFailed(localId)
			return
		}
		t.send(.string(str)) { [weak self] error in
			guard error != nil else { return }
			Task { @MainActor in self?.markLocalFailed(localId) }
		}
	}

	func abort() {
		guard let id = currentSessionID else { return }
		send(["type": "abort", "sessionID": id])
	}

	func requestEntry(_ entryId: String, forDetails: Bool = false) {
		guard let id = currentSessionID, !entryId.isEmpty else { return }
		if forDetails {
			for i in chatItems.indices where chatItems[i].entryId == entryId {
				chatItems[i].detailLoading = true
			}
		}
		send(["type": "get_entry", "sessionID": id, "entryId": entryId])
	}

	private func fetchImagesIfNeeded(entryId: String) {
		guard !entryId.isEmpty, !imageFetchRequested.contains(entryId) else { return }
		imageFetchRequested.insert(entryId)
		requestEntry(entryId)
	}

	// MARK: - Viewport-driven image lifecycle

	/// Called by the list when a row appears on screen (LazyVStack).
	func itemBecameVisible(_ itemId: String) {
		visibleItemIDs.insert(itemId)
		loadImagesIfNeeded(for: itemId)
	}

	/// Called when a row is recycled off screen. Drop its decoded bitmaps so
	/// memory stays proportional to what's actually visible.
	func itemBecameInvisible(_ itemId: String) {
		visibleItemIDs.remove(itemId)
		guard let idx = chatItems.firstIndex(where: { $0.id == itemId }) else { return }
		let entryId = chatItems[idx].entryId
		var cleared = false
		for j in chatItems[idx].images.indices where chatItems[idx].images[j].image != nil {
			chatItems[idx].images[j].image = nil
			chatItems[idx].images[j].loading = false
			cleared = true
		}
		// Allow a later visible pass to reload from disk or refetch if needed.
		if cleared && !entryId.isEmpty && !visibleItemIDs.contains(where: { id in
			chatItems.first(where: { $0.id == id })?.entryId == entryId
		}) {
			imageFetchRequested.remove(entryId)
		}
	}

	/// Load image data for one row: memory cache → disk cache → get_entry.
	private func loadImagesIfNeeded(for itemId: String) {
		guard let idx = chatItems.firstIndex(where: { $0.id == itemId }) else { return }
		guard !chatItems[idx].images.isEmpty else { return }
		let entryId = chatItems[idx].entryId
		var needsFetch = false
		var diskDecodes: [(String, Data)] = []
		for j in chatItems[idx].images.indices where chatItems[idx].images[j].image == nil && !chatItems[idx].images[j].failed {
			let key = chatItems[idx].images[j].id
			if let cached = ImageStore.shared.thumbnail(forKey: key) {
				chatItems[idx].images[j].image = cached
				chatItems[idx].images[j].loading = false
			} else if ImageStore.shared.hasDiskData(forKey: key), let data = ImageStore.shared.diskData(forKey: key) {
				chatItems[idx].images[j].loading = true
				diskDecodes.append((key, data))
			} else {
				needsFetch = true
			}
		}
		for (key, data) in diskDecodes {
			decodeImageAsync(key: key, data: data, entryId: entryId)
		}
		if needsFetch && !entryId.isEmpty {
			// Mark loading so the placeholder stays a spinner while get_entry is in flight.
			for j in chatItems[idx].images.indices where chatItems[idx].images[j].image == nil && !chatItems[idx].images[j].failed {
				chatItems[idx].images[j].loading = true
			}
			fetchImagesIfNeeded(entryId: entryId)
		}
	}

	private func decodeImageAsync(key: String, data: Data, entryId: String) {
		let sid = currentSessionID
		Task { [weak self] in
			let ui = await Task.detached(priority: .userInitiated) {
				ImageUtil.downsample(data: data, maxPixel: 800)
			}.value
			guard let self, self.currentSessionID == sid else { return }
			if let ui { ImageStore.shared.store(ui, forKey: key) }
			for i in self.chatItems.indices where self.chatItems[i].entryId == entryId || self.chatItems[i].images.contains(where: { $0.id == key }) {
				if let ii = self.chatItems[i].images.firstIndex(where: { $0.id == key }) {
					self.chatItems[i].images[ii].loading = false
					if let ui { self.chatItems[i].images[ii].image = ui }
					else { self.chatItems[i].images[ii].failed = true }
				}
			}
		}
	}

	private func send(_ obj: [String: Any]) {
		recordSent(obj)
		guard let data = try? JSONSerialization.data(withJSONObject: obj),
			  let str = String(data: data, encoding: .utf8) else { return }
		task?.send(.string(str)) { _ in }
	}

	private func receive(on t: URLSessionWebSocketTask) {
		t.receive { [weak self] result in
			Task { @MainActor in
				// Ignore callbacks from a superseded connection (reconnect race: an old
				// task's late success/failure must not drive the new one).
				guard let self, self.task === t else { return }
				switch result {
				case .failure:
					self.handleConnectionFailure()
				case .success(let message):
					if case .string(let text) = message { self.handle(text) }
					self.receive(on: t)
				}
			}
		}
	}

	func handle(_ text: String) {
		guard let data = text.data(using: .utf8),
			  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			  let type = obj["type"] as? String else { return }
		switch type {
		case "hello_ack":
			state = .connected
			reconnectDelay = 1
			failureCount = 0
			connectTimeoutTask?.cancel(); connectTimeoutTask = nil
			saveCredentials()
			refresh()
			// Restore the open session after a reconnect: subscriptions are
			// per-connection on the bridge, so re-subscribe before refetching —
			// otherwise live events for the open chat are silently lost.
			if let id = currentSessionID {
				send(["type": "open_session", "sessionID": id])
				pendingHistory.removeAll()
				imageFetchRequested.removeAll()
				requestHistory(id, mode: "replace")
			}
		case "sessions":
			if let arr = obj["sessions"] {
				let d = try? JSONSerialization.data(withJSONObject: arr)
				let decoded = (try? JSONDecoder().decode([SessionInfo].self, from: d ?? Data())) ?? []
				sessions = SessionInfo.sorted(decoded)
			}
		case "dirs":
			guard let reqId = obj["reqId"] as? String else { break }
			finishRequest(reqId)
			guard let cb = pendingDirs.removeValue(forKey: reqId) else { break }
			let names = (obj["dirs"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
			cb(.success(DirListing(path: obj["path"] as? String ?? "",
			                       parent: obj["parent"] as? String ?? "",
			                       dirs: names)))
		case "mkdir_ok":
			guard let reqId = obj["reqId"] as? String else { break }
			finishRequest(reqId)
			guard let cb = pendingMkdirs.removeValue(forKey: reqId) else { break }
			cb(.success(obj["path"] as? String ?? ""))
		case "session_created":
			guard let reqId = obj["reqId"] as? String else { break }
			finishRequest(reqId)
			guard let cb = pendingCreate.removeValue(forKey: reqId) else { break }
			cb(.success(obj["tmux"] as? String ?? ""))
		case "models":
			guard let reqId = obj["reqId"] as? String else { break }
			finishRequest(reqId)
			guard let cb = pendingModels.removeValue(forKey: reqId) else { break }
			let arr = obj["models"] ?? []
			let data = try? JSONSerialization.data(withJSONObject: arr)
			let decoded = (try? JSONDecoder().decode([ModelInfo].self, from: data ?? Data())) ?? []
			cb(.success(ModelList(current: obj["current"] as? String, models: decoded)))
		case "model_changed":
			guard let reqId = obj["reqId"] as? String else { break }
			finishRequest(reqId)
			guard let cb = pendingSetModel.removeValue(forKey: reqId) else { break }
			cb(.success(()))
		case "error":
			let msg = obj["error"] as? String ?? "error"
			if let reqId = obj["reqId"] as? String {
				finishRequest(reqId)
				let err = BridgeRequestError(message: msg)
				if let cb = pendingDirs.removeValue(forKey: reqId) { cb(.failure(err)); break }
				if let cb = pendingMkdirs.removeValue(forKey: reqId) { cb(.failure(err)); break }
				if let cb = pendingCreate.removeValue(forKey: reqId) { cb(.failure(err)); break }
				if let cb = pendingModels.removeValue(forKey: reqId) { cb(.failure(err)); break }
				if let cb = pendingSetModel.removeValue(forKey: reqId) { cb(.failure(err)); break }
			}
			// Failed history request: release the pending entry, keep the chat.
			if let reqId = obj["reqId"] as? String, pendingHistory.removeValue(forKey: reqId) != nil {
				histLoading = false
				histInitialLoading = false
				break
			}
			if msg.contains("token") || msg.contains("unknown role") {
				failPendingRequests(msg)
				state = .failed(msg)
			} else if let sid = obj["sessionID"] as? String, sid == currentSessionID {
				for i in chatItems.indices where chatItems[i].detailLoading {
					chatItems[i].detailLoading = false
				}
				chatItems.append(ChatItem(id: UUID().uuidString, kind: .notice, text: "✗ \(msg)"))
			}
		case "history":
			// Correlate by reqId so stale / foreign pages never clobber the view.
			guard let reqId = obj["reqId"] as? String else { break }
			finishRequest(reqId)
			guard let pending = pendingHistory.removeValue(forKey: reqId) else { break }
			guard pending.session == currentSessionID else { break }
			if let sid = obj["sessionID"] as? String, sid != currentSessionID { break }
			if let entries = obj["entries"] as? [[String: Any]] {
				let items = entries.compactMap { ChatParser.fromEntry($0) }
				if pending.mode == "prepend" { chatItems.insert(contentsOf: items, at: 0) }
				else {
					discardPendingDelta()
					// Keep locally-shown queued messages (steer/followup) at the bottom
					// until pi actually delivers them — but drop any that already
					// appear as user messages in the loaded transcript (e.g. the
					// message was delivered while the connection was down, so its
					// live message_end was missed).
					let delivered = Set(items.filter { $0.kind == .user }.map { $0.text })
					// Keep local bubbles (queued/sending/failed) unless the transcript
					// already contains their message (delivered while disconnected).
					let queued = chatItems.filter {
						(!$0.localKind.isEmpty || !$0.pending.isEmpty) && !delivered.contains($0.text)
					}
					chatItems = items + queued
				}
			}
			// Rows that stay visible across a replace keep their SwiftUI identity
			// and may not fire onAppear again — reload their images explicitly.
			for id in visibleItemIDs {
				loadImagesIfNeeded(for: id)
			}
			histHasMore = obj["hasMore"] as? Bool ?? false
			histBefore = obj["before"] as? String
			histLoading = false
			histInitialLoading = false
		case "thinking":
			if let sid = obj["sessionID"] as? String, sid != currentSessionID { break }
			if let entryId = obj["entryId"] as? String,
			   let idx = chatItems.firstIndex(where: { $0.entryId == entryId }) {
				chatItems[idx].thinking = obj["thinking"] as? String ?? ""
				chatItems[idx].thinkingTruncated = false
			}
		case "entry":
			if let sid = obj["sessionID"] as? String, sid != currentSessionID { break }
			if let entryId = obj["entryId"] as? String {
				for i in chatItems.indices where chatItems[i].entryId == entryId {
					chatItems[i].detailLoading = false
				}
			}
			if let entryId = obj["entryId"] as? String,
			   let entry = obj["entry"] as? [String: Any],
			   let msg = entry["message"] as? [String: Any] {
				let role = msg["role"] as? String
				let content = msg["content"]
				let rawImages = ChatParser.rawImageBlocks(content)
				for i in chatItems.indices where chatItems[i].entryId == entryId {
					if role == "assistant" {
						chatItems[i].thinking = ChatParser.contentThinking(content)
						chatItems[i].thinkingTruncated = false
					} else if role == "toolResult" {
						chatItems[i].toolResult = ChatParser.contentText(content)
						chatItems[i].toolTruncated = false
					}
					if !rawImages.isEmpty {
						chatItems[i].images = rawImages.enumerated().map { idx, b in
							let key = "\(entryId)-\(idx)"
							let bytes = b.data.count * 3 / 4
							if let cached = ImageStore.shared.thumbnail(forKey: key) {
								return ChatImage(id: key, mimeType: b.mimeType, bytes: bytes, image: cached)
							}
							return ChatImage(id: key, mimeType: b.mimeType, bytes: bytes, loading: true)
						}
					}
				}
				if !rawImages.isEmpty {
					let sid = currentSessionID
					// Persist original bytes to the disk cache (background), then
					// decode 800px thumbnails off the main thread.
					Task { [weak self] in
						let decoded: [(String, UIImage?)] = await Task.detached(priority: .userInitiated) { () -> [(String, UIImage?)] in
							var out: [(String, UIImage?)] = []
							for (idx, b) in rawImages.enumerated() {
								let key = "\(entryId)-\(idx)"
								guard let data = Data(base64Encoded: b.data, options: .ignoreUnknownCharacters) else {
									out.append((key, nil)); continue
								}
								ImageStore.shared.storeDisk(data, forKey: key)
								out.append((key, ImageUtil.downsample(data: data, maxPixel: 800)))
							}
							return out
						}.value
						guard let self, self.currentSessionID == sid else { return }
						for (key, ui) in decoded {
							if let ui { ImageStore.shared.store(ui, forKey: key) }
							let itemId = self.chatItems.first(where: { $0.entryId == entryId && $0.images.contains(where: { $0.id == key }) })?.id
							if let itemId, !self.visibleItemIDs.contains(itemId) {
								// Row scrolled away while decoding — don't retain bitmap.
								continue
							}
							for i in self.chatItems.indices where self.chatItems[i].entryId == entryId {
								if let ii = self.chatItems[i].images.firstIndex(where: { $0.id == key }) {
									self.chatItems[i].images[ii].loading = false
									if let ui { self.chatItems[i].images[ii].image = ui }
									else { self.chatItems[i].images[ii].failed = true }
								}
							}
						}
					}
				}
			} else if let entryId = obj["entryId"] as? String {
				// Entry missing → placeholders can never load.
				for i in chatItems.indices where chatItems[i].entryId == entryId {
					for j in chatItems[i].images.indices where chatItems[i].images[j].image == nil {
						chatItems[i].images[j].loading = false
						chatItems[i].images[j].failed = true
					}
				}
			}
		case "usage":
			if let sid = obj["sessionID"] as? String, sid != currentSessionID { break }
			if let u = obj["usage"] as? [String: Any],
			   let data = try? JSONSerialization.data(withJSONObject: u),
			   let decoded = try? JSONDecoder().decode(UsageInfo.self, from: data) {
				usage = decoded
			}
		case "event":
			// Drop events for sessions other than the open one (in-flight events
			// from a previous session must not bleed into the current chat).
			if let sid = obj["sessionID"] as? String, sid != currentSessionID { break }
			handleEvent(obj["event"] as? [String: Any] ?? [:])
		case "status":
			if let sid = obj["sessionID"] as? String, sid != currentSessionID { break }
			isRunning = (obj["status"] as? String) == "running"
		default:
			break
		}
	}

	private func handleEvent(_ event: [String: Any]) {
		guard let type = event["type"] as? String else { return }
		switch type {
		case "agent_start":
			isRunning = true
		case "agent_settled", "agent_end":
			isRunning = false
			if type == "agent_settled" {
				// A settled run has no remaining queued work: any pending
				// steer/follow-up bubble that was never delivered (e.g. aborted,
				// which returns queued messages to the editor) is stale.
				chatItems.removeAll { !$0.pending.isEmpty }
				if let id = currentSessionID {
					requestHistory(id, mode: "replace") // canonicalize live items
				}
			}
		case "message_end":
			flushDeltas() // ensure any buffered streamed text lands before the final message
			if let msg = event["message"] as? [String: Any],
			   let item = ChatParser.fromMessageEnd(msg) {
				if item.kind == .user {
					// A local bubble (prompt / queued steer / follow-up) was confirmed:
					// flip it to delivered IN PLACE (same id / same row) so the chat
					// layout doesn't jump on send.
					let exact = chatItems.firstIndex(where: {
						(!$0.localKind.isEmpty || !$0.pending.isEmpty) && $0.text == item.text
					})
					let fallback = exact ?? chatItems.firstIndex(where: { !$0.pending.isEmpty })
					if let idx = fallback {
						chatItems[idx].pending = ""
						chatItems[idx].localKind = ""
						chatItems[idx].sendState = ""
						chatItems[idx].uploadImages = []
						if chatItems[idx].text != item.text { chatItems[idx].text = item.text }
						if chatItems[idx].images.isEmpty && !item.images.isEmpty {
							chatItems[idx].images = item.images
						}
						return
					}
				}
				// Replace a streaming placeholder or append.
				if item.kind == .assistant, let last = chatItems.last, last.streaming {
					chatItems[chatItems.count - 1] = item
				} else if !chatItems.contains(where: { $0.id == item.id }) {
					chatItems.append(item)
				}
			}
		case "message_update":
			if let ame = event["assistantMessageEvent"] as? [String: Any],
			   ame["type"] as? String == "text_delta",
			   let delta = ame["delta"] as? String {
				pendingDelta += delta
				scheduleDeltaFlush()
			}
		case "tool_execution_start":
			let name = event["toolName"] as? String ?? "tool"
			let summary = event["summary"] as? String ?? ""
			let callId = event["toolCallId"] as? String ?? ""
			if callId.isEmpty || !chatItems.contains(where: { $0.toolCallId == callId && $0.kind == .tool }) {
				chatItems.append(ChatItem(id: "tool-\(callId.isEmpty ? UUID().uuidString : callId)", kind: .tool,
										  toolName: name, toolSummary: summary, toolTruncated: true,
										  toolCallId: callId, toolRunning: true))
			}
		case "tool_execution_end":
			let name = event["toolName"] as? String ?? "tool"
			let isErr = (event["isError"] as? Bool) ?? false
			let callId = event["toolCallId"] as? String ?? ""
			if !callId.isEmpty, let idx = chatItems.lastIndex(where: { $0.kind == .tool && $0.toolCallId == callId }) {
				chatItems[idx].toolRunning = false
				chatItems[idx].toolError = isErr
				chatItems[idx].toolTruncated = true
			} else {
				chatItems.append(ChatItem(id: UUID().uuidString, kind: .tool,
										  toolName: name, toolError: isErr, toolTruncated: true,
										  toolCallId: callId))
			}
		case "input":
			// A steer / follow-up queued from the desktop TUI or another client.
			guard let text = event["text"] as? String, !text.isEmpty else { break }
			let behavior = event["streamingBehavior"] as? String
			let label: String
			if behavior == "steer" { label = "steer" }
			else if behavior == "followUp" { label = "followup" }
			else { break }
			if !chatItems.contains(where: { !$0.pending.isEmpty && $0.text == text }) {
				chatItems.append(ChatItem(id: "pending-\(UUID().uuidString)", kind: .user, text: text, pending: label))
			}
		case "session_tree":
			if let id = currentSessionID {
				requestHistory(id, mode: "replace") // branch navigated (/tree) → reload
			}
		case "session_before_compact":
			if !chatItems.contains(where: { $0.id == "compacting" }) {
				chatItems.append(ChatItem(id: "compacting", kind: .notice, text: "Compacting…"))
			}
		case "session_compact":
			chatItems.removeAll { $0.id == "compacting" }
			let reason = event["reason"] as? String ?? ""
			chatItems.append(ChatItem(id: UUID().uuidString, kind: .notice, text: "✓ Compacted (\(reason))"))
		case "session_compact_failed":
			chatItems.removeAll { $0.id == "compacting" }
			let aborted = event["aborted"] as? Bool ?? false
			let err = event["errorMessage"] as? String ?? ""
			let msg = aborted ? "Compact cancelled" : "Compact failed: \(err)"
			chatItems.append(ChatItem(id: UUID().uuidString, kind: .notice, text: "✗ \(msg)"))
		case "ui_prompt_start":
			let title = (event["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
				?? (event["kind"] as? String) ?? "prompt"
			chatItems.removeAll { $0.id == "ui-prompt" }
			chatItems.append(ChatItem(id: "ui-prompt", kind: .notice, text: "Waiting for desktop input · \(title)"))
		case "ui_prompt_end":
			chatItems.removeAll { $0.id == "ui-prompt" }
		case "notice":
			if let text = event["text"] as? String, !text.isEmpty {
				chatItems.append(ChatItem(id: UUID().uuidString, kind: .notice, text: text))
			}
		default:
			break
		}
	}
}