import SwiftUI

/// One transcript row. Conforms to Equatable (by item content + expansion
/// state) so SwiftUI can skip re-evaluating unchanged rows during streaming —
/// without this, every text delta re-rendered the whole 100+ row transcript.
struct ChatRow: View, Equatable {
	@EnvironmentObject private var client: BridgeClient
	let item: ChatItem
	let isExpanded: Bool
	let onToggle: (ChatItem, Bool) -> Void
	let onOpenImage: (ChatImage) -> Void

	static func == (l: ChatRow, r: ChatRow) -> Bool {
		l.item == r.item && l.isExpanded == r.isExpanded
	}

	@ViewBuilder
	var body: some View {
		switch item.kind {
		case .user:
			// Status sits to the LEFT of the bubble (bottom-aligned), so it
			// never changes the bubble's height / scroll position when it clears
			// after delivery.
			HStack(alignment: .bottom, spacing: 6) {
				Spacer(minLength: 32)
				userStatus(item)
				VStack(alignment: .trailing, spacing: 4) {
					ForEach(item.images) { img in
						imageView(img, maxWidth: 240, alignment: .trailing)
							.opacity(item.pending.isEmpty ? 1 : 0.8)
					}
					if !item.text.isEmpty {
						Text(item.text)
							.padding(10)
							.background(Color.accentColor.opacity(item.pending.isEmpty ? 0.2 : 0.12), in: RoundedRectangle(cornerRadius: 12))
							.opacity(item.pending.isEmpty ? 1 : 0.75)
					}
				}
			}
		case .assistant:
			VStack(alignment: .leading, spacing: 6) {
				if item.thinkingTruncated || !item.thinking.isEmpty {
					thinkingRow(item)
				}
				if !item.images.isEmpty || !item.text.isEmpty {
					VStack(alignment: .leading, spacing: 4) {
						ForEach(item.images) { img in
							imageView(img)
						}
						if !item.text.isEmpty {
							// Assistant output renders directly on the page (no bubble):
							// gives markdown/tables the full width and feels less cramped.
							MarkdownView(source: item.text)
						}
					}
				}
			}
			.frame(maxWidth: .infinity, alignment: .leading)
		case .tool:
			toolRow(item)
		case .notice:
			HStack {
				Spacer()
				Text(item.text)
					.font(.caption)
					.foregroundStyle(item.text.hasPrefix("✗") ? .red : .secondary)
					.multilineTextAlignment(.center)
				Spacer()
			}
		}
	}

	/// Compact, iMessage-like delivery indicator to the left of a user bubble:
	/// spinner while sending, kind icon while queued, red retry button on failure.
	@ViewBuilder
	private func userStatus(_ item: ChatItem) -> some View {
		if item.sendState == "failed" {
			Button { client.retryLocal(item.id) } label: {
				Image(systemName: "exclamationmark.circle.fill")
					.font(.system(size: 19))
					.foregroundStyle(.red)
					.frame(width: 24, height: 24)
					.contentShape(Rectangle())
			}
			.buttonStyle(.plain)
			.accessibilityLabel(failedLabel(item))
			.accessibilityHint("Tap to retry")
			.accessibilityIdentifier("retryButton")
		} else if !item.pending.isEmpty {
			Image(systemName: item.pending == "steer" ? "arrow.turn.down.right" : "text.append")
				.font(.system(size: 12, weight: .semibold))
				.foregroundStyle(.secondary)
				.accessibilityLabel(item.pending == "steer" ? "Steer queued" : "Follow up queued")
		} else if item.sendState == "sending" {
			ProgressView()
				.controlSize(.mini)
				.accessibilityLabel("Sending")
		}
	}

