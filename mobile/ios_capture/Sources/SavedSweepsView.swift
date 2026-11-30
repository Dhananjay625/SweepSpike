import SwiftUI

struct SavedSweepsView: View {
    let selected: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sweeps: [SavedSweepSummary] = []
    @State private var loading = true
    @State private var error: String?
    @State private var pendingDelete: SavedSweepSummary?

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Text(error)
                } else if loading {
                    ProgressView("Loading saved sweeps…")
                } else if sweeps.isEmpty {
                    Text("Finish a new sweep to save its panorama, missed areas, and repair data here automatically.")
                }
                ForEach(sweeps) { sweep in
                    row(sweep)
                        // Not a destructive role: that animates the row away before the user confirms.
                        .swipeActions(allowsFullSwipe: false) {
                            Button("Delete") { pendingDelete = sweep }.tint(.red)
                        }
                }
            }
            .navigationTitle("Saved sweeps")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("Delete this saved sweep?",
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible, presenting: pendingDelete) { sweep in
                Button("Delete", role: .destructive) { Task { await delete(sweep) } }
            } message: { _ in
                Text("Its photos and room data are removed from this phone, so it can no longer be continued. Copies saved to Photos are kept.")
            }
            .task {
                do { sweeps = try await SavedSweepStore.shared.list() }
                catch { self.error = "Could not load saved sweeps: \(error.localizedDescription)" }
                loading = false
            }
        }
    }

    @ViewBuilder
    private func row(_ sweep: SavedSweepSummary) -> some View {
        if sweep.isDamaged {
            VStack(alignment: .leading, spacing: 4) {
                Text("Damaged saved sweep")
                Text("It can't be opened. Swipe left to delete it and free space.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Button { selected(sweep.id) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(sweep.savedAt.formatted(date: .abbreviated, time: .shortened))
                    Text(String(format: "%d photos · %.1f%% captured", sweep.frameCount, sweep.coverage * 100))
                        .font(.caption).foregroundStyle(.secondary)
                    if let address = sweep.address {
                        Text(address).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func delete(_ sweep: SavedSweepSummary) async {
        do {
            try await SavedSweepStore.shared.delete(sweep.id)
            sweeps.removeAll { $0.id == sweep.id }
        } catch {
            self.error = "Could not delete the saved sweep: \(error.localizedDescription)"
        }
    }
}
