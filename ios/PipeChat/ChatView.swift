import SwiftUI

struct ChatView: View {
	@EnvironmentObject private var client: BridgeClient
	let session: SessionInfo
	@State private var input = ""

	var body: some View {
		VStack(spacing: 0) {
			ScrollViewReader { proxy in
				ScrollView {
					LazyVStack(alignment: .leading, spacing: 10) {
						if client.histHasMore {
							HStack(spacing: 6) {
								Spacer()
								ProgressView().controlSize(.small)
								Text("Loading older…").font(.caption).foregroundStyle(.secondary)
								Spacer()
							}
							.onAppear { client.loadOlder() }
						}
						ForEach(client.chatItems) { item in
							bubble(item).id(item.id)
						}
					}
					.padding(12)
				}
				.onChange(of: client.scrollTrigger) { _, _ in
					if let last = client.chatItems.last { proxy.scrollTo(last.id, anchor: .bottom) }
				}
			}
			inputBar
		}
		.navigationTitle(session.displayName)
		.navigationBarTitleDisplayMode(.inline)
		.onAppear { client.openSession(session.id) }
		.onDisappear { client.closeSession() }
	}

	@ViewBuilder
	private func bubble(_ item: ChatItem) -> some View {
		switch item.kind {
		case .user:
			HStack {
				Spacer(minLength: 40)
				Text(item.text)
					.padding(10)
					.background(Color.accentColor.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))
			}
		case .assistant:
			VStack(alignment: .leading, spacing: 6) {
				if item.thinkingTruncated {
					Button {
						client.requestEntry(item.entryId)
					} label: {
						Label("Thinking (\(item.thinkingChars) chars)", systemImage: "brain")
							.font(.caption)
							.foregroundStyle(.secondary)
					}
					.buttonStyle(.plain)
				} else if !item.thinking.isEmpty {
					DisclosureGroup("Thinking") {
						Text(item.thinking).font(.caption).foregroundStyle(.secondary)
					}
					.font(.caption)
				}
				if !item.text.isEmpty {
					Text(item.text)
						.padding(10)
						.background(Color.gray.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
				}
			}
			.frame(maxWidth: .infinity, alignment: .leading)
		case .tool:
			if item.toolTruncated {
				Button {
					if !item.entryId.isEmpty { client.requestEntry(item.entryId) }
				} label: {
					Label(item.toolName, systemImage: item.toolError ? "xmark.circle" : "wrench.and.screwdriver")
						.font(.caption)
						.foregroundStyle(item.toolError ? .red : .primary)
				}
				.buttonStyle(.plain)
				.padding(8)
				.background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
			} else {
				DisclosureGroup {
					Text(item.toolResult.isEmpty ? "(no output)" : item.toolResult)
						.font(.caption.monospaced())
						.foregroundStyle(item.toolError ? .red : .secondary)
				} label: {
					Label(item.toolName, systemImage: item.toolError ? "xmark.circle" : "wrench.and.screwdriver")
						.font(.caption)
						.foregroundStyle(item.toolError ? .red : .primary)
				}
				.padding(8)
				.background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
			}
		}
	}

	private var inputBar: some View {
		HStack(spacing: 8) {
			TextField("Message…", text: $input, axis: .vertical)
				.textFieldStyle(.roundedBorder)
				.lineLimit(1...4)
				.accessibilityIdentifier("chatInput")
			if client.isRunning {
				Button { client.abort() } label: { Image(systemName: "stop.circle") }
				Button { client.steer(input); input = "" } label: { Image(systemName: "arrow.turn.down.right") }
			} else {
				Button {
					client.sendPrompt(input); input = ""
				} label: { Image(systemName: "arrow.up.circle.fill") }
				.disabled(input.isEmpty)
				.accessibilityIdentifier("sendButton")
			}
		}
		.padding(10)
		.background(.bar)
	}
}