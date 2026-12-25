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
	@State private var showSendMenu = false
	@State private var pickedItems: [PhotosPickerItem] = []
	@State private var pendingImages: [PendingImage] = []
	@State private var showPhotosPicker = false
	@State private var showFileImporter = false
	@State private var showAttachmentMenu = false
	@State private var showUsagePopover = false
	@State private var showModelPicker = false
	@State private var modelPickerQuery = ""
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

	private func usageColor(_ u: UsageInfo) -> Color {
		guard let p = u.percent else { return PipeTheme.mutedColor }
		if p >= 85 { return PipeTheme.errorColor }
		if p >= 70 { return PipeTheme.warningColor }
		return PipeTheme.bodyColor
	}

	private func usageButton(_ u: UsageInfo) -> some View {
		let pct = u.percent
		let frac = min(max((pct ?? 0) / 100.0, 0), 1)
		let color = usageColor(u)
		return Button {
			showUsagePopover.toggle()
		} label: {
			ZStack {
				Circle().stroke(PipeTheme.borderColor.opacity(0.6), lineWidth: 3)
				if pct != nil {
					Circle()
						.trim(from: 0, to: frac)
						.stroke(color, style: StrokeStyle(lineWidth: 3, lineCap: .round))
						.rotationEffect(.degrees(-90))
				}
				Text(pct != nil ? "\((u.estimated == true ? "~" : ""))\(Int((pct ?? 0).rounded()))" : "—")
					.font(.system(size: 9, weight: .semibold, design: .rounded).monospacedDigit())
					.minimumScaleFactor(0.6)
					.lineLimit(1)
					.foregroundStyle(color)
					.padding(.horizontal, 4)
			}
			.frame(width: 28, height: 28)
			.padding(6)
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.accessibilityLabel("Context usage")
		.accessibilityValue(usageSummary(u))
		.accessibilityIdentifier("usageButton")
		.popover(isPresented: $showUsagePopover, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
			usagePopover(u)
				.presentationCompactAdaptation(.popover)
		}
	}

	private func usageSummary(_ u: UsageInfo) -> String {
		if let tokens = u.tokens, let pct = u.percent {
			let prefix = u.estimated == true ? "Estimated " : ""
			return "\(prefix)\(Self.formatTokens(tokens)) of \(Self.formatTokens(u.contextWindow)) tokens, \(String(format: "%.1f", pct))%"
		}
		return "Updates after next reply, window \(Self.formatTokens(u.contextWindow)) tokens"
	}

	@ViewBuilder
	private func usagePopover(_ u: UsageInfo) -> some View {
		VStack(alignment: .leading, spacing: 10) {
			Text("Context Usage").font(.headline)
			if let tokens = u.tokens, let pct = u.percent {
				let approx = u.estimated == true
				Text("\(approx ? "~" : "")\(Self.formatTokens(tokens)) / \(Self.formatTokens(u.contextWindow)) tokens")
					.font(.callout.monospacedDigit())
				Text(String(format: "%.1f%% used", pct))
					.font(.caption)
					.foregroundStyle(.secondary)
				ProgressView(value: min(max(pct / 100.0, 0), 1))
					.tint(usageColor(u))
				if approx {
					Text("Estimated after compaction; exact usage refreshes on the next reply")
						.font(.caption2)
						.foregroundStyle(.secondary)
				}
			} else {
				Text("Usage updates after the next reply")
					.font(.caption)
					.foregroundStyle(.secondary)
				Text("Context window: \(Self.formatTokens(u.contextWindow)) tokens")
					.font(.caption)
					.foregroundStyle(.secondary)
			}
			Divider()
			if let model = liveSession.model, !model.isEmpty {
				Text("Model: \(model)")
					.font(.caption)
					.foregroundStyle(.secondary)
					.accessibilityIdentifier("currentModelLabel")
			}
			Button {
				showUsagePopover = false
				modelPickerQuery = ""
				showModelPicker = true
			} label: {
				Label("Change model…", systemImage: "cpu")
					.frame(maxWidth: .infinity)
			}
			.buttonStyle(.bordered)
			.accessibilityIdentifier("changeModelFromUsage")
			Button {
				showUsagePopover = false
				client.compact()
			} label: {
				Label("Compact context", systemImage: "arrow.down.right.and.arrow.up.left")
					.frame(maxWidth: .infinity)
			}
			.buttonStyle(.bordered)
			.accessibilityIdentifier("compactFromUsage")
		}
		.padding(16)
		.frame(minWidth: 240)
	}

	private static func formatTokens(_ n: Int) -> String {
		if n >= 1_000_000 {
			let v = Double(n) / 1_000_000
			return v >= 10 ? String(format: "%.0fM", v) : String(format: "%.1fM", v)
		}
		if n >= 1_000 {
			let v = Double(n) / 1_000
			return v >= 100 ? String(format: "%.0fk", v) : String(format: "%.1fk", v)
		}
		return "\(n)"
	}

	private func requestOlder() {
		_ = client.loadOlder()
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
					// Inverted transcript (like Telegram iOS): the ScrollView and each
					// row are rotated 180°, so layout index 0 (newest message) sits at
					// the visual bottom. Older history is appended at the layout tail
					// (visual top), so prepending never shifts existing content and
					// needs no scrollTo/offset compensation. Image visibility is
					// driven by per-row frame reporting.
					VStack(alignment: .leading, spacing: 10) {
						Color.clear.frame(height: 1).id(Self.bottomAnchorID)
						ForEach(Array(client.chatItems.enumerated().reversed()), id: \.element.id) { index, item in
							let followsUser = index > 0 && client.chatItems[index - 1].kind == .user && item.kind != .user
							ChatRow(item: item,
									isExpanded: expanded.contains(item.id),
									onToggle: { it, needsLoad in toggleRow(it, needsLoad: needsLoad) },
									onOpenImage: { img in openImagePreview(img) })
								.equatable()
								.padding(.top, followsUser ? 8 : 0)
								.rotationEffect(.degrees(180))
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
					}
					.onPreferenceChange(ItemFrameKey.self) { frames in
						updateVisibleItems(frames)
					}
					.padding(12)
					.blur(radius: showOfflineOverlay ? 2.5 : 0)
				}
				.rotationEffect(.degrees(180))
				.coordinateSpace(name: "chat")
				.scrollIndicators(.hidden)
				.scrollDismissesKeyboard(.immediately)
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
				.modifier(TranscriptScrollIndicator())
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
			}
			if client.histLoading {
				HStack(spacing: 6) {
					ProgressView().controlSize(.small)
					Text("Loading older…")
						.font(.caption)
						.foregroundStyle(.secondary)
				}
				.padding(.horizontal, 12)
				.padding(.vertical, 6)
				.background(Color(.systemBackground), in: Capsule())
				.overlay(Capsule().stroke(PipeTheme.borderColor.opacity(0.6), lineWidth: 0.5))
				.shadow(color: .black.opacity(0.12), radius: 4, x: 0, y: 2)
				.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
				.padding(.top, 6)
				.allowsHitTesting(false)
				.accessibilityIdentifier("historyOlderLoading")
			}
			if client.histInitialLoading && client.chatItems.isEmpty {
				VStack(spacing: 8) {
					ProgressView()
					Text("Loading conversation…")
						.font(.callout)
						.foregroundStyle(.secondary)
				}
				.frame(maxWidth: .infinity, maxHeight: .infinity)
				.accessibilityIdentifier("historyInitialLoading")
			}
			if showOfflineOverlay {
				offlineOverlay
					.frame(maxWidth: .infinity, maxHeight: .infinity)
					.transition(.opacity)
			}
		}
		.safeAreaInset(edge: .bottom, spacing: 0) { inputBar }
		.sheet(isPresented: $showModelPicker) {
			ModelPickerView(sessionID: session.id, initialQuery: modelPickerQuery)
				.environmentObject(client)
		}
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
			ToolbarItem(placement: .topBarTrailing) {
				if let u = client.usage {
					usageButton(u)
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

	private func toggleRow(_ item: ChatItem, needsLoad: Bool) {
		if needsLoad {
			if !item.entryId.isEmpty { client.requestEntry(item.entryId, forDetails: true) }
			expanded.insert(item.id)
		} else if expanded.contains(item.id) {
			expanded.remove(item.id)
		} else {
			expanded.insert(item.id)
		}
	}


	private static let commands: [(cmd: String, hint: String)] = [
		("/model", "Change model"),
		("/compact", "Summarize context"),
		("/reload", "Reload extensions"),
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
			case "/model": modelPickerQuery = rest; showModelPicker = true
			case "/compact": client.compact(rest)
			case "/reload": client.reloadExtensions()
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

	/// Anchored popover menu for "+" (same style as the send menu — keeps the
	/// keyboard up and never hides/shrinks the input bar).
	private var attachmentMenu: some View {
		VStack(alignment: .leading, spacing: 0) {
			attachmentMenuRow("Photo Library", systemImage: "photo.on.rectangle") {
				showPhotosPicker = true
			}
			Divider()
			attachmentMenuRow("Files", systemImage: "folder") {
				showFileImporter = true
			}
		}
		.frame(minWidth: 190)
		.presentationCompactAdaptation(.popover)
	}

	private func attachmentMenuRow(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
		Button {
			showAttachmentMenu = false
			// Let the popover dismiss before presenting the system picker.
			Task { @MainActor in
				try? await Task.sleep(nanoseconds: 200_000_000)
				action()
			}
		} label: {
			Label(title, systemImage: systemImage)
				.frame(maxWidth: .infinity, alignment: .leading)
				.padding(.horizontal, 16)
				.padding(.vertical, 11)
				.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.foregroundStyle(Color.primary)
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
		.foregroundStyle(destructive ? PipeTheme.errorColor : PipeTheme.bodyColor)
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
						Button {
							showAttachmentMenu.toggle()
						} label: {
							Image(systemName: "plus")
								.font(.system(size: 22, weight: .medium))
								.foregroundStyle(pendingImages.count >= 4 ? Color.primary.opacity(0.35) : Color.primary)
								.frame(width: 44, height: 44)
								.contentShape(Rectangle())
						}
						.buttonStyle(.plain)
						.disabled(pendingImages.count >= 4)
						.accessibilityLabel("Add attachment")
						.accessibilityIdentifier("addAttachmentButton")
						.popover(isPresented: $showAttachmentMenu, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
							attachmentMenu
						}
						.padding(.leading, 2)
					}
				Image(systemName: "arrow.up.circle.fill")
					.font(.system(size: 30))
					.foregroundStyle((canSend || client.isRunning) ? PipeTheme.accentColor : PipeTheme.mutedColor.opacity(0.5))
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

/// Custom right-edge scroll indicator. The transcript ScrollView is rotated
/// 180° (Telegram-style inverted list), which mirrors UIKit's own indicator to
/// the left edge; hiding it and drawing our own keeps the thumb on the right.
private struct TranscriptScrollIndicator: ViewModifier {
	private struct Metrics: Equatable {
		let offsetFromVisualTop: CGFloat
		let maxOffset: CGFloat
		let trackHeight: CGFloat
	}

	@State private var thumbHeight: CGFloat = 0
	@State private var thumbTop: CGFloat = 0
	@State private var visible = false
	@State private var hideWorkItem: DispatchWorkItem?

	func body(content: Content) -> some View {
		if #available(iOS 18.0, *) {
			content
				.onScrollGeometryChange(for: Metrics.self) { geo in
					let track = geo.containerSize.height
					let contentHeight = geo.contentSize.height
					let maxOffset = max(0, contentHeight - track)
					// Layout offset is top-based (0 = layout top = visual bottom).
					let topOffset = geo.contentOffset.y + geo.contentInsets.top
					return Metrics(offsetFromVisualTop: max(0, maxOffset - topOffset),
								   maxOffset: maxOffset,
								   trackHeight: track)
				} action: { _, metrics in
					update(metrics)
				}
				.overlay(alignment: .trailing) {
					if visible && thumbHeight > 0 {
						Capsule()
							.fill(Color.secondary.opacity(0.55))
							.frame(width: 3.5, height: thumbHeight)
							.offset(y: thumbTop - max(0, metricsTrackHeight - thumbHeight) / 2)
							.padding(.trailing, 2)
							.allowsHitTesting(false)
							.transition(.opacity)
					}
				}
		} else {
			content
		}
	}

	@State private var metricsTrackHeight: CGFloat = 0

	private func update(_ metrics: Metrics) {
		hideWorkItem?.cancel()
		guard metrics.maxOffset > 1, metrics.trackHeight > 8 else {
			visible = false
			return
		}
		let track = metrics.trackHeight
		metricsTrackHeight = track
		let thumb = min(track, max(36, track * track / max(track, track + metrics.maxOffset)))
		let travel = max(0, track - thumb)
		let fraction = min(1, max(0, metrics.offsetFromVisualTop / metrics.maxOffset))
		thumbHeight = thumb
		thumbTop = fraction * travel
		visible = true
		let work = DispatchWorkItem {
			withAnimation(.easeOut(duration: 0.2)) { visible = false }
		}
		hideWorkItem = work
		DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: work)
	}
}

/// iOS 18+: near-top detection for infinite scroll-up pagination, driven by
/// ScrollGeometry (reliable with any stack type).
private struct NearTopLoader: ViewModifier {
	let action: () -> Void
	@State private var armed = true
	@State private var lastContentHeight: CGFloat = -1

	private struct Metrics: Equatable {
		let contentHeight: CGFloat
		let containerHeight: CGFloat
		let fromVisualTop: CGFloat
	}

	func body(content: Content) -> some View {
		if #available(iOS 18.0, *) {
			content.onScrollGeometryChange(for: Metrics.self) { geo in
				// The transcript is vertically flipped: layout bottom == visual top.
				Metrics(contentHeight: geo.contentSize.height,
						containerHeight: geo.containerSize.height,
						fromVisualTop: geo.contentSize.height - geo.visibleRect.maxY)
			} action: { _, value in
				let filled = value.contentHeight > value.containerHeight + 1
				guard filled else {
					// Not enough history to fill this screen (large display or very
					// short rows): keep fetching pages until it fills or runs out.
					if value.contentHeight != lastContentHeight {
						lastContentHeight = value.contentHeight
						action()
					}
					return
				}
				lastContentHeight = value.contentHeight
				if value.fromVisualTop > 80 { armed = true }
				if armed && value.fromVisualTop <= 1 {
					armed = false
					action()
				}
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
				// Flipped transcript: visual bottom is the layout top.
				geo.visibleRect.minY <= 120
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