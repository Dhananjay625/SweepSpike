import SwiftUI

struct ProjectsView: View {
    let currentPanorama: CGImage?
    @Environment(\.dismiss) private var dismiss
    @State private var projects: [TourProject] = []
    @State private var path: [Route] = []
    @State private var naming = false
    @State private var namingProject: UUID?
    @State private var name = ""
    @State private var error: String?
    @State private var busy = false
    @State private var share: ShareItem?
    @State private var exportedURL: URL?

    private enum Route: Hashable {
        case project(UUID)
        case room(UUID, UUID)
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Button("New project") { requestName(project: nil) }
                ForEach(projects) { project in
                    NavigationLink(value: Route.project(project.id)) {
                        VStack(alignment: .leading) {
                            Text(project.name)
                            Text("\(project.rooms.count) rooms").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Projects")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .project(let id):
                    if let project = projects.first(where: { $0.id == id }) { projectView(project) }
                case let .room(projectID, roomID):
                    if let project = projects.first(where: { $0.id == projectID }),
                       let room = project.rooms.first(where: { $0.id == roomID }) {
                        roomView(project, room)
                    }
                }
            }
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .overlay { if busy { ProgressView().padding().background(.regularMaterial, in: Capsule()) } }
        .task {
            do { projects = try await TourLibrary.shared.list() }
            catch { self.error = error.localizedDescription }
        }
        .alert(namingProject == nil ? "New project" : "New room", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let input = name
                if let id = namingProject, let image = currentPanorama {
                    perform {
                        update(try await TourLibrary.shared.saveRoom(image, projectID: id, name: input, replacing: nil))
                    }
                } else {
                    perform {
                        let project = try await TourLibrary.shared.create(name: input)
                        update(project)
                        path.append(.project(project.id))
                    }
                }
            }
        }
        .alert("Project unavailable", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
        .sheet(item: $share, onDismiss: {
            if let exportedURL { try? FileManager.default.removeItem(at: exportedURL) }
            exportedURL = nil
        }) { ShareSheet(url: $0.url) }
    }

    private func projectView(_ project: TourProject) -> some View {
        List {
            Section("Rooms") {
                ForEach(project.rooms) { room in
                    NavigationLink(room.name, value: Route.room(project.id, room.id))
                }
                if currentPanorama != nil {
                    Button("Add current panorama as a room") { requestName(project: project.id) }
                } else if project.rooms.isEmpty {
                    Text("Capture or import a panorama, then choose Save to project.").foregroundStyle(.secondary)
                }
            }
            if !project.rooms.isEmpty {
                Button("Export tour ZIP") {
                    perform {
                        let url = try await TourLibrary.shared.export(project.id)
                        exportedURL = url
                        share = ShareItem(url: url)
                    }
                }
            }
        }
        .navigationTitle(project.name)
    }

    private func roomView(_ project: TourProject, _ room: TourRoom) -> some View {
        List {
            ProjectRoomPanorama(projectID: project.id, room: room)
                .frame(height: 280).listRowInsets(EdgeInsets())
            if currentPanorama != nil {
                ReplaceRoomButton(name: room.name) {
                    guard let image = currentPanorama else { return }
                    perform {
                        update(try await TourLibrary.shared.saveRoom(image, projectID: project.id, name: "", replacing: room.id))
                    }
                }
            }
            if project.rooms.count > 1 {
                Section("Connected rooms") {
                    ForEach(project.rooms.filter { room.links.contains($0.id) }) { linked in
                        Button(linked.name) { path = [.project(project.id), .room(project.id, linked.id)] }
                    }
                    Menu("Edit connections") {
                        ForEach(project.rooms.filter { $0.id != room.id }) { other in
                            Button {
                                perform {
                                    update(try await TourLibrary.shared.toggleLink(projectID: project.id, from: room.id, to: other.id))
                                }
                            } label: {
                                Label(other.name, systemImage: room.links.contains(other.id) ? "checkmark.circle.fill" : "circle")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(room.name)
    }

    private func requestName(project: UUID?) {
        namingProject = project
        name = ""
        naming = true
    }

    private func update(_ project: TourProject) {
        projects.removeAll { $0.id == project.id }
        projects.append(project)
        projects.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await operation() } catch { self.error = error.localizedDescription }
        }
    }
}

private struct ReplaceRoomButton: View {
    let name: String
    let replace: () -> Void
    @State private var confirming = false

    var body: some View {
        Button("Replace with current panorama") { confirming = true }
            .confirmationDialog("Replace the panorama in \(name)?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Replace panorama", role: .destructive, action: replace)
            } message: { Text("The room keeps its name and connections.") }
    }
}

private struct ProjectRoomPanorama: View {
    let projectID: UUID
    let room: TourRoom
    @State private var image: CGImage?
    @State private var error: String?

    var body: some View {
        Group {
            if let image { SphericalPanoramaView(image: image).id(room.image) }
            else if let error { Text(error) }
            else { ProgressView() }
        }
        .task(id: room.image) {
            image = nil
            error = nil
            do {
                let loaded = try await TourLibrary.shared.loadImage(projectID: projectID, room: room)
                if !Task.isCancelled { image = loaded }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
