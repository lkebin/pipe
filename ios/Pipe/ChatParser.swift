import Foundation
import UIKit

/// An inline image attached to a chat item. `image == nil` means the data has
/// not been fetched/decoded yet (remote stub) — placeholders render then.
struct ChatImage: Equatable, Identifiable {
	var id: String
	var mimeType: String = ""
	var bytes: Int = 0
	var image: UIImage?
	var loading: Bool = false
	var failed: Bool = false
	var local: Bool = false

	static func == (a: ChatImage, b: ChatImage) -> Bool {
		a.id == b.id && a.mimeType == b.mimeType && a.bytes == b.bytes
			&& a.image === b.image && a.loading == b.loading
			&& a.failed == b.failed && a.local == b.local
	}
}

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
	/// One-line argument preview (e.g. "~/Desktop/x.png" for read, command for bash).
	var toolSummary: String = ""
	var toolArgs: String = ""
	var toolResult: String = ""
	var toolError: Bool = false
	var toolTruncated: Bool = false
	/// True while an on-demand get_entry detail request (thinking / tool output)
	/// is in flight after the user expands a truncated row.
	var detailLoading: Bool = false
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
	/// Inline images attached to this message / tool result.
	var images: [ChatImage] = []
	/// Compressed JPEG payloads kept for retry while a locally-sent message is
	/// unconfirmed (cleared once delivered).
	var uploadImages: [Data] = []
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
			let imgs = parseImages(msg["content"], entryId: id, liveId: id)
			return ChatItem(id: id, kind: .user, text: contentText(msg["content"]),
							entryId: id, images: imgs)
		case "assistant":
			let text = contentText(msg["content"])
			let thinking = contentThinking(msg["content"])
			let stub = thinkingStub(msg["content"])
			let imgs = parseImages(msg["content"], entryId: id, liveId: id)
			if text.isEmpty && thinking.isEmpty && !stub.truncated && imgs.isEmpty { return nil }
			return ChatItem(id: id, kind: .assistant, text: text, thinking: thinking,
							thinkingTruncated: stub.truncated, thinkingChars: stub.chars, entryId: id,
							images: imgs)
		case "toolResult":
			return ChatItem(id: id, kind: .tool, entryId: id,
							toolName: msg["toolName"] as? String ?? "tool",
							toolSummary: msg["toolSummary"] as? String ?? "",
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
			let imgs = parseImages(message["content"], entryId: "", liveId: id)
			return ChatItem(id: "user-\(id)", kind: .user, text: contentText(message["content"]),
							images: imgs)
		case "assistant":
			let text = contentText(message["content"])
			let thinking = contentThinking(message["content"])
			let stub = thinkingStub(message["content"])
			let imgs = parseImages(message["content"], entryId: "", liveId: id)
			if text.isEmpty && thinking.isEmpty && !stub.truncated && imgs.isEmpty { return nil }
			return ChatItem(id: "asst-\(id)", kind: .assistant, text: text, thinking: thinking,
							thinkingTruncated: stub.truncated, thinkingChars: stub.chars, images: imgs)
		default:
			return nil
		}
	}

	/// Parse image stubs from a content blocks array (history / live events).
	/// Raw base64 data is never kept here — only metadata + cache lookup.
	static func parseImages(_ content: Any?, entryId: String, liveId: String) -> [ChatImage] {
		guard let blocks = content as? [[String: Any]] else { return [] }
		var out: [ChatImage] = []
		var ord = 0
		for b in blocks where b["type"] as? String == "image" {
			let key = entryId.isEmpty ? "live-\(liveId)-\(ord)" : "\(entryId)-\(ord)"
			let mime = b["mimeType"] as? String ?? "image/*"
			let bytes = b["bytes"] as? Int ?? 0
			var img = ChatImage(id: key, mimeType: mime, bytes: bytes)
			if let cached = ImageStore.shared.thumbnail(forKey: key) {
				img.image = cached
			} else if !entryId.isEmpty {
				img.loading = true
			}
			out.append(img)
			ord += 1
		}
		return out
	}

	/// Extract raw base64 image blocks (from an unsanitized get_entry response).
	static func rawImageBlocks(_ content: Any?) -> [(mimeType: String, data: String)] {
		guard let blocks = content as? [[String: Any]] else { return [] }
		var out: [(String, String)] = []
		for b in blocks where b["type"] as? String == "image" {
			if let data = b["data"] as? String, !data.isEmpty {
				out.append((b["mimeType"] as? String ?? "image/jpeg", data))
			}
		}
		return out
	}
}