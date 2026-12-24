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
					List {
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
								.font(.callout)
								.foregroundStyle(.secondary)
						}
					}
					.safeAreaInset(edge: .bottom) {
						VStack(spacing: 8) {
							if let error {
								Text(error)
									.font(.caption)
									.foregroundStyle(.red)
									.multilineTextAlignment(.center)
							}
							TextField("Session name", text: $sessionName)
								.textInputAutocapitalization(.never)
								.autocorrectionDisabled()
								.textFieldStyle(.roundedBorder)
								.accessibilityIdentifier("sessionNameField")
							Text(listing.path)
								.font(.caption2)
								.foregroundStyle(.secondary)
								.lineLimit(1)
								.truncationMode(.middle)
							Button {
								create(in: listing.path, name: sessionName.trimmingCharacters(in: .whitespaces))
							} label: {
								HStack {
									if busy { ProgressView().controlSize(.small) }
									Text("Create session here")
								}
								.frame(maxWidth: .infinity)
							}
							.buttonStyle(.borderedProminent)
							.disabled(busy)
							.accessibilityIdentifier("createSessionHere")
						}
						.padding()
						.background(.bar)
					}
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