	/// `maxWidth == nil` lets the image use the full available container width
	/// (tool rows / assistant), capped by `maxHeight` while preserving aspect.
	@ViewBuilder
	private func imageView(_ img: ChatImage, maxWidth: CGFloat? = nil, maxHeight: CGFloat = 280,
						   alignment: HorizontalAlignment = .leading) -> some View {
		if let ui = img.image {
			// Clip/corner BEFORE the expanding frame: the fitted image's own bounds
			// get the rounded corners on all four sides; the outer frame only
			// handles left/right alignment inside the row.
			Image(uiImage: ui)
				.resizable()
				.scaledToFit()
				.clipShape(RoundedRectangle(cornerRadius: 12))
				.contentShape(RoundedRectangle(cornerRadius: 12))
				.onTapGesture { onOpenImage(img) }
				.accessibilityLabel("Image attachment")
				.accessibilityIdentifier("chatImage")
				.frame(maxWidth: maxWidth ?? .infinity, maxHeight: maxHeight,
					   alignment: Alignment(horizontal: alignment, vertical: .center))
		} else if img.failed {
			ZStack {
				RoundedRectangle(cornerRadius: 12).fill(Color.gray.opacity(0.15))
				Image(systemName: "photo.badge.exclamationmark")
					.font(.title3)
					.foregroundStyle(.secondary)
			}
			.frame(width: min(maxWidth ?? 180, 180), height: 120)
			.accessibilityLabel("Image unavailable")
		} else {
			ZStack {
				RoundedRectangle(cornerRadius: 12).fill(Color.gray.opacity(0.15))
				ProgressView().controlSize(.small)
			}
			.frame(width: min(maxWidth ?? 180, 180), height: 120)
			.accessibilityLabel("Loading image")
			.accessibilityIdentifier("chatImageLoading")
		}
	}

	private func failedLabel(_ item: ChatItem) -> String {
		switch item.pending {
		case "steer": return "Steer not delivered"
		case "followup": return "Follow up not delivered"
		default: return "Not delivered"
		}
	}

	private func thinkingRow(_ item: ChatItem) -> some View {
		// A truncated row from a live event has no entryId yet (it only exists
		// once the settled history replace lands), so it cannot be expanded —
		// show it as a static row instead of a dead chevron.
		let canExpand = !item.thinkingTruncated || !item.entryId.isEmpty
		let isOpen = canExpand && isExpanded
		return VStack(alignment: .leading, spacing: 4) {
			let label = HStack(spacing: 4) {
				Image(systemName: "brain")
				Text(item.thinkingTruncated ? "Thinking (\(item.thinkingChars) chars)" : "Thinking")
				if canExpand {
					Image(systemName: "chevron.right")
						.rotationEffect(.degrees(isOpen ? 90 : 0))
				}
			}
			.font(.caption)
			.foregroundStyle(.secondary)
			.contentShape(Rectangle())
			if canExpand {
				Button { onToggle(item, item.thinkingTruncated) } label: { label }
					.buttonStyle(.plain)
			} else {
				label
			}
			if isOpen {
				if item.thinkingTruncated && item.detailLoading {
					HStack(spacing: 6) {
						ProgressView().controlSize(.mini)
						Text("Loading thinking…")
							.font(.caption)
							.foregroundStyle(.secondary)
					}
					.accessibilityIdentifier("thinkingLoading")
				} else if !item.thinkingTruncated && !item.thinking.isEmpty {
					Text(item.thinking)
						.font(.caption)
						.foregroundStyle(.secondary)
				}
			}
		}
	}

	private func toolRow(_ item: ChatItem) -> some View {
		let canExpand = !item.toolTruncated || !item.entryId.isEmpty
		let isOpen = canExpand && isExpanded
		return VStack(alignment: .leading, spacing: 4) {
			let label = HStack(spacing: 6) {
				if item.toolRunning {
					ProgressView().controlSize(.mini)
				} else {
					Image(systemName: item.toolError ? "xmark.circle" : "wrench.and.screwdriver")
				}
				Text(item.toolSummary.isEmpty ? item.toolName : "\(item.toolName) \(item.toolSummary)")
					.lineLimit(1)
					.truncationMode(.middle)
				Spacer(minLength: 0)
				if canExpand {
					Image(systemName: "chevron.right")
						.rotationEffect(.degrees(isOpen ? 90 : 0))
				}
			}
			.font(.caption)
			.foregroundStyle(item.toolRunning ? Color.secondary : (item.toolError ? Color.red : Color.primary))
			.contentShape(Rectangle())
			if canExpand {
				Button { onToggle(item, item.toolTruncated) } label: { label }
					.buttonStyle(.plain)
			} else {
				label
			}
			if isOpen {
				if item.toolTruncated && item.detailLoading {
					HStack(spacing: 6) {
						ProgressView().controlSize(.mini)
						Text("Loading output…")
							.font(.caption)
							.foregroundStyle(.secondary)
					}
					.accessibilityIdentifier("toolLoading")
				} else if !item.toolTruncated {
					if !item.toolResult.isEmpty || item.images.isEmpty {
						Text(item.toolResult.isEmpty ? "(no output)" : item.toolResult)
							.font(.caption.monospaced())
							.foregroundStyle(item.toolError ? .red : .secondary)
					}
					ForEach(item.images) { img in
						imageView(img)
					}
				}
			}
		}
		.padding(8)
		.background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
	}

}
