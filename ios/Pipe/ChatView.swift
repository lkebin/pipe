import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct ChatView: View {
	@EnvironmentObject private var client: BridgeClient
	let session: SessionInfo

	/// The route captures a SessionInfo snapshot; prefer the live list entry so
	/// renames (/name → meta → sessions broadcast) show up in the title at once.
	private var liveSession: SessionInfo {
		client.sessions.first(where: { $0.id == session.id }) ?? session
	}
	@State private var input = ""
	@State private var showOfflineOverlay = false
	@State private var offlineTask: Task<Void, Never>?
	@State private var expanded: Set<String> = []
	@State private var prependAnchor: String?
	@State private var showSendMenu = false
	@State private var pickedItems: [PhotosPickerItem] = []
	@State private var pendingImages: [PendingImage] = []
	@State private var showPhotosPicker = false
	@State private var showFileImporter = false
	@State private var showScrollToBottom = false
	@State private var visibleIDs: Set<String> = []
	@State private var viewportHeight: CGFloat = 800

	private static let bottomAnchorID = "chat-bottom-anchor"

	private struct ItemFrameKey: PreferenceKey {
		static var defaultValue: [String: CGRect] = [:]
		static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
			value.merge(nextValue()) { _, new in new }
		}
	}

	private struct ViewportHeightKey: PreferenceKey {
		static var defaultValue: CGFloat = 0
		static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
	}

	private struct PendingImage: Identifiable {
		let id = UUID()
		let thumb: UIImage
		let data: Data
	}

	private struct TopOffsetKey: PreferenceKey {
		static var defaultValue: CGFloat = 0
		static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
	}

	private func requestOlder() {
		guard let anchor = client.chatItems.first?.id else { return }
		if client.loadOlder() { prependAnchor = anchor }
	}

	/// Load/release decoded image bitmaps based on which rows are near the viewport.
	private func updateVisibleItems(_ frames: [String: CGRect]) {
		let buffer: CGFloat = 250
		let top = -buffer
		let bottom = viewportHeight + buffer
		var nowVisible: Set<String> = []
		for (id, rect) in frames where rect.maxY > top && rect.minY < bottom {
			nowVisible.insert(id)
		}
		// Only act when the set changes — avoid churn during small scrolls.
		guard nowVisible != visibleIDs else { return }
		let appeared = nowVisible.subtracting(visibleIDs)
		let disappeared = visibleIDs.subtracting(nowVisible)
		visibleIDs = nowVisible
		for id in disappeared { client.itemBecameInvisible(id) }
		for id in appeared { client.itemBecameVisible(id) }
	}

	var body: some View {
		// Scroll content fills the screen; the input bar floats over it (iMessage
		// style). safeAreaInset keeps content clear of the bar automatically —
		// including when the field grows to multiple lines.
		ZStack {
			ScrollViewReader { proxy in
				ScrollView {
					// Non-lazy VStack keeps scrollTo / prepend anchoring reliable;
					// image bitmap loading is driven by per-row frame visibility.
					VStack(alignment: .leading, spacing: 10) {
						if client.histLoading {
							HStack(spacing: 6) {
								Spacer()
								ProgressView().controlSize(.small)
								Text("Loading older…").font(.caption).foregroundStyle(.secondary)
								Spacer()
							}
						} else if client.histHasMore {
							Button { requestOlder() } label: {
								HStack(spacing: 4) {
									Image(systemName: "chevron.up")
									Text("Load earlier messages")
								}
								.font(.caption)
								.foregroundStyle(.secondary)
								.frame(maxWidth: .infinity)
								.padding(.vertical, 6)
								.contentShape(Rectangle())
							}
							.buttonStyle(.plain)
							.accessibilityIdentifier("loadEarlierButton")
						}
						ForEach(client.chatItems) { item in
							bubble(item)
								.id(item.id)
								.background(
									GeometryReader { geo in
										Color.clear.preference(
											key: ItemFrameKey.self,
											value: [item.id: geo.frame(in: .named("chat"))]
										)
									}
								)
						}
						Color.clear.frame(height: 1).id(Self.bottomAnchorID)
					}
					.onPreferenceChange(ItemFrameKey.self) { frames in
						updateVisibleItems(frames)
					}
					.padding(12)
					.blur(radius: showOfflineOverlay ? 2.5 : 0)
					.background(
						GeometryReader { geo in
							Color.clear.preference(key: TopOffsetKey.self, value: geo.frame(in: .named("chat")).minY)
						}
					)
				}
				.coordinateSpace(name: "chat")
				.scrollDismissesKeyboard(.immediately)
				// Layout anchored to the bottom: initial position is the latest message
				// and content growth (streaming) stays pinned at the bottom.
				.defaultScrollAnchor(.bottom)
				.onPreferenceChange(TopOffsetKey.self) { minY in
					// Fallback for iOS 17: near the top of the transcript → fetch older.
					if minY > -400 { requestOlder() }
				}
				.background(
					GeometryReader { geo in
						Color.clear.preference(key: ViewportHeightKey.self, value: geo.size.height)
					}
				)
				.onPreferenceChange(ViewportHeightKey.self) { h in
					if h > 0 { viewportHeight = h }
				}
				.modifier(NearTopLoader { requestOlder() })
				.modifier(ScrollEdgeReporter { atBottom in
					if showScrollToBottom == atBottom {
						withAnimation(.easeInOut(duration: 0.15)) { showScrollToBottom = !atBottom }
					}
				})
				.overlay(alignment: .bottomTrailing) {
					if showScrollToBottom && !client.chatItems.isEmpty {
						Button {
							withAnimation(.easeOut(duration: 0.2)) {
								proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
							}
						} label: {
							Image(systemName: "arrow.down")
								.font(.system(size: 16, weight: .semibold))
								.foregroundStyle(.primary)
								.frame(width: 44, height: 44)
								.contentShape(Circle())
						}
						.buttonStyle(.plain)
						.liquidGlass(in: .circle)
						.padding(.trailing, 16)
						.padding(.bottom, 12)
						.accessibilityLabel("Scroll to bottom")
						.accessibilityIdentifier("scrollToBottomButton")
						.transition(.opacity)
					}
				}
				.onChange(of: client.chatItems.count) { old, new in
					// Keep the reading position when older messages are prepended.
					guard new > old, let anchor = prependAnchor else { return }
					prependAnchor = nil
					if client.chatItems.contains(where: { $0.id == anchor }) {
						proxy.scrollTo(anchor, anchor: .top)
					}
				}
			}
			if showOfflineOverlay {
				offlineOverlay
					.frame(maxWidth: .infinity, maxHeight: .infinity)
					.transition(.opacity)
			}
		}
		.safeAreaInset(edge: .bottom, spacing: 0) { inputBar }
		.navigationTitle("")
		.navigationBarTitleDisplayMode(.inline)
		.toolbar {
			ToolbarItem(placement: .principal) {
				VStack(spacing: 1) {
					Text(liveSession.title).font(.headline).lineLimit(1)
					if let sub = liveSession.subtitle {
						Text(sub).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
					}
				}
			}
		}
		.onAppear {
			client.openSession(session.id)
			refreshOfflineOverlay(for: client.state)
		}
		.onChange(of: client.state) { _, state in
			refreshOfflineOverlay(for: state)
		}
		.onDisappear {
			client.closeSession()
			offlineTask?.cancel(); offlineTask = nil
			showOfflineOverlay = false
		}
	}

	/// Show the frosted reconnect overlay only if we stay offline past a short
	/// grace period, so a quick blip doesn't flash the whole chat.
	private func refreshOfflineOverlay(for state: BridgeClient.State) {
		offlineTask?.cancel(); offlineTask = nil
		if state == .connected {
			if showOfflineOverlay {
				withAnimation(.easeOut(duration: 0.2)) { showOfflineOverlay = false }
			}
			return
		}
		offlineTask = Task { @MainActor in
			try? await Task.sleep(nanoseconds: 600_000_000)
			guard !Task.isCancelled, client.state != .connected else { return }
			if !showOfflineOverlay {
				withAnimation(.easeInOut(duration: 0.2)) { showOfflineOverlay = true }
			}
		}
	}

	/// Frosted-glass layer over the transcript while the bridge is unreachable.
	@ViewBuilder
	private var offlineOverlay: some View {
		ZStack {
			Rectangle()
				.fill(.ultraThinMaterial)
				.contentShape(Rectangle())
			VStack(spacing: 10) {
				if case .failed(let msg) = client.state {
					Image(systemName: "wifi.slash")
						.font(.system(size: 30))
						.foregroundStyle(.secondary)
					Text("Connection lost")
						.font(.headline)
						.lineLimit(1)
					Text(msg)
						.font(.caption)
						.foregroundStyle(.secondary)
						.multilineTextAlignment(.center)
					Button {
						client.reconnectIfNeeded()
					} label: {
						Text("Retry")
							.font(.body.weight(.semibold))
							.fixedSize()
							.padding(.horizontal, 12)
							.padding(.vertical, 2)
					}
					.buttonStyle(.borderedProminent)
					.accessibilityIdentifier("offlineRetry")
					.padding(.top, 4)
				} else {
					ProgressView()
					Text("Reconnecting…")
						.font(.headline)
						.lineLimit(1)
					Text("\(client.host):\(client.port)")
						.font(.caption)
						.foregroundStyle(.secondary)
				}
			}
			.padding(.horizontal, 32)
			.multilineTextAlignment(.center)
		}
		.accessibilityIdentifier("offlineOverlay")
	}

	@ViewBuilder
	private func bubble(_ item: ChatItem) -> some View {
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
							Text(MarkdownRenderer.render(item.text))
								.padding(10)
								.background(Color.gray.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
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
			Image(uiImage: ui)
				.resizable()
				.scaledToFit()
				.frame(maxWidth: maxWidth ?? .infinity, maxHeight: maxHeight,
					   alignment: Alignment(horizontal: alignment, vertical: .center))
				.clipShape(RoundedRectangle(cornerRadius: 12))
				.contentShape(Rectangle())
				.onTapGesture { openImagePreview(img) }
				.accessibilityLabel("Image attachment")
				.accessibilityIdentifier("chatImage")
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

	private func openImagePreview(_ img: ChatImage) {
		guard let ui = img.image else { return }
		let original = ImageStore.shared.diskData(forKey: img.id)
		let useOriginal = original != nil && (img.mimeType.contains("jpeg") || img.mimeType.contains("jpg") || img.mimeType.contains("png"))
		let data = useOriginal ? original! : ui.jpegData(compressionQuality: 0.92)
		guard let data else { return }
		let ext = useOriginal && img.mimeType.contains("png") ? "png" : "jpg"
		let safe = img.id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
		let url = FileManager.default.temporaryDirectory.appendingPathComponent("pipe-preview-\(safe).\(ext)")
		do {
			try data.write(to: url, options: .atomic)
			// No SwiftUI state changes here: presenting over the chat keeps the
			// transcript and scroll offset completely untouched.
			// Clean the temp file once the preview is dismissed so app tmp does
			// not accumulate preview JPEGs.
			QuickLook.present(url: url) {
				try? FileManager.default.removeItem(at: url)
			}
		} catch {
			// Fallback: no preview
		}
	}

	private func failedLabel(_ item: ChatItem) -> String {
		switch item.pending {
		case "steer": return "Steer not delivered"
		case "followup": return "Follow up not delivered"
		default: return "Not delivered"
		}
	}

	private func toggleRow(_ item: ChatItem, needsLoad: Bool) {
		if needsLoad {
			if !item.entryId.isEmpty { client.requestEntry(item.entryId) }
			expanded.insert(item.id)
		} else if expanded.contains(item.id) {
			expanded.remove(item.id)
		} else {
			expanded.insert(item.id)
		}
	}

	private func thinkingRow(_ item: ChatItem) -> some View {
		// A truncated row from a live event has no entryId yet (it only exists
		// once the settled history replace lands), so it cannot be expanded —
		// show it as a static row instead of a dead chevron.
		let canExpand = !item.thinkingTruncated || !item.entryId.isEmpty
		let isOpen = canExpand && expanded.contains(item.id)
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
				Button { toggleRow(item, needsLoad: item.thinkingTruncated) } label: { label }
					.buttonStyle(.plain)
			} else {
				label
			}
			if isOpen && !item.thinkingTruncated && !item.thinking.isEmpty {
				Text(item.thinking)
					.font(.caption)
					.foregroundStyle(.secondary)
			}
		}
	}

	private func toolRow(_ item: ChatItem) -> some View {
		let canExpand = !item.toolTruncated || !item.entryId.isEmpty
		let isOpen = canExpand && expanded.contains(item.id)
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
				Button { toggleRow(item, needsLoad: item.toolTruncated) } label: { label }
					.buttonStyle(.plain)
			} else {
				label
			}
			if isOpen && !item.toolTruncated {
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
		.padding(8)
		.background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
	}

	private static let commands: [(cmd: String, hint: String)] = [
		("/compact", "Summarize context"),
		("/name", "Rename session"),
		("/abort", "Stop current run"),
		("/steer", "Redirect current run"),
	]

	private var filteredCommands: [(cmd: String, hint: String)] {
		let q = input.lowercased()
		return Self.commands.filter { q == "/" || $0.cmd.hasPrefix(q) }
	}

	/// `ChatInputView` clears marked text in place, so a plain binding reset is
	/// enough — focus and the keyboard stay put.
	private func clearInput() {
		input = ""
	}

	private func clearComposer() {
		clearInput()
		pendingImages = []
	}

	private func submit() {
		let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
		if pendingImages.isEmpty && text.hasPrefix("/") {
			guard !text.isEmpty else { return }
			let parts = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
			let cmd = String(parts[0]).lowercased()
			let rest = parts.count > 1 ? String(parts[1]) : ""
			switch cmd {
			case "/compact": client.compact(rest)
			case "/name": client.setName(rest)
			case "/abort": client.abort()
			case "/steer": client.steer(rest)
			default: break
			}
			clearInput()
			return
		}
		let imgs = pendingImages.map(\.data)
		guard !text.isEmpty || !imgs.isEmpty else { return }
		if client.isRunning { client.steer(text, images: imgs) } else { client.sendPrompt(text, images: imgs) }
		clearComposer()
	}

	private var commandBar: some View {
		VStack(alignment: .leading, spacing: 0) {
			ForEach(filteredCommands, id: \.cmd) { item in
				Button { input = item.cmd + " " } label: {
					HStack(spacing: 10) {
						Text(item.cmd).font(.callout.monospaced())
						Text(item.hint).font(.caption).foregroundStyle(.secondary)
						Spacer()
					}
					.padding(.horizontal, 14).padding(.vertical, 9)
					.contentShape(Rectangle())
				}
				.buttonStyle(.plain)
			}
		}
		.padding(.vertical, 4)
		.liquidGlass(in: .rect(cornerRadius: 16))
		.padding(.horizontal, 12)
	}

	private var canSend: Bool {
		!input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingImages.isEmpty
	}

	/// Tap behaviour: send prompt when idle; steer when the agent is running.
	private func primarySend() {
		submit()
	}

	/// Anchored popover menu (keeps the keyboard up, unlike a system context menu).
	private var sendMenu: some View {
		let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
		let imgs = pendingImages.map(\.data)
		return VStack(alignment: .leading, spacing: 0) {
			if !text.isEmpty || !imgs.isEmpty {
				menuRow("Steer", systemImage: "arrow.turn.down.right") {
					client.steer(text, images: imgs)
					clearComposer()
				}
				Divider()
				menuRow("Follow up", systemImage: "text.append") {
					client.followUp(text, images: imgs)
					clearComposer()
				}
				Divider()
			}
			menuRow("Stop", systemImage: "stop.circle", destructive: true) {
				client.abort()
			}
		}
		.frame(minWidth: 190)
		.presentationCompactAdaptation(.popover)
	}

	private func menuRow(_ title: String, systemImage: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
		Button {
			showSendMenu = false
			action()
		} label: {
			Label(title, systemImage: systemImage)
				.frame(maxWidth: .infinity, alignment: .leading)
				.padding(.horizontal, 16)
				.padding(.vertical, 11)
				.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.foregroundStyle(destructive ? Color.red : Color.primary)
	}

	private func appendPrepared(_ data: Data) {
		guard pendingImages.count < 4, let prepared = ImageUtil.prepareUpload(data: data) else { return }
		let thumb = ImageUtil.scale(prepared.image, maxPixel: 240)
		pendingImages.append(PendingImage(thumb: thumb, data: prepared.jpeg))
	}

	private func loadPicked(_ items: [PhotosPickerItem]) {
		guard !items.isEmpty else { return }
		pickedItems = []
		Task { @MainActor in
			for item in items {
				guard pendingImages.count < 4 else { break }
				guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
				appendPrepared(data)
			}
		}
	}

	private func loadFiles(_ urls: [URL]) {
		Task { @MainActor in
			for url in urls {
				guard pendingImages.count < 4 else { break }
				let scoped = url.startAccessingSecurityScopedResource()
				defer { if scoped { url.stopAccessingSecurityScopedResource() } }
				guard let data = try? Data(contentsOf: url) else { continue }
				appendPrepared(data)
			}
		}
	}

	private var attachmentsRow: some View {
		ScrollView(.horizontal, showsIndicators: false) {
			HStack(spacing: 10) {
				ForEach(pendingImages) { img in
					ZStack(alignment: .topTrailing) {
						Image(uiImage: img.thumb)
							.resizable()
							.scaledToFill()
							.frame(width: 56, height: 56)
							.clipShape(RoundedRectangle(cornerRadius: 10))
							.accessibilityIdentifier("pendingImage")
						Button {
							pendingImages.removeAll { $0.id == img.id }
						} label: {
							Image(systemName: "xmark.circle.fill")
								.font(.system(size: 18))
								.symbolRenderingMode(.palette)
								.foregroundStyle(.white, .black.opacity(0.6))
						}
						.buttonStyle(.plain)
						.offset(x: 5, y: -5)
						.accessibilityLabel("Remove image")
					}
				}
			}
			.padding(.horizontal, 18)
			.padding(.vertical, 4)
		}
	}

	private var inputBar: some View {
		VStack(spacing: 6) {
			if !pendingImages.isEmpty { attachmentsRow }
			if input.hasPrefix("/") && pendingImages.isEmpty { commandBar }
			ZStack(alignment: .bottomTrailing) {
				ChatInputView(text: $input)
					.padding(.leading, 46)
					.padding(.trailing, 52)
					.animation(.easeInOut(duration: 0.12), value: input)
					.overlay(alignment: .bottomLeading) {
						Menu {
							Button { showPhotosPicker = true } label: {
								Label("Photo Library", systemImage: "photo.on.rectangle")
							}
							Button { showFileImporter = true } label: {
								Label("Files", systemImage: "folder")
							}
						} label: {
							Image(systemName: "plus")
								.font(.system(size: 22, weight: .medium))
								.foregroundStyle(pendingImages.count >= 4 ? Color.primary.opacity(0.35) : Color.primary)
								.frame(width: 44, height: 44)
								.contentShape(Rectangle())
						}
						.disabled(pendingImages.count >= 4)
						.accessibilityLabel("Add attachment")
						.accessibilityIdentifier("addAttachmentButton")
						.padding(.leading, 2)
					}
				Image(systemName: "arrow.up.circle.fill")
					.font(.system(size: 30))
					.foregroundStyle((canSend || client.isRunning) ? Color.accentColor : Color.secondary.opacity(0.5))
					// Full 44pt hit target so long-press isn't missed on a real finger.
					.frame(width: 44, height: 44)
					.contentShape(Rectangle())
					// Long-press menu (running only); a plain tap sends immediately.
					// Generous maximumDistance tolerates natural finger movement.
					.gesture(
						LongPressGesture(minimumDuration: 0.35, maximumDistance: 30)
							.onEnded { _ in
								guard client.isRunning else { return }
								withAnimation(.easeInOut(duration: 0.15)) { showSendMenu.toggle() }
							}
							.exclusively(before: TapGesture().onEnded {
								guard canSend || client.isRunning else { return }
								showSendMenu = false
								primarySend()
							})
					)
					.accessibilityElement()
					.accessibilityAddTraits(.isButton)
					.accessibilityLabel("Send")
					.accessibilityIdentifier("sendButton")
					.popover(isPresented: $showSendMenu, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
						sendMenu
					}
					.padding(.trailing, 2)
			}
			.liquidGlass(in: .rect(cornerRadius: 22))
			.padding(.horizontal, 12)
			.padding(.vertical, 8)
		}
		.photosPicker(isPresented: $showPhotosPicker, selection: $pickedItems, maxSelectionCount: 4, matching: .images)
		.fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
			if case .success(let urls) = result { loadFiles(urls) }
		}
		.onChange(of: pickedItems) { _, items in
			loadPicked(items)
		}
	}
}

