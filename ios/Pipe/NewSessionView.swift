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
	@State private var creatingFolder = false
	@State private var showNewFolder = false
	@State private var newFolderName = ""
	@State private var sessionName = ""
	@State private var autoName = ""

	private var isConnected: Bool {
		if case .connected = client.state { return true }
		return false
	}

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
				ToolbarItem(placement: .confirmationAction) {
					if busy {
						ProgressView().controlSize(.small)
					} else {
						createButton
					}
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

	/// Form-style layout: path + New Folder on top, the folder list as a
	/// self-scrolling field in the middle, and the session name field fixed
	/// below. Only the folder list itself scrolls, inside its own container.
	@ViewBuilder
	private func browser(_ listing: DirListing) -> some View {
		VStack(spacing: 12) {
			HStack(spacing: 8) {
				Text(listing.path)
					.font(.footnote)
					.foregroundStyle(.secondary)
					.lineLimit(1)
					.truncationMode(.middle)
					.accessibilityIdentifier("sessionPath")
				Spacer(minLength: 8)
				Button {
					newFolderName = ""
					showNewFolder = true
				} label: {
					Image(systemName: "folder.badge.plus")
				}
				.liquidGlassButton()
				.controlSize(.small)
				.disabled(busy || loading || creatingFolder || !isConnected)
				.accessibilityLabel("New Folder")
				.accessibilityIdentifier("newFolder")
			}
			.padding(.horizontal)
			.padding(.top, 8)

			// Folder list field: bounded by the remaining height. The parent ("..")
			// row is pinned at the top; only the folder rows scroll inside.
			VStack(spacing: 0) {
				if !listing.parent.isEmpty {
					folderRow(icon: "arrow.up", name: "..") { load(listing.parent) }
						.accessibilityIdentifier("dirParent")
					Divider()
				}
				ScrollView {
					LazyVStack(alignment: .leading, spacing: 0) {
						ForEach(listing.dirs, id: \.self) { name in
							folderRow(icon: "folder", name: name) {
								load((listing.path as NSString).appendingPathComponent(name))
							}
						}
						if listing.dirs.isEmpty && listing.parent.isEmpty {
							Text("No subfolders")
								.font(.callout)
								.foregroundStyle(.secondary)
								.padding(12)
						}
					}
					.frame(maxWidth: .infinity, alignment: .leading)
				}
			}
			.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
			.clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
			.liquidGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
			.overlay {
				if loading || creatingFolder {
					ProgressView()
						.padding(10)
						.liquidGlass(in: Capsule())
				}
			}
			.allowsHitTesting(!(loading || creatingFolder || busy))
			.padding(.horizontal)
			.accessibilityIdentifier("folderList")

			if let error {
				Text(error)
					.font(.callout)
					.foregroundStyle(PipeTheme.errorColor)
					.multilineTextAlignment(.center)
					.padding(.horizontal)
			} else if !isConnected {
				Text("Not connected. Reopen this screen once the bridge is reachable.")
					.font(.callout)
					.foregroundStyle(PipeTheme.mutedColor)
					.multilineTextAlignment(.center)
					.padding(.horizontal)
			}

			TextField("Session Name", text: $sessionName)
				.textInputAutocapitalization(.never)
				.autocorrectionDisabled()
				.padding(.horizontal, 14)
				.padding(.vertical, 12)
				.liquidGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
				.padding(.horizontal)
				.disabled(busy || loading || creatingFolder || !isConnected)
				.padding(.bottom, 8)
				.accessibilityIdentifier("sessionNameField")

		}
	}

	private func folderRow(icon: String, name: String, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			HStack(spacing: 10) {
				Image(systemName: icon)
					.foregroundStyle(PipeTheme.accentColor)
					.frame(width: 22)
				Text(name)
					.foregroundStyle(.primary)
				Spacer(minLength: 0)
			}
			.padding(.horizontal, 12)
			.padding(.vertical, 11)
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
	}

	/// Prominent, primary-color-filled Create button (Liquid Glass on iOS 26+).
	@ViewBuilder
	private var createButton: some View {
		let action = {
			guard let listing else { return }
			create(in: listing.path, name: sessionName.trimmingCharacters(in: .whitespaces))
		}
		let disabled = listing == nil || loading || creatingFolder || !isConnected
		if #available(iOS 26.0, *) {
			Button("Create", action: action)
				.buttonStyle(.glassProminent)
				.tint(PipeTheme.accentColor)
				.disabled(disabled)
				.accessibilityIdentifier("createSessionHere")
		} else {
			Button("Create", action: action)
				.buttonStyle(.borderedProminent)
				.tint(PipeTheme.accentColor)
				.disabled(disabled)
				.accessibilityIdentifier("createSessionHere")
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
		creatingFolder = true
		error = nil
		client.makeDirectory(parent: listing.path, name: name) { result in
			creatingFolder = false
			switch result {
			case .success(let path): load(path)
			case .failure(let e): error = e.message
			}
		}
	}
}

private extension View {
	/// Regular Liquid Glass button on iOS 26+, bordered fallback earlier.
	@ViewBuilder
	func liquidGlassButton() -> some View {
		if #available(iOS 26.0, *) {
			buttonStyle(.glass)
		} else {
			buttonStyle(.bordered)
		}
	}
}
