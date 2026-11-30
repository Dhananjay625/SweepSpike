import SwiftUI

struct SavedSweepsView: View {
    let selected: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sweeps: [SavedSweepSummary] = []
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Text("Could not load saved sweeps: \(error)")
                } else if loading {
                    ProgressView("Loading saved sweeps…")
                } else if sweeps.isEmpty {
                    Text("Finish a new sweep to save its panorama, missed areas, and repair data here automatically.")
                }
                ForEach(sweeps) { sweep in
                    Button { selected(sweep.id) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(sweep.savedAt.formatted(date: .abbreviated, time: .shortened))
                            Text(String(format: "%d photos · %.1f%% captured", sweep.frameCount, sweep.coverage * 100))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Saved sweeps")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                do { sweeps = try await SavedSweepStore.shared.list() }
                catch { self.error = error.localizedDescription }
                loading = false
            }
        }
    }
}