/// iOS 18+: near-top detection for infinite scroll-up pagination, driven by
/// ScrollGeometry (reliable with any stack type).
private struct NearTopLoader: ViewModifier {
	let action: () -> Void
	@State private var armed = false

	func body(content: Content) -> some View {
		if #available(iOS 18.0, *) {
			content.onScrollGeometryChange(for: CGFloat.self) { geo in
				geo.visibleRect.minY
			} action: { _, minY in
				if minY > 500 { armed = true }
				if armed && minY < 400 { action() }
			}
		} else {
			content
		}
	}
}

/// Reports whether the scroll view is at (or very near) the bottom edge.
private struct ScrollEdgeReporter: ViewModifier {
	let onAtBottomChange: (Bool) -> Void

	func body(content: Content) -> some View {
		if #available(iOS 18.0, *) {
			content.onScrollGeometryChange(for: Bool.self) { geo in
				geo.visibleRect.maxY >= geo.contentSize.height - 120
			} action: { _, atBottom in
				onAtBottomChange(atBottom)
			}
		} else {
			content
		}
	}
}

extension View {
	/// Liquid Glass on iOS 26+, ultra-thin material fallback earlier.
	@ViewBuilder func liquidGlass<S: Shape>(in shape: S) -> some View {
		if #available(iOS 26.0, *) {
			glassEffect(.regular, in: shape)
		} else {
			background(.ultraThinMaterial, in: shape)
		}
	}
}