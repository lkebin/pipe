import SwiftUI

struct HostListView: View {
    @EnvironmentObject private var store: HostStore
    @EnvironmentObject private var model: SessionModel
    @State private var editing: SavedHost?
    @State private var showingNew = false

    var body: some View {
        List {
            if store.hosts.isEmpty {
                ContentUnavailableView("No saved hosts",
                                       systemImage: "server.rack",
                                       description: Text("Add a server to connect to its tmux sessions."))
            }
            ForEach(store.hosts) { host in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(host.displayTitle).font(.headline)
                        Text("\(host.username)@\(host.host):\(host.port) · \(host.sessionName)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: host.auth == .key ? "key.fill" : "lock.fill")
                        .foregroundStyle(.secondary)
                    Button {
                        editing = host
                    } label: {
                        Image(systemName: "pencil.circle")
                    }
                    .buttonStyle(.borderless)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    Task { await model.connect(to: host, store: store) }
                }
                .accessibilityIdentifier("hostRow-\(host.id.uuidString)")
                .accessibilityAddTraits(.isButton)
            }
            .onDelete { indexSet in
                for i in indexSet { store.delete(store.hosts[i]) }
            }
        }
        .navigationTitle("Mux")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingNew = true } label: { Image(systemName: "plus") }
            }
        }
        .sheet(isPresented: $showingNew) {
            HostEditView(host: SavedHost(name: "", host: "", username: ""))
        }
        .sheet(item: $editing) { host in
            HostEditView(host: host)
        }
        .overlay {
            if model.state == .connecting {
                ProgressView("Connecting…")
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .safeAreaInset(edge: .bottom) {
            if case .failed(let message) = model.state {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity)
                    .background(.regularMaterial)
            }
        }
    }
}