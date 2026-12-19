import Foundation

/// A rendered chat item (user / assistant / tool).
struct ChatItem: Identifiable, Equatable {
	enum Kind: Equatable { case user, assistant, tool, notice }
	let id: String
	var kind: Kind
	var text: String = ""
	var thinking: String = ""
	var thinkingTruncated: Bool = false
	var thinkingChars: Int = 0
	var entryId: String = ""
	var toolName: String = ""
	var toolArgs: String = ""
	var toolResult: String = ""
	var toolError: Bool = false
	var toolTruncated: Bool = false
	/// Non-empty for a tool row shown while the tool is still executing.
	var toolCallId: String = ""
	var toolRunning: Bool = false
	var streaming: Bool = false
	/// Non-empty for a locally-shown queued message waiting for pi to consume it
	/// ("steer" / "followup").
	var pending: String = ""
	/// Locally-originated optimistic bubble: "prompt" / "steer" / "followup"
	/// (empty once the canonical transcript message has replaced it).
	var localKind: String = ""
	/// Delivery state of a local bubble: "sending" / "failed" / "" (delivered).
	var sendState: String = ""
}

/// Parses pi history entries and session events into ChatItems.
enum ChatParser {
	/// Extract text from a message `content` (string or block array).
	static func contentText(_ content: Any?) -> String {
		if let s = content as? String { return s }
		if let blocks = content as? [[String: Any]] {
			return blocks.compactMap { b -> String? in
				if b["type"] as? String == "text" { return b["text"] as? String }
				return nil
			}.joined(separator: "\n")
		}
		return ""
	}

	static func contentThinking(_ content: Any?) -> String {
		if let blocks = content as? [[String: Any]] {
			return blocks.compactMap { b -> String? in
				if b["type"] as? String == "thinking" { return b["thinking"] as? String }
				return nil
			}.joined(separator: "\n")
		}
		return ""
	}

	/// Truncated thinking stub from history ({type:"thinking", truncated:true, chars:N}).
	static func thinkingStub(_ content: Any?) -> (truncated: Bool, chars: Int) {
		if let blocks = content as? [[String: Any]] {
			for b in blocks where b["type"] as? String == "thinking" && (b["truncated"] as? Bool == true) {
				return (true, b["chars"] as? Int ?? 0)
			}
		}
		return (false, 0)
	}

	/// Parse a history entry ({type:"message", message:{role,content}}).
	static func fromEntry(_ entry: [String: Any]) -> ChatItem? {
		guard entry["type"] as? String == "message",
			  let msg = entry["message"] as? [String: Any],
			  let role = msg["role"] as? String else { return nil }
		let id = entry["id"] as? String ?? UUID().uuidString
		switch role {
		case "user":
			return ChatItem(id: id, kind: .user, text: contentText(msg["content"]))
		case "assistant":
			let text = contentText(msg["content"])
			let thinking = contentThinking(msg["content"])
			let stub = thinkingStub(msg["content"])
			if text.isEmpty && thinking.isEmpty && !stub.truncated { return nil }
			return ChatItem(id: id, kind: .assistant, text: text, thinking: thinking,
							thinkingTruncated: stub.truncated, thinkingChars: stub.chars, entryId: id)
		case "toolResult":
			return ChatItem(id: id, kind: .tool, entryId: id,
							toolName: msg["toolName"] as? String ?? "tool",
							toolError: msg["isError"] as? Bool ?? false,
							toolTruncated: true,
							toolCallId: msg["toolCallId"] as? String ?? "")
		default:
			return nil // system / custom skipped
		}
	}

	/// Parse a finalized assistant message_end event.
	static func fromMessageEnd(_ message: [String: Any]) -> ChatItem? {
		guard let role = message["role"] as? String else { return nil }
		let id = (message["timestamp"] as? Int).map(String.init) ?? UUID().uuidString
		switch role {
		case "user":
			return ChatItem(id: "user-\(id)", kind: .user, text: contentText(message["content"]))
		case "assistant":
			let text = contentText(message["content"])
			let thinking = contentThinking(message["content"])
			let stub = thinkingStub(message["content"])
			if text.isEmpty && thinking.isEmpty && !stub.truncated { return nil }
			return ChatItem(id: "asst-\(id)", kind: .assistant, text: text, thinking: thinking,
							thinkingTruncated: stub.truncated, thinkingChars: stub.chars)
		default:
			return nil
		}
	}
}