import SwiftUI

/// Directory browser for picking a cwd (and optionally creating a folder), then
/// asking the bridge to start a new pi session in tmux there.
struct NewSessionView: View {
	@EnvironmentObject private var client: BridgeClient
	@Environment(\.dismiss) private var dismiss

	@State private var listing: DirListing?
	@State private var loading = true
	@State private var error: String?
	@State private var busy = false
	@State private var showNewFolder = false
	@State private var newFolderName = ""
	@State private var sessionName = ""
	@State private var autoName = ""

	var body: some View {
		NavigationStack {
			Group {
				if let listing {
					browser(listing)
				} else if loading {
					ProgressView("Loading folders…")
				} else {
					ContentUnavailableView {
						Label("Can't load folders", systemImage: "exclamationmark.triangle")
					} description: {
						Text(error ?? "Unknown error")
					} actions: {
						Button("Retry") { load(nil) }
					}
				}
			}
			.navigationTitle("New Session")
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button("Cancel") { dismiss() }
				}
				ToolbarItem(placement: .primaryAction) {
					Button {
						newFolderName = ""
						showNewFolder = true
					} label: {
						Image(systemName: "folder.badge.plus")
					}
					.disabled(listing == nil || busy)
					.accessibilityLabel("New Folder")
					.accessibilityIdentifier("newFolder")
				}
			}
			.alert("New Folder", isPresented: $showNewFolder) {
				TextField("Folder name", text: $newFolderName)
					.textInputAutocapitalization(.never)
					.autocorrectionDisabled()
				Button("Create") { makeFolder() }
				Button("Cancel", role: .cancel) {}
			} message: {
				Text("Created inside the current folder.")
			}
		}
		.onAppear { if listing == nil { load(nil) } }
	}

	// MARK: - Directory browser

	@ViewBuilder
	private func browser(_ listing: DirListing) -> some View {
		GeometryReader { geo in
			let folderHeight = min(max(geo.size.height * 0.45, 160), 420)
			VStack(spacing: 12) {
				// Fixed-height folder browser: only this list scrolls.
				List {
					Section {
						if !listing.parent.isEmpty {
							Button {
								load(listing.parent)
							} label: {
								Label("..", systemImage: "arrow.up")
							}
							.accessibilityIdentifier("dirParent")
						}
						ForEach(listing.dirs, id: \.self) { name in
							Button {
								load((listing.path as NSString).appendingPathComponent(name))
							} label: {
								Label(name, systemImage: "folder")
									.frame(maxWidth: .infinity, alignment: .leading)
									.contentShape(Rectangle())
							}
							.foregroundStyle(.primary)
						}
						if listing.dirs.isEmpty && listing.parent.isEmpty {
							Text("No subfolders")
								.foregroundStyle(.secondary)
						}
					} header: {
						Text(listing.path)
							.font(.caption)
							.textCase(nil)
							.lineLimit(1)
							.truncationMode(.middle)
					}
				}
				.listStyle(.insetGrouped)
				.frame(height: folderHeight)
				.padding(.horizontal, 4)

				// Session name stays put below the browser.
				HStack(spacing: 10) {
					Text("Name")
						.font(.subheadline)
						.foregroundStyle(.secondary)
					TextField("Session name", text: $sessionName)
						.textInputAutocapitalization(.never)
						.autocorrectionDisabled()
						.accessibilityIdentifier("sessionNameField")
				}
				.padding(.horizontal, 14)
				.padding(.vertical, 12)
				.liquidGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
				.padding(.horizontal)

				if let error {
					Text(error)
						.font(.callout)
						.foregroundStyle(PipeTheme.errorColor)
						.multilineTextAlignment(.center)
						.padding(.horizontal)
				}

				Spacer(minLength: 0)

				// Floating Liquid Glass action button.
				Button {
					create(in: listing.path, name: sessionName.trimmingCharacters(in: .whitespaces))
				} label: {
					HStack(spacing: 8) {
						if busy { ProgressView().controlSize(.small) }
						Text("Create session here").fontWeight(.semibold)
					}
					.frame(maxWidth: .infinity)
				}
				.liquidGlassProminentButton()
				.controlSize(.large)
				.disabled(busy)
				.padding(.horizontal)
				.padding(.bottom, 8)
				.accessibilityIdentifier("createSessionHere")
			}
			.frame(width: geo.size.width, height: geo.size.height, alignment: .top)
		}
	}

	private func load(_ path: String?) {
		loading = true
		error = nil
		client.listDirs(path) { result in
			loading = false
			switch result {
			case .success(let l): apply(l)
			case .failure(let e):
				error = e.message
				// Keep the previous listing visible if we had one; otherwise show error state.
				if listing == nil { loading = false }
			}
		}
	}

	/// Show a listing and default the session name to the folder name unless
	/// the user already typed a custom one.
	private func apply(_ l: DirListing) {
		listing = l
		let base = (l.path as NSString).lastPathComponent
		if sessionName.isEmpty || sessionName == autoName { sessionName = base }
		autoName = base
	}

	private func create(in cwd: String, name: String) {
		busy = true
		error = nil
		client.createSession(cwd: cwd, name: name) { result in
			busy = false
			switch result {
			case .success:
				client.refresh()
				dismiss()
			case .failure(let e):
				error = e.message
			}
		}
	}

	private func makeFolder() {
		guard let listing else { return }
		let name = newFolderName.trimmingCharacters(in: .whitespaces)
		guard !name.isEmpty else { return }
		client.makeDirectory(parent: listing.path, name: name) { result in
			switch result {
			case .success(let path): load(path)
			case .failure(let e): error = e.message
			}
		}
	}
}

private extension View {
	/// Prominent Liquid Glass button on iOS 26+, borderedProminent fallback earlier.
	@ViewBuilder
	func liquidGlassProminentButton() -> some View {
		if #available(iOS 26.0, *) {
			buttonStyle(.glassProminent)
		} else {
			buttonStyle(.borderedProminent)
		}
	}
}
