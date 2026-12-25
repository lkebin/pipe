import SwiftUI

/// Model picker for a session: lists available models (authenticated providers,
/// or the session's scoped models when configured) and switches via the bridge.
struct ModelPickerView: View {
	@EnvironmentObject private var client: BridgeClient
	@Environment(\.dismiss) private var dismiss

	let sessionID: String
	let initialQuery: String

	@State private var models: [ModelInfo] = []
	@State private var current: String?
	@State private var query = ""
	@State private var loading = true
	@State private var busyKey: String?
	@State private var error: String?

	private var filtered: [ModelInfo] {
		let q = query.trimmingCharacters(in: .whitespaces).lowercased()
		let sorted = models.sorted { a, b in
			if (a.key == current) != (b.key == current) { return a.key == current }
			let ka = a.displayName.lowercased(), kb = b.displayName.lowercased()
			if ka != kb { return ka < kb }
			return a.key < b.key
		}
		guard !q.isEmpty else { return sorted }
		return sorted.filter {
			$0.displayName.lowercased().contains(q)
				|| $0.id.lowercased().contains(q)
				|| $0.provider.lowercased().contains(q)
		}
	}

	var body: some View {
		NavigationStack {
			VStack(spacing: 12) {
				HStack(spacing: 8) {
					Image(systemName: "magnifyingglass")
						.foregroundStyle(.secondary)
					TextField("Search models", text: $query)
						.textInputAutocapitalization(.never)
						.autocorrectionDisabled()
						.accessibilityIdentifier("modelSearchField")
				}
				.padding(.horizontal, 14)
				.padding(.vertical, 12)
				.liquidGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
				.padding(.horizontal)
				.padding(.top, 8)

				if loading {
					Spacer()
					ProgressView("Loading models…")
					Spacer()
				} else if models.isEmpty {
					ContentUnavailableView {
						Label("No models", systemImage: "cpu")
					} description: {
						Text(error ?? "No models with configured credentials were found.")
					} actions: {
						Button("Retry") { load() }
					}
					Spacer()
				} else {
					if let error {
						Text(error)
							.font(.callout)
							.foregroundStyle(PipeTheme.errorColor)
							.multilineTextAlignment(.center)
							.padding(.horizontal)
					}
					modelList
				}
			}
			.navigationTitle("Model")
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button("Cancel") { dismiss() }
				}
			}
		}
		.onAppear {
			query = initialQuery
			if models.isEmpty { load() }
		}
	}

	private var modelList: some View {
		ScrollView {
			LazyVStack(alignment: .leading, spacing: 0) {
				ForEach(filtered, id: \.key) { model in
					Button {
						choose(model)
					} label: {
						HStack(spacing: 10) {
							VStack(alignment: .leading, spacing: 2) {
								Text(model.displayName)
									.foregroundStyle(.primary)
									.lineLimit(1)
								Text(model.key + (model.contextWindow.map { $0 > 0 ? " · \(contextLabel($0))" : "" } ?? ""))
									.font(.caption2)
									.foregroundStyle(.secondary)
									.lineLimit(1)
							}
							Spacer(minLength: 0)
							if busyKey == model.key {
								ProgressView().controlSize(.small)
							} else if model.key == current {
								Image(systemName: "checkmark")
									.foregroundStyle(PipeTheme.accentColor)
							}
						}
						.padding(.horizontal, 12)
						.padding(.vertical, 11)
						.contentShape(Rectangle())
					}
					.buttonStyle(.plain)
					.disabled(busyKey != nil)
					.accessibilityIdentifier("model-\(model.key)")
					Divider().padding(.leading, 12).opacity(model.key == filtered.last?.key ? 0 : 1)
				}
			}
			.frame(maxWidth: .infinity, alignment: .leading)
		}
		.clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
		.liquidGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.padding(.horizontal)
		.padding(.bottom, 8)
		.accessibilityIdentifier("modelList")
	}

	private func contextLabel(_ n: Int) -> String {
		if n >= 1_000_000 { return String(format: "%.0fM ctx", Double(n) / 1_000_000) }
		if n >= 1_000 { return String(format: "%.0fk ctx", Double(n) / 1_000) }
		return "\(n) ctx"
	}

	private func load() {
		loading = true
		error = nil
		client.listModels(sessionID: sessionID) { result in
			loading = false
			switch result {
			case .success(let list):
				models = list.models
				current = list.current
			case .failure(let e):
				error = e.message
			}
		}
	}

	private func choose(_ model: ModelInfo) {
		busyKey = model.key
		error = nil
		client.setModel(sessionID: sessionID, provider: model.provider, modelID: model.id) { result in
			busyKey = nil
			switch result {
			case .success:
				client.refresh()
				dismiss()
			case .failure(let e):
				error = e.message
			}
		}
	}
}
