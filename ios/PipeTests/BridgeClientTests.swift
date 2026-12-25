import XCTest
@testable import Pipe

@MainActor
final class BridgeClientTests: XCTestCase {
	override func setUp() {
		super.setUp()
		ImageStore.shared.clearAll()
	}

	private func send(_ client: BridgeClient, _ obj: [String: Any]) {
		let data = try! JSONSerialization.data(withJSONObject: obj)
		client.handle(String(data: data, encoding: .utf8)!)
	}

	private func replaceReqId(_ client: BridgeClient, for session: String) -> String? {
		client.pendingHistory.first { $0.value.session == session && $0.value.mode == "replace" }?.key
	}

	private func replyHistory(_ client: BridgeClient, session: String, entries: [[String: Any]],
	                          hasMore: Bool = false, before: String? = nil) {
		guard let reqId = replaceReqId(client, for: session) else {
			XCTFail("no pending replace request")
			return
		}
		var msg: [String: Any] = [
			"type": "history", "sessionID": session, "reqId": reqId,
			"entries": entries, "hasMore": hasMore,
		]
		if let before { msg["before"] = before }
		send(client, msg)
	}

	private func userEntry(_ id: String, _ text: String) -> [String: Any] {
		["id": id, "type": "message", "message": ["role": "user", "content": text]]
	}

	// MARK: - History correlation

	func testUncorrelatedHistoryIsIgnored() {
		let c = BridgeClient()
		c.openSession("s1")
		send(c, ["type": "history", "sessionID": "s1", "reqId": "bogus",
		          "entries": [userEntry("e1", "old")], "hasMore": false])
		XCTAssertTrue(c.chatItems.isEmpty, "history with unknown reqId must be ignored")
	}

	func testCorrelatedHistoryReplacesChat() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [userEntry("e1", "hi")])
		XCTAssertEqual(c.chatItems.count, 1)
		XCTAssertEqual(c.chatItems.first?.text, "hi")
	}

	func testHistoryForOtherSessionIgnored() {
		let c = BridgeClient()
		c.openSession("s1")
		let reqId = replaceReqId(c, for: "s1")!
		// Response claims a different sessionID than the request → ignore.
		send(c, ["type": "history", "sessionID": "s2", "reqId": reqId,
		          "entries": [userEntry("e1", "x")], "hasMore": false])
		XCTAssertTrue(c.chatItems.isEmpty)
	}

	// MARK: - Event filtering

	func testEventsFilteredBySessionID() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [userEntry("e1", "hi")])

		// Event for another session must not touch the current chat.
		send(c, ["type": "event", "sessionID": "other",
		          "event": ["type": "tool_execution_end", "toolName": "bash", "isError": false]])
		XCTAssertEqual(c.chatItems.count, 1, "foreign session event must be ignored")

		// Event for the current session is applied.
		send(c, ["type": "event", "sessionID": "s1",
		          "event": ["type": "tool_execution_end", "toolName": "bash", "isError": false]])
		XCTAssertEqual(c.chatItems.count, 2)
		XCTAssertEqual(c.chatItems.last?.kind, .tool)
	}

	func testStatusFilteredBySessionID() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		send(c, ["type": "status", "sessionID": "other", "status": "running"])
		XCTAssertFalse(c.isRunning)
		send(c, ["type": "status", "sessionID": "s1", "status": "running"])
		XCTAssertTrue(c.isRunning)
	}

	func testEntryResponseAppliesToCurrentSessionOnly() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [
			["id": "e1", "type": "message", "message": ["role": "toolResult",
				"toolName": "bash", "toolCallId": "t1", "isError": false, "truncated": true]],
		])
		XCTAssertEqual(c.chatItems.first?.toolTruncated, true)

		// Foreign session's entry is ignored.
		send(c, ["type": "entry", "sessionID": "other", "entryId": "e1",
		          "entry": ["id": "e1", "message": ["role": "toolResult", "content": "FULL"]]])
		XCTAssertEqual(c.chatItems.first?.toolResult, "")

		send(c, ["type": "entry", "sessionID": "s1", "entryId": "e1",
		          "entry": ["id": "e1", "message": ["role": "toolResult", "content": [["type": "text", "text": "FULL"]]]]])
		XCTAssertEqual(c.chatItems.first?.toolResult, "FULL")
		XCTAssertEqual(c.chatItems.first?.toolTruncated, false)
	}

	// MARK: - Streaming coalescing

	func testStreamingDeltasCoalescedIntoOneBubble() async throws {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		for chunk in ["Hel", "lo ", "world"] {
			send(c, ["type": "event", "sessionID": "s1",
			          "event": ["type": "message_update",
			                    "assistantMessageEvent": ["type": "text_delta", "delta": chunk]]])
		}
		// Nothing published until the 50ms batch fires.
		XCTAssertTrue(c.chatItems.isEmpty)
		try await Task.sleep(nanoseconds: 200_000_000)
		XCTAssertEqual(c.chatItems.count, 1)
		XCTAssertEqual(c.chatItems.last?.text, "Hello world")
		XCTAssertEqual(c.chatItems.last?.streaming, true)
	}

	func testMessageEndReplacesStreamingBubble() async throws {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		send(c, ["type": "event", "sessionID": "s1",
		          "event": ["type": "message_update",
		                    "assistantMessageEvent": ["type": "text_delta", "delta": "partial"]]])
		// message_end arrives before the 50ms batch: buffered text must be flushed first.
		send(c, ["type": "event", "sessionID": "s1",
		          "event": ["type": "message_end",
		                    "message": ["role": "assistant", "timestamp": 123,
		                                "content": [["type": "text", "text": "final answer"]]]]])
		XCTAssertEqual(c.chatItems.count, 1)
		XCTAssertEqual(c.chatItems.last?.text, "final answer")
		XCTAssertEqual(c.chatItems.last?.streaming, false)
		try await Task.sleep(nanoseconds: 150_000_000)
		XCTAssertEqual(c.chatItems.count, 1, "no extra bubble after final message")
	}

	// MARK: - Errors

	func testHistoryErrorKeepsChatAndClearsPending() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [userEntry("e1", "keep me")], hasMore: true, before: "b0")
		XCTAssertEqual(c.pendingHistory.count, 0)
		c.loadOlder()
		XCTAssertEqual(c.pendingHistory.count, 1)
		let pend = c.pendingHistory.keys.first!
		send(c, ["type": "error", "error": "session offline", "sessionID": "s1", "reqId": pend])
		XCTAssertEqual(c.pendingHistory.count, 0, "error should release the failed request")
		XCTAssertEqual(c.chatItems.first?.text, "keep me", "error must not wipe the chat")
	}

	func testCommandErrorShowsNoticeNotConnectScreen() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		send(c, ["type": "error", "error": "session not connected", "sessionID": "s1"])
		XCTAssertEqual(c.chatItems.last?.kind, .notice)
		XCTAssertNotEqual(c.state, .failed("session not connected"))
	}

	func testAuthErrorSetsFailed() {
		let c = BridgeClient()
		send(c, ["type": "error", "error": "invalid token"])
		if case .failed(let msg) = c.state {
			XCTAssertEqual(msg, "invalid token")
		} else {
			XCTFail("auth error should set failed state, got \(c.state)")
		}
	}

	// MARK: - New session helpers

	func testListDirsRequestAndResponse() {
		let c = BridgeClient()
		send(c, ["type": "hello_ack"])
		var got: DirListing?
		c.listDirs(nil) { if case .success(let l) = $0 { got = l } }
		let req = c.sentForTesting.last { ($0["type"] as? String) == "list_dirs" }
		XCTAssertNotNil(req)
		let reqId = req?["reqId"] as? String ?? ""
		send(c, ["type": "dirs", "reqId": reqId, "path": "/Users/x", "parent": "/Users",
		          "dirs": [["name": "a"], ["name": "b"]]])
		XCTAssertEqual(got?.path, "/Users/x")
		XCTAssertEqual(got?.parent, "/Users")
		XCTAssertEqual(got?.dirs, ["a", "b"])
	}

	func testListDirsErrorRoutesToCallback() {
		let c = BridgeClient()
		send(c, ["type": "hello_ack"])
		var err: String?
		c.listDirs("/etc") { if case .failure(let e) = $0 { err = e.message } }
		let reqId = c.sentForTesting.last { ($0["type"] as? String) == "list_dirs" }?["reqId"] as? String ?? ""
		send(c, ["type": "error", "reqId": reqId, "error": "path is outside home directory"])
		XCTAssertEqual(err, "path is outside home directory")
	}

	func testMakeDirectoryAndCreateSession() {
		let c = BridgeClient()
		send(c, ["type": "hello_ack"])
		var mkdirPath: String?
		c.makeDirectory(parent: "/Users/x", name: "new") { if case .success(let p) = $0 { mkdirPath = p } }
		let mReq = c.sentForTesting.last { ($0["type"] as? String) == "mkdir" }
		XCTAssertEqual(mReq?["name"] as? String, "new")
		send(c, ["type": "mkdir_ok", "reqId": mReq?["reqId"] as? String ?? "", "path": "/Users/x/new"])
		XCTAssertEqual(mkdirPath, "/Users/x/new")

		var tmux: String?
		c.createSession(cwd: "/Users/x/new", name: "new") { if case .success(let t) = $0 { tmux = t } }
		let cReq = c.sentForTesting.last { ($0["type"] as? String) == "create_session" }
		XCTAssertEqual(cReq?["path"] as? String, "/Users/x/new")
		XCTAssertEqual(cReq?["name"] as? String, "new")
		send(c, ["type": "session_created", "reqId": cReq?["reqId"] as? String ?? "", "tmux": "pipe-abcd1234"])
		XCTAssertEqual(tmux, "pipe-abcd1234")
	}

	func testPendingRequestTimesOut() async throws {
		let c = BridgeClient()
		c.requestTimeout = 0.2
		send(c, ["type": "hello_ack"])
		var err: String?
		let exp = expectation(description: "timeout")
		c.listDirs("/Users/x") { if case .failure(let e) = $0 { err = e.message; exp.fulfill() } }
		await fulfillment(of: [exp], timeout: 3)
		XCTAssertEqual(err, "Request timed out")
	}

	func testPendingRequestsFailOnDisconnect() async throws {
		let c = BridgeClient()
		send(c, ["type": "hello_ack"])
		var err: String?
		let exp = expectation(description: "disconnect")
		c.createSession(cwd: "/Users/x") { if case .failure(let e) = $0 { err = e.message; exp.fulfill() } }
		c.host = "127.0.0.1"; c.port = "1"; c.token = "x"
		c.connectTimeoutNanos = 100_000_000
		c.maxConnectFailures = 1
		c.connect()
		await fulfillment(of: [exp], timeout: 3)
		XCTAssertNotNil(err)
	}

	func testTimeoutIsClearedWhenResponseArrives() async throws {
		let c = BridgeClient()
		c.requestTimeout = 0.2
		send(c, ["type": "hello_ack"])
		var got: DirListing?
		c.listDirs(nil) { if case .success(let l) = $0 { got = l } }
		let reqId = c.sentForTesting.last { ($0["type"] as? String) == "list_dirs" }?["reqId"] as? String ?? ""
		send(c, ["type": "dirs", "reqId": reqId, "path": "/Users/x", "parent": "", "dirs": []])
		try await Task.sleep(nanoseconds: 400_000_000)
		XCTAssertEqual(got?.path, "/Users/x")
	}

	func testListModelsAndSetModel() {
		let c = BridgeClient()
		send(c, ["type": "hello_ack"])
		c.openSession("s1")

		var list: ModelList?
		c.listModels(sessionID: "s1") { if case .success(let l) = $0 { list = l } }
		let req = c.sentForTesting.last { ($0["type"] as? String) == "list_models" }
		XCTAssertEqual(req?["sessionID"] as? String, "s1")
		send(c, ["type": "models", "reqId": req?["reqId"] as? String ?? "", "current": "p/a",
		          "models": [["provider": "p", "id": "a", "name": "A", "contextWindow": 1000, "reasoning": true]]])
		XCTAssertEqual(list?.current, "p/a")
		XCTAssertEqual(list?.models.first?.key, "p/a")
		XCTAssertEqual(list?.models.first?.displayName, "A")

		var ok = false
		c.setModel(sessionID: "s1", provider: "p", modelID: "b") { if case .success = $0 { ok = true } }
		let setReq = c.sentForTesting.last { ($0["type"] as? String) == "set_model" }
		XCTAssertEqual(setReq?["provider"] as? String, "p")
		XCTAssertEqual(setReq?["modelId"] as? String, "b")
		send(c, ["type": "model_changed", "reqId": setReq?["reqId"] as? String ?? ""])
		XCTAssertTrue(ok)

		var err: String?
		c.setModel(sessionID: "s1", provider: "p", modelID: "c") { if case .failure(let e) = $0 { err = e.message } }
		let setReq2 = c.sentForTesting.last { ($0["type"] as? String) == "set_model" }
		send(c, ["type": "error", "reqId": setReq2?["reqId"] as? String ?? "", "error": "no credentials for provider p"])
		XCTAssertEqual(err, "no credentials for provider p")
	}

	// MARK: - wss

	func testBridgeURLUsesWSS() {
		let url = BridgeClient.bridgeURL(host: "192.168.1.9", port: "7473")
		XCTAssertEqual(url?.absoluteString, "wss://192.168.1.9:7473/ws")
		XCTAssertEqual(url?.scheme, "wss")
		XCTAssertEqual(BridgeClient.bridgeURL(host: "::1", port: "7473")?.absoluteString, "wss://[::1]:7473/ws")
		XCTAssertNil(BridgeClient.bridgeURL(host: "192.168.1.9:7473", port: "7473"))
		XCTAssertNil(BridgeClient.bridgeURL(host: "10.0.0.1", port: "74a73"))
		XCTAssertNil(BridgeClient.bridgeURL(host: "", port: "7473"))
	}

	func testInvalidHostFailsFast() {
		let c = BridgeClient()
		c.host = "192.168.1.9:7473"
		c.port = "7473"
		c.token = "x"
		c.connect()
		XCTAssertEqual(c.state, .failed("Invalid host:port"))
	}

	func testHistoryRequestTimesOut() async throws {
		let c = BridgeClient()
		c.requestTimeout = 0.2
		c.openSession("s1")
		XCTAssertTrue(c.histInitialLoading)
		try await Task.sleep(nanoseconds: 500_000_000)
		XCTAssertFalse(c.histInitialLoading)
		XCTAssertFalse(c.histLoading)
		XCTAssertEqual(c.chatItems.last?.kind, .notice)
		XCTAssertEqual(c.chatItems.last?.text, "✗ History request timed out")
	}

	func testDisconnectFailsPendingRequests() async throws {
		let c = BridgeClient()
		send(c, ["type": "hello_ack"])
		var err: String?
		let exp = expectation(description: "disconnect fails pending")
		c.createSession(cwd: "/Users/x") { if case .failure(let e) = $0 { err = e.message; exp.fulfill() } }
		c.disconnect()
		await fulfillment(of: [exp], timeout: 2)
		XCTAssertEqual(err, "Disconnected")
	}

	// MARK: - Connection failure handling

	func testConnectFailureGivesUpAndShowsError() async throws {
		let c = BridgeClient()
		c.host = "127.0.0.1"; c.port = "1"; c.token = "x"
		c.connectTimeoutNanos = 200_000_000
		c.maxConnectFailures = 2
		c.connect()
		var failed: String?
		for _ in 0..<40 {
			if case .failed(let msg) = c.state { failed = msg; break }
			try await Task.sleep(nanoseconds: 100_000_000)
		}
		XCTAssertNotNil(failed, "should stop retrying and report failure, state=\(c.state)")
		c.disconnect()
	}

	// MARK: - Session list ordering

	func testSessionsSortedByNameAndStable() {
		func s(_ id: String, _ status: String) -> SessionInfo {
			SessionInfo(id: id, name: id, cwd: nil, model: nil, status: status)
		}
		let b = s("beta", "offline")
		let c = s("Charlie", "idle")
		let a = s("alpha", "running")
		let sorted = SessionInfo.sorted([b, c, a])
		XCTAssertEqual(sorted.map(\.id), ["alpha", "beta", "Charlie"])
		// Status changes must not reorder the list.
		let aIdle = s("alpha", "idle")
		XCTAssertEqual(SessionInfo.sorted([b, c, aIdle]).map(\.id), ["alpha", "beta", "Charlie"])
	}

	// MARK: - Bridge profiles

	func testAddAndRemoveBridgeProfile() {
		let saved = Keychain.loadBridges()
		defer { Keychain.saveBridges(saved) }
		let c = BridgeClient()
		let before = c.bridges.count
		let p = c.addBridge(name: "", host: "192.168.1.9", port: "7473", token: "t")
		XCTAssertEqual(c.bridges.count, before + 1)
		XCTAssertEqual(p.displayName, "192.168.1.9")
		c.removeBridge(p)
		XCTAssertEqual(c.bridges.count, before)
	}

	func testUpdateBridgeProfile() {
		let saved = Keychain.loadBridges()
		defer { Keychain.saveBridges(saved) }
		let c = BridgeClient()
		let p = c.addBridge(name: "old", host: "10.0.0.1", port: "7473", token: "t1")
		XCTAssertTrue(p.insecure, "insecure defaults to true")
		var edited = p
		edited.name = "new"; edited.host = "10.0.0.2"; edited.port = "8888"; edited.token = "t2"; edited.insecure = false
		c.updateBridge(edited)
		let updated = c.bridges.first(where: { $0.id == p.id })
		XCTAssertEqual(updated?.name, "new")
		XCTAssertEqual(updated?.host, "10.0.0.2")
		XCTAssertEqual(updated?.port, "8888")
		XCTAssertEqual(updated?.token, "t2")
		XCTAssertEqual(updated?.insecure, false)
		XCTAssertEqual(c.bridges.filter { $0.id == p.id }.count, 1, "update must not duplicate")
		c.removeBridge(edited)
	}

	func testBridgeProfileInsecureDefaultsTrueForLegacyJSON() throws {
		let legacy = #"{"id":"11111111-1111-1111-1111-111111111111","name":"old","host":"1.2.3.4","port":"7473","token":"t"}"#
		let p = try JSONDecoder().decode(BridgeProfile.self, from: Data(legacy.utf8))
		XCTAssertTrue(p.insecure, "missing insecure field must default to true")
		var off = p
		off.insecure = false
		let roundTrip = try JSONDecoder().decode(BridgeProfile.self, from: JSONEncoder().encode(off))
		XCTAssertFalse(roundTrip.insecure)
	}

	// MARK: - Queued (steer / follow-up) bubbles

	func testSteerShowsPendingBubbleUntilDelivered() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		c.steer("go left")
		XCTAssertEqual(c.chatItems.last?.pending, "steer")
		XCTAssertEqual(c.chatItems.last?.text, "go left")
		// pi delivers the real user message → placeholder replaced by real message.
		send(c, ["type": "event", "sessionID": "s1", "event": ["type": "message_end",
			"message": ["role": "user", "content": "go left"]]])
		XCTAssertEqual(c.chatItems.filter { !$0.pending.isEmpty }.count, 0)
		XCTAssertEqual(c.chatItems.filter { $0.kind == .user }.count, 1)
		XCTAssertEqual(c.chatItems.filter { $0.kind == .user }.first?.text, "go left")
	}

	func testFollowUpPendingSurvivesHistoryReplace() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		c.followUp("later")
		// Reconnect (hello_ack) refreshes history with a replace while the queued
		// follow-up is still pending.
		send(c, ["type": "hello_ack"])
		guard let reqId = c.pendingHistory.first(where: { $0.value.mode == "replace" })?.key else {
			XCTFail("no replace request"); return
		}
		send(c, ["type": "history", "sessionID": "s1", "reqId": reqId,
		          "entries": [userEntry("e1", "old")], "hasMore": false])
		XCTAssertEqual(c.chatItems.first?.text, "old")
		XCTAssertEqual(c.chatItems.last?.pending, "followup")
		XCTAssertEqual(c.chatItems.last?.text, "later")
	}

	func testStalePendingDroppedWhenHistoryAlreadyContainsMessage() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		c.steer("go left")
		// Reconnect while pi had already delivered the steer; the history page
		// contains the real user message → the stale pending bubble must not stay.
		send(c, ["type": "hello_ack"])
		replyHistory(c, session: "s1", entries: [userEntry("e1", "go left")])
		XCTAssertEqual(c.chatItems.filter { !$0.pending.isEmpty }.count, 0)
		XCTAssertEqual(c.chatItems.filter { $0.kind == .user }.map(\.text), ["go left"])
	}

	// MARK: - Optimistic send states + retry + reconnect resubscribe

	func testSendPromptShowsSendingThenReplacedByMessageEnd() {
		let c = BridgeClient()
		c.testTransport = { _, done in done(nil) }
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		c.sendPrompt("hello")
		XCTAssertEqual(c.chatItems.count, 1)
		XCTAssertEqual(c.chatItems.first?.kind, .user)
		XCTAssertEqual(c.chatItems.first?.text, "hello")
		XCTAssertEqual(c.chatItems.first?.sendState, "sending")
		XCTAssertEqual(c.chatItems.first?.localKind, "prompt")
		// pi confirms via message_end → local bubble replaced, no duplicate.
		send(c, ["type": "event", "sessionID": "s1", "event": [
			"type": "message_end", "message": ["role": "user", "content": "hello"]]])
		XCTAssertEqual(c.chatItems.filter { $0.kind == .user }.count, 1)
		XCTAssertEqual(c.chatItems.first?.localKind, "")
		XCTAssertEqual(c.chatItems.first?.sendState, "")
	}

	func testSendPromptOfflineMarksFailedAndRetryDoesNotDuplicate() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		c.sendPrompt("offline msg") // not connected → immediate failure
		XCTAssertEqual(c.chatItems.first?.sendState, "failed")
		let localId = c.chatItems.first!.id
		c.retryLocal(localId) // still offline → failed again, same single bubble
		XCTAssertEqual(c.chatItems.count, 1)
		XCTAssertEqual(c.chatItems.first?.sendState, "failed")
		// Reconnect: history already contains it (delivered before drop) → local dropped.
		send(c, ["type": "hello_ack"])
		replyHistory(c, session: "s1", entries: [userEntry("e1", "offline msg")])
		XCTAssertEqual(c.chatItems.filter { !$0.localKind.isEmpty }.count, 0)
		XCTAssertEqual(c.chatItems.filter { $0.kind == .user }.map(\.text), ["offline msg"])
	}

	func testHelloAckResubscribesOpenSessionAndRefetchesHistory() {
		let c = BridgeClient()
		c.openSession("s1")
		c.sentForTesting.removeAll()
		send(c, ["type": "hello_ack"])
		let open = c.sentForTesting.contains { ($0["type"] as? String) == "open_session"
			&& ($0["sessionID"] as? String) == "s1" }
		let hist = c.sentForTesting.contains { ($0["type"] as? String) == "get_history"
			&& ($0["sessionID"] as? String) == "s1" }
		XCTAssertTrue(open, "reconnect must re-subscribe the open session")
		XCTAssertTrue(hist, "reconnect must refetch history")
		XCTAssertEqual(c.state, .connected)
	}

	func testFailedLocalRemovedWhenMessageDeliveredLate() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		c.sendPrompt("late")
		XCTAssertEqual(c.chatItems.first?.sendState, "failed")
		send(c, ["type": "event", "sessionID": "s1", "event": [
			"type": "message_end", "message": ["role": "user", "content": "late"]]])
		XCTAssertEqual(c.chatItems.count, 1)
		XCTAssertEqual(c.chatItems.first?.sendState, "")
		XCTAssertEqual(c.chatItems.first?.text, "late")
	}

	func testQueuedSteerNotMarkedFailedByReconnect() {
		let c = BridgeClient()
		c.testTransport = { _, done in done(nil) } // WS write succeeds
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		c.steer("wait for tool")
		XCTAssertEqual(c.chatItems.last?.sendState, "sending")
		// Socket drops and reconnects while pi still has the steer queued; the
		// history page does not contain it yet → must stay queued, not failed.
		send(c, ["type": "hello_ack"])
		replyHistory(c, session: "s1", entries: [])
		XCTAssertEqual(c.chatItems.last?.pending, "steer")
		XCTAssertEqual(c.chatItems.last?.sendState, "sending")
		XCTAssertNotEqual(c.chatItems.last?.sendState, "failed")
	}

	func testSendErrorMarksLocalFailed() async {
		let c = BridgeClient()
		c.testTransport = { _, done in done(NSError(domain: "test", code: 1)) }
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		c.steer("lost write")
		// Completion hops to the main actor; let it run.
		try? await Task.sleep(nanoseconds: 50_000_000)
		XCTAssertEqual(c.chatItems.last?.sendState, "failed")
		XCTAssertEqual(c.chatItems.last?.pending, "steer")
	}

	func testPendingClearedWhenAgentSettlesAborted() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		c.steer("change plan")
		XCTAssertEqual(c.chatItems.last?.pending, "steer")
		// Aborted run settles without delivering the queued steer → stale bubble removed.
		send(c, ["type": "event", "sessionID": "s1", "event": ["type": "agent_settled", "aborted": true]])
		XCTAssertEqual(c.chatItems.filter { !$0.pending.isEmpty }.count, 0)
	}

	// MARK: - Tool / input / tree / ui prompt events

	func testToolExecutionStartShowsRunningThenEndUpdatesRow() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		send(c, ["type": "event", "sessionID": "s1", "event": [
			"type": "tool_execution_start", "toolName": "bash", "toolCallId": "call-1"]])
		XCTAssertEqual(c.chatItems.filter { $0.kind == .tool }.count, 1)
		XCTAssertEqual(c.chatItems.last?.toolName, "bash")
		XCTAssertEqual(c.chatItems.last?.toolRunning, true)
		send(c, ["type": "event", "sessionID": "s1", "event": [
			"type": "tool_execution_end", "toolName": "bash", "toolCallId": "call-1", "isError": true]])
		XCTAssertEqual(c.chatItems.filter { $0.kind == .tool }.count, 1, "end must update the running row, not append")
		XCTAssertEqual(c.chatItems.last?.toolRunning, false)
		XCTAssertEqual(c.chatItems.last?.toolError, true)
	}

	func testDesktopSteerInputShowsPendingThenMessageEndReplaces() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		send(c, ["type": "event", "sessionID": "s1", "event": [
			"type": "input", "text": "turn left", "streamingBehavior": "steer", "source": "interactive"]])
		XCTAssertEqual(c.chatItems.last?.pending, "steer")
		XCTAssertEqual(c.chatItems.last?.text, "turn left")
		send(c, ["type": "event", "sessionID": "s1", "event": [
			"type": "message_end", "message": ["role": "user", "content": "turn left"]]])
		XCTAssertEqual(c.chatItems.filter { !$0.pending.isEmpty }.count, 0)
		XCTAssertEqual(c.chatItems.filter { $0.kind == .user }.count, 1)
	}

	func testDesktopFollowUpInputShowsPending() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		send(c, ["type": "event", "sessionID": "s1", "event": [
			"type": "input", "text": "then test", "streamingBehavior": "followUp", "source": "interactive"]])
		XCTAssertEqual(c.chatItems.last?.pending, "followup")
	}

	func testSessionTreeRefreshesHistory() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [userEntry("e1", "before")])
		send(c, ["type": "event", "sessionID": "s1", "event": ["type": "session_tree", "newLeafId": "e9"]])
		replyHistory(c, session: "s1", entries: [userEntry("e2", "other branch")])
		XCTAssertEqual(c.chatItems.map(\.text), ["other branch"])
	}

	func testCompactNoticeAndUiPromptNotice() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		send(c, ["type": "event", "sessionID": "s1", "event": ["type": "session_before_compact", "reason": "manual"]])
		XCTAssertEqual(c.chatItems.last?.text, "Compacting…")
		send(c, ["type": "event", "sessionID": "s1", "event": ["type": "session_compact", "reason": "manual"]])
		XCTAssertFalse(c.chatItems.contains { $0.id == "compacting" })
		XCTAssertEqual(c.chatItems.last?.text, "✓ Compacted (manual)")
		send(c, ["type": "event", "sessionID": "s1", "event": ["type": "ui_prompt_start", "kind": "confirm", "title": "Allow bash?"]])
		XCTAssertTrue(c.chatItems.contains { $0.id == "ui-prompt" && $0.text.contains("Allow bash?") })
		send(c, ["type": "event", "sessionID": "s1", "event": ["type": "ui_prompt_end", "kind": "confirm"]])
		XCTAssertFalse(c.chatItems.contains { $0.id == "ui-prompt" })
	}

	// MARK: - MarkdownRenderer

	func testMarkdownRendererBoldCodeAndNewlines() {
		let attr = MarkdownRenderer.render("Hello **bold** and *italic* with `code`\nsecond line")
		XCTAssertEqual(String(attr.characters), "Hello bold and italic with code\nsecond line")
		var sawBold = false, sawItalic = false, sawCode = false
		for run in attr.runs {
			let intent = run.inlinePresentationIntent
			if intent?.contains(.stronglyEmphasized) == true { sawBold = true }
			if intent?.contains(.emphasized) == true { sawItalic = true }
			if intent?.contains(.code) == true {
				sawCode = true
				XCTAssertEqual(run.font, .system(.body, design: .monospaced))
			}
		}
		XCTAssertTrue(sawBold, "bold run should be marked stronglyEmphasized")
		XCTAssertTrue(sawItalic, "italic run should be marked emphasized")
		XCTAssertTrue(sawCode, "code run should be marked code")
	}

	func testMarkdownRendererLinkAndPlainFallback() {
		let link = MarkdownRenderer.render("see [docs](https://example.com)")
		XCTAssertEqual(String(link.characters), "see docs")
		var sawLink = false
		for run in link.runs where run.link != nil { sawLink = true }
		XCTAssertTrue(sawLink, "link attribute should be present")
		// Plain text without markdown passes through unchanged.
		let plain = MarkdownRenderer.render("just text, 2 < 3")
		XCTAssertEqual(String(plain.characters), "just text, 2 < 3")
	}

	func testMarkdownBlocksFromFoundationIntentTree() {
		let md = """
		# Title
		## Sub ##

		Intro **bold**

		- one
		- two
		  - nested

		1. first
		2. second

		```swift
		let x = 1
		```

		> quoted
		> - quoted item

		---
		last
		"""
		let blocks = MarkdownRenderer.parseBlocks(md)
		XCTAssertEqual(blocks.count, 9)
		if case .heading(let level, let content) = blocks[0] {
			XCTAssertEqual(level, 1)
			XCTAssertEqual(MarkdownRenderer.plainText(content), "Title")
		} else { XCTFail("expected h1") }
		if case .heading(let level, let content) = blocks[1] {
			XCTAssertEqual(level, 2)
			XCTAssertEqual(MarkdownRenderer.plainText(content), "Sub")
		} else { XCTFail("expected h2") }
		if case .paragraph(let content) = blocks[2] {
			XCTAssertEqual(MarkdownRenderer.plainText(content), "Intro bold")
			XCTAssertTrue(content.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
		} else { XCTFail("expected paragraph") }
		if case .list(let ordered, let items) = blocks[3] {
			XCTAssertFalse(ordered)
			XCTAssertEqual(items.count, 2)
			XCTAssertEqual(items[0].marker, "•")
			if case .paragraph(let c) = items[0].blocks.first {
				XCTAssertEqual(MarkdownRenderer.plainText(c), "one")
			} else { XCTFail("expected item paragraph") }
			XCTAssertEqual(items[1].blocks.count, 2, "second item has paragraph + nested list")
			if case .list(let nestedOrdered, let nested) = items[1].blocks[1] {
				XCTAssertFalse(nestedOrdered)
				XCTAssertEqual(nested.count, 1)
				XCTAssertEqual(nested[0].marker, "•")
			} else { XCTFail("expected nested list") }
		} else { XCTFail("expected list") }
		if case .list(let ordered, let items) = blocks[4] {
			XCTAssertTrue(ordered)
			XCTAssertEqual(items.map(\.marker), ["1.", "2."])
		} else { XCTFail("expected ordered list") }
		XCTAssertEqual(blocks[5], .code(language: "swift", text: "let x = 1"))
		if case .quote(let inner) = blocks[6] {
			XCTAssertEqual(inner.count, 2)
			if case .paragraph(let c) = inner[0] {
				XCTAssertEqual(MarkdownRenderer.plainText(c), "quoted")
			} else { XCTFail("expected quote paragraph") }
			if case .list(_, let items) = inner[1] {
				XCTAssertEqual(items.count, 1)
			} else { XCTFail("expected list inside quote") }
		} else { XCTFail("expected quote") }
		XCTAssertEqual(blocks[7], .divider)
		if case .paragraph(let content) = blocks[8] {
			XCTAssertEqual(MarkdownRenderer.plainText(content), "last")
		} else { XCTFail("expected trailing paragraph") }
	}

	func testMarkdownTablesTaskListsSetextAndFallbacks() {
		let md = """
		Title
		=====

		- [ ] todo
		- [x] done

		| Left | Center | Right |
		|:-----|:------:|------:|
		| **a** | b | `c` |

		~~strike~~ and [link](https://example.com)
		"""
		let blocks = MarkdownRenderer.parseBlocks(md)
		if case .heading(let level, let content) = blocks[0] {
			XCTAssertEqual(level, 1)
			XCTAssertEqual(MarkdownRenderer.plainText(content), "Title")
		} else { XCTFail("expected setext heading") }
		if case .list(let ordered, let items) = blocks[1] {
			XCTAssertFalse(ordered)
			XCTAssertEqual(items.map(\.marker), ["☐", "☑"])
			if case .paragraph(let c) = items[0].blocks.first {
				XCTAssertEqual(MarkdownRenderer.plainText(c), "todo")
			} else { XCTFail("expected task paragraph") }
		} else { XCTFail("expected task list") }
		if case .table(let columns, let rows) = blocks[2] {
			XCTAssertEqual(columns, [.left, .center, .right])
			XCTAssertEqual(rows.count, 2)
			XCTAssertTrue(rows[0].header)
			XCTAssertEqual(rows[0].cells.map(MarkdownRenderer.plainText), ["Left", "Center", "Right"])
			XCTAssertFalse(rows[1].header)
			XCTAssertEqual(rows[1].cells.map(MarkdownRenderer.plainText), ["a", "b", "c"])
		} else { XCTFail("expected table") }
		if case .paragraph(let content) = blocks[3] {
			let plain = MarkdownRenderer.plainText(content)
			XCTAssertEqual(plain, "strike and link")
			XCTAssertTrue(content.runs.contains { $0.link?.absoluteString == "https://example.com" })
			let styled = MarkdownRenderer.styledInline(content, codeFont: .system(.body, design: .monospaced))
			XCTAssertTrue(styled.runs.contains { $0.strikethroughStyle != nil })
		} else { XCTFail("expected inline paragraph") }
		// Cache returns the identical parsed structure.
		XCTAssertEqual(MarkdownRenderer.parseBlocks(md), blocks)
	}

	func testPiThemeLightDarkPaletteAndMarkdownInlineStyles() {
		func hex(_ color: UIColor, _ style: UIUserInterfaceStyle) -> Int {
			var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
			color.resolvedColor(with: UITraitCollection(userInterfaceStyle: style)).getRed(&r, green: &g, blue: &b, alpha: &a)
			return (Int(round(r * 255)) << 16) | (Int(round(g * 255)) << 8) | Int(round(b * 255))
		}
		let pairs: [(UIColor, Int, Int)] = [
			(PipeTheme.body, 0x3B3F41, 0xDEE0E1),
			(PipeTheme.muted, 0x677176, 0x9DA5A9),
			(PipeTheme.accent, 0x7459B4, 0xA798D7),
			(PipeTheme.link, 0x2F7899, 0x69ADD0),
			(PipeTheme.success, 0x337E58, 0x68B78D),
			(PipeTheme.error, 0xC8253D, 0xEA7F81),
			(PipeTheme.warning, 0x8F6802, 0xCD9A22),
			(PipeTheme.border, 0x9AA2A7, 0x768186),
			(PipeTheme.userBubble, 0xDFE7EC, 0x213B49),
			(PipeTheme.toolPending, 0xE4E5E6, 0x34383A),
			(PipeTheme.toolSuccess, 0xDEE9E1, 0x254131),
			(PipeTheme.toolError, 0xEEE2E1, 0x5B282A),
		]
		for (color, light, dark) in pairs {
			XCTAssertEqual(hex(color, .light), light)
			XCTAssertEqual(hex(color, .dark), dark)
		}
		XCTAssertEqual(PipeTheme.heading, PipeTheme.warning)
		XCTAssertEqual(PipeTheme.inlineCode, PipeTheme.accent)
		XCTAssertEqual(PipeTheme.codeBlock, PipeTheme.success)
		XCTAssertEqual(PipeTheme.quote, PipeTheme.muted)
		XCTAssertEqual(PipeTheme.listBullet, PipeTheme.accent)

		let attr = (try? AttributedString(markdown: "use `code` and [link](https://example.com)",
										 options: .init(interpretedSyntax: .full))) ?? AttributedString()
		let styled = MarkdownRenderer.styledInline(attr, codeFont: .system(.body, design: .monospaced))
		XCTAssertTrue(styled.runs.contains {
			$0.inlinePresentationIntent?.contains(.code) == true && $0.foregroundColor != nil
		}, "inline code runs should get the palette foreground color")
		XCTAssertTrue(styled.runs.contains {
			$0.link != nil && $0.foregroundColor != nil && $0.underlineStyle != nil
		}, "link runs should get the palette link color and underline")
	}

	func testInitialHistoryLoadingFlag() {
		let c = BridgeClient()
		c.openSession("s1")
		XCTAssertTrue(c.histInitialLoading, "opening a session should show initial history loading")
		replyHistory(c, session: "s1", entries: [])
		XCTAssertFalse(c.histInitialLoading)
	}

	func testEntryDetailLoadingForThinkingAndTool() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [
			["id": "a1", "type": "message", "message": [
				"role": "assistant",
				"content": [["type": "thinking", "truncated": true, "chars": 100]],
			]],
			["id": "t1", "type": "message", "message": [
				"role": "toolResult", "toolCallId": "c1", "toolName": "bash",
				"toolSummary": "ls", "isError": false,
			]],
		])
		guard let ai = c.chatItems.firstIndex(where: { $0.entryId == "a1" }),
			  let ti = c.chatItems.firstIndex(where: { $0.entryId == "t1" }) else {
			return XCTFail("expected assistant and tool rows")
		}
		c.requestEntry("a1", forDetails: true)
		XCTAssertTrue(c.chatItems[ai].detailLoading)
		send(c, ["type": "entry", "sessionID": "s1", "entryId": "a1", "entry": [
			"id": "a1", "type": "message", "message": [
				"role": "assistant",
				"content": [["type": "thinking", "thinking": "full thinking"]],
			],
		]])
		XCTAssertFalse(c.chatItems[ai].detailLoading)
		XCTAssertEqual(c.chatItems[ai].thinking, "full thinking")
		XCTAssertFalse(c.chatItems[ai].thinkingTruncated)

		c.requestEntry("t1", forDetails: true)
		XCTAssertTrue(c.chatItems[ti].detailLoading)
		send(c, ["type": "entry", "sessionID": "s1", "entryId": "t1", "entry": [
			"id": "t1", "type": "message", "message": [
				"role": "toolResult", "toolCallId": "c1", "toolName": "bash",
				"isError": false, "content": [["type": "text", "text": "output"]],
			],
		]])
		XCTAssertFalse(c.chatItems[ti].detailLoading)
		XCTAssertEqual(c.chatItems[ti].toolResult, "output")
		XCTAssertFalse(c.chatItems[ti].toolTruncated)

		// Missing entry also clears the loading state.
		c.requestEntry("t1", forDetails: true)
		XCTAssertTrue(c.chatItems[ti].detailLoading)
		send(c, ["type": "entry", "sessionID": "s1", "entryId": "t1", "entry": NSNull()])
		XCTAssertFalse(c.chatItems[ti].detailLoading)

		// Bridge error clears loading on the current session's rows.
		c.requestEntry("t1", forDetails: true)
		XCTAssertTrue(c.chatItems[ti].detailLoading)
		send(c, ["type": "error", "sessionID": "s1", "error": "session offline"])
		XCTAssertFalse(c.chatItems[ti].detailLoading)
	}

	func testReloadCommandAndNotice() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		c.reloadExtensions()
		XCTAssertTrue(c.sentForTesting.contains {
			($0["type"] as? String) == "reload" && ($0["sessionID"] as? String) == "s1"
		})
		send(c, ["type": "event", "sessionID": "s1", "event": ["type": "notice", "text": "✓ Extensions reloaded"]])
		XCTAssertTrue(c.chatItems.contains { $0.kind == .notice && $0.text == "✓ Extensions reloaded" })
	}

	// MARK: - Context usage

	func testUsageMessageUpdatesForCurrentSessionAndResets() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		XCTAssertTrue(c.sentForTesting.contains {
			($0["type"] as? String) == "get_usage" && ($0["sessionID"] as? String) == "s1"
		}, "opening a session should request usage")
		XCTAssertNil(c.usage)
		send(c, ["type": "usage", "sessionID": "s1",
		          "usage": ["tokens": 1234, "contextWindow": 100000, "percent": 1.23]])
		XCTAssertEqual(c.usage, UsageInfo(tokens: 1234, contextWindow: 100000, percent: 1.23))
		// Foreign session usage must be ignored.
		send(c, ["type": "usage", "sessionID": "s2",
		          "usage": ["tokens": 999, "contextWindow": 100000, "percent": 9.9]])
		XCTAssertEqual(c.usage?.tokens, 1234)
		// Opening another session resets usage.
		c.openSession("s2")
		XCTAssertNil(c.usage)
	}

	func testUsageUnknownAfterCompaction() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		send(c, ["type": "usage", "sessionID": "s1",
		          "usage": ["tokens": NSNull(), "contextWindow": 100000, "percent": NSNull()]])
		XCTAssertEqual(c.usage?.contextWindow, 100000)
		XCTAssertNil(c.usage?.tokens)
		XCTAssertNil(c.usage?.percent)
		// Estimated usage after iOS-triggered compaction.
		send(c, ["type": "usage", "sessionID": "s1",
		          "usage": ["tokens": 4200, "contextWindow": 100000, "percent": 4.2, "estimated": true]])
		XCTAssertEqual(c.usage?.tokens, 4200)
		XCTAssertEqual(c.usage?.estimated, true)
	}

	// MARK: - Images

	private static let tinyPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

	func testChatParserParsesUserImageStub() {
		let entry: [String: Any] = [
			"id": "e1", "type": "message",
			"message": ["role": "user", "content": [
				["type": "text", "text": "look"],
				["type": "image", "truncated": true, "mimeType": "image/jpeg", "bytes": 1234],
			]],
		]
		let item = ChatParser.fromEntry(entry)
		XCTAssertEqual(item?.entryId, "e1")
		XCTAssertEqual(item?.text, "look")
		XCTAssertEqual(item?.images.count, 1)
		XCTAssertEqual(item?.images.first?.id, "e1-0")
		XCTAssertEqual(item?.images.first?.mimeType, "image/jpeg")
		XCTAssertEqual(item?.images.first?.bytes, 1234)
		XCTAssertNil(item?.images.first?.image)
		XCTAssertEqual(item?.images.first?.loading, true)
	}

	func testHistoryImageStubAutoFetchesEntryAndDecodes() async {
		let c = BridgeClient()
		c.openSession("s1")
		let entry: [String: Any] = [
			"id": "e1", "type": "message",
			"message": ["role": "user", "content": [
				["type": "text", "text": "pic"],
				["type": "image", "truncated": true, "mimeType": "image/png", "bytes": 68],
			]],
		]
		replyHistory(c, session: "s1", entries: [entry])
		XCTAssertEqual(c.chatItems.first?.images.count, 1)
		XCTAssertFalse(c.sentForTesting.contains {
			($0["type"] as? String) == "get_entry" && ($0["entryId"] as? String) == "e1"
		}, "history must not eagerly fetch images for invisible rows")
		c.itemBecameVisible("e1")
		XCTAssertTrue(c.sentForTesting.contains {
			($0["type"] as? String) == "get_entry" && ($0["entryId"] as? String) == "e1"
		}, "visible image row should trigger get_entry")
		let raw: [String: Any] = [
			"id": "e1", "type": "message",
			"message": ["role": "user", "content": [
				["type": "text", "text": "pic"],
				["type": "image", "data": Self.tinyPNG, "mimeType": "image/png"],
			]],
		]
		send(c, ["type": "entry", "sessionID": "s1", "entryId": "e1", "entry": raw])
		var loaded = false
		for _ in 0..<60 {
			if c.chatItems.first?.images.first?.image != nil { loaded = true; break }
			try? await Task.sleep(nanoseconds: 20_000_000)
		}
		XCTAssertTrue(loaded, "image should decode after entry response")
		XCTAssertEqual(c.chatItems.first?.images.first?.loading, false)
		XCTAssertTrue(ImageStore.shared.hasDiskData(forKey: "e1-0"), "original bytes cached on disk")

		// Off screen → decoded bitmap released, memory cache keeps the thumb.
		c.itemBecameInvisible("e1")
		XCTAssertNil(c.chatItems.first?.images.first?.image, "invisible row must release bitmap")
		let fetchesBefore = c.sentForTesting.filter { ($0["type"] as? String) == "get_entry" }.count
		c.itemBecameVisible("e1")
		XCTAssertNotNil(c.chatItems.first?.images.first?.image, "re-visible row restores from memory cache")
		XCTAssertEqual(c.sentForTesting.filter { ($0["type"] as? String) == "get_entry" }.count, fetchesBefore,
					   "memory cache hit must not refetch")

		// Memory cache cleared (e.g. memory warning) → rebuild from disk cache.
		ImageStore.shared.clearMemory()
		c.itemBecameInvisible("e1")
		c.itemBecameVisible("e1")
		var restored = false
		for _ in 0..<60 {
			if c.chatItems.first?.images.first?.image != nil { restored = true; break }
			try? await Task.sleep(nanoseconds: 20_000_000)
		}
		XCTAssertTrue(restored, "disk cache should rebuild thumbnail")
		XCTAssertEqual(c.sentForTesting.filter { ($0["type"] as? String) == "get_entry" }.count, fetchesBefore,
					   "disk cache hit must not refetch")
	}

	func testSendImagePromptWireFormatAndConfirm() async {
		let c = BridgeClient()
		c.testTransport = { _, done in done(nil) }
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		let jpeg = Data(base64Encoded: Self.tinyPNG)!
		c.sendPrompt("look", images: [jpeg])
		XCTAssertEqual(c.chatItems.last?.images.count, 1)
		XCTAssertNotNil(c.chatItems.last?.images.first?.image)
		XCTAssertEqual(c.chatItems.last?.images.first?.local, true)
		XCTAssertEqual(c.chatItems.last?.uploadImages, [jpeg])
		guard let req = c.sentForTesting.last(where: { ($0["type"] as? String) == "prompt" }) else {
			XCTFail("prompt not sent"); return
		}
		let imgs = req["images"] as? [[String: Any]]
		XCTAssertEqual(imgs?.count, 1)
		XCTAssertEqual(imgs?.first?["mimeType"] as? String, "image/jpeg")
		XCTAssertEqual(imgs?.first?["data"] as? String, jpeg.base64EncodedString())
		// pi confirms with a sanitized image stub → local bubble confirmed in place,
		// local thumbnail kept, retry payload released.
		send(c, ["type": "event", "sessionID": "s1", "event": [
			"type": "message_end", "message": ["role": "user", "content": [
				["type": "text", "text": "look"],
				["type": "image", "truncated": true, "mimeType": "image/jpeg", "bytes": 68],
			]]]])
		XCTAssertEqual(c.chatItems.filter { $0.kind == .user }.count, 1)
		XCTAssertEqual(c.chatItems.first?.sendState, "")
		XCTAssertEqual(c.chatItems.first?.uploadImages.count, 0)
		XCTAssertNotNil(c.chatItems.first?.images.first?.image, "local thumbnail preserved")
	}

	func testRetryResendsImagePayload() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		let jpeg = Data(base64Encoded: Self.tinyPNG)!
		c.sendPrompt("", images: [jpeg]) // offline → failed
		XCTAssertEqual(c.chatItems.count, 1)
		XCTAssertEqual(c.chatItems.first?.sendState, "failed")
		XCTAssertEqual(c.chatItems.first?.uploadImages, [jpeg])
		let localId = c.chatItems.first!.id
		c.retryLocal(localId)
		XCTAssertEqual(c.chatItems.count, 1)
		let promptsWithImages = c.sentForTesting.filter {
			($0["type"] as? String) == "prompt" && ($0["images"] as? [[String: Any]])?.count == 1
		}
		XCTAssertEqual(promptsWithImages.count, 2, "retry must resend the image payload")
	}

	func testToolEntryPopulatesImages() async {
		let c = BridgeClient()
		c.openSession("s1")
		let toolEntry: [String: Any] = [
			"id": "t1", "type": "message",
			"message": ["role": "toolResult", "toolCallId": "call1", "toolName": "read",
			            "isError": false, "truncated": true],
		]
		replyHistory(c, session: "s1", entries: [toolEntry])
		XCTAssertEqual(c.chatItems.first?.kind, .tool)
		XCTAssertEqual(c.chatItems.first?.toolTruncated, true)
		c.itemBecameVisible("t1")
		c.requestEntry("t1")
		let raw: [String: Any] = [
			"id": "t1", "type": "message",
			"message": ["role": "toolResult", "toolCallId": "call1", "toolName": "read", "isError": false,
			            "content": [
			                ["type": "text", "text": "Read image file [image/png]"],
			                ["type": "image", "data": Self.tinyPNG, "mimeType": "image/png"],
			            ]],
		]
		send(c, ["type": "entry", "sessionID": "s1", "entryId": "t1", "entry": raw])
		var loaded = false
		for _ in 0..<60 {
			if c.chatItems.first?.images.first?.image != nil { loaded = true; break }
			try? await Task.sleep(nanoseconds: 20_000_000)
		}
		XCTAssertEqual(c.chatItems.first?.toolTruncated, false)
		XCTAssertEqual(c.chatItems.first?.toolResult, "Read image file [image/png]")
		XCTAssertTrue(loaded, "tool result image should decode")
	}

	func testLiveUserImageShowsPlaceholder() {
		let c = BridgeClient()
		c.openSession("s1")
		replyHistory(c, session: "s1", entries: [])
		send(c, ["type": "event", "sessionID": "s1", "event": [
			"type": "message_end", "message": ["role": "user", "content": [
				["type": "text", "text": "desktop pic"],
				["type": "image", "truncated": true, "mimeType": "image/jpeg", "bytes": 900],
			]]]])
		XCTAssertEqual(c.chatItems.last?.text, "desktop pic")
		XCTAssertEqual(c.chatItems.last?.images.count, 1)
		XCTAssertNil(c.chatItems.last?.images.first?.image)
	}

	// MARK: - ChatParser

	func testChatParserHistoryStubs() {
		let entry: [String: Any] = [
			"id": "e1", "type": "message",
			"message": ["role": "assistant", "content": [
				["type": "thinking", "truncated": true, "chars": 42],
				["type": "text", "text": "hello"],
			]],
		]
		let item = ChatParser.fromEntry(entry)
		XCTAssertEqual(item?.kind, .assistant)
		XCTAssertEqual(item?.text, "hello")
		XCTAssertEqual(item?.thinkingTruncated, true)
		XCTAssertEqual(item?.thinkingChars, 42)

		let toolEntry: [String: Any] = [
			"id": "e2", "type": "message",
			"message": ["role": "toolResult", "toolName": "bash", "isError": false, "truncated": true],
		]
		let tool = ChatParser.fromEntry(toolEntry)
		XCTAssertEqual(tool?.kind, .tool)
		XCTAssertEqual(tool?.toolTruncated, true)
		XCTAssertEqual(tool?.toolName, "bash")
	}

	func testChatParserMessageEnd() {
		let msg: [String: Any] = [
			"role": "assistant", "timestamp": 999,
			"content": [
				["type": "thinking", "thinking": "hmm"],
				["type": "text", "text": "done"],
			],
		]
		let item = ChatParser.fromMessageEnd(msg)
		XCTAssertEqual(item?.kind, .assistant)
		XCTAssertEqual(item?.text, "done")
		XCTAssertEqual(item?.thinking, "hmm")
		XCTAssertEqual(item?.streaming, false)
	}
}