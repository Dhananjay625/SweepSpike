import Foundation
import ImageIO
import UniformTypeIdentifiers

struct TourRoom: Codable, Identifiable {
    let id: UUID
    let name: String
    var image: String
    var links: [UUID]
}

struct TourProject: Codable, Identifiable {
    let version: Int
    let id: UUID
    let name: String
    var rooms: [TourRoom]
}

enum TourError: LocalizedError {
    case invalidName, missingRoom, imageUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidName: return "Enter a name that isn’t already in use."
        case .missingRoom: return "This room is no longer available."
        case .imageUnavailable: return "The panorama image couldn’t be read or saved."
        }
    }
}

actor TourLibrary {
    static let shared = TourLibrary(root: FileManager.default.urls(for: .applicationSupportDirectory,
                                                                  in: .userDomainMask)[0]
        .appendingPathComponent("Tours", isDirectory: true))
    private let root: URL
    private let files = FileManager.default

    init(root: URL) { self.root = root }

    private func directory(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func manifest(_ id: UUID) -> URL {
        directory(id).appendingPathComponent("tour.json")
    }

    private func read(_ id: UUID) throws -> TourProject {
        try JSONDecoder().decode(TourProject.self, from: Data(contentsOf: manifest(id)))
    }

    private func write(_ project: TourProject) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(project).write(to: manifest(project.id), options: .atomic)
    }

    func list() throws -> [TourProject] {
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let entries = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        return try entries.compactMap { entry -> TourProject? in
            guard let id = UUID(uuidString: entry.lastPathComponent),
                  files.fileExists(atPath: manifest(id).path) else { return nil }
            return try read(id)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func checkedName(_ value: String, existing: [String]) throws -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !existing.contains(where: { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            throw TourError.invalidName
        }
        return name
    }

    func create(name: String) throws -> TourProject {
        let name = try checkedName(name, existing: list().map(\.name))
        let project = TourProject(version: 1, id: UUID(), name: name, rooms: [])
        try files.createDirectory(at: directory(project.id), withIntermediateDirectories: true)
        try write(project)
        return project
    }

    func saveRoom(_ image: CGImage, projectID: UUID, name: String, replacing roomID: UUID?) throws -> TourProject {
        var project = try read(projectID)
        let filename = UUID().uuidString + ".jpg"
        var obsolete: String?
        if let roomID {
            guard let i = project.rooms.firstIndex(where: { $0.id == roomID }) else { throw TourError.missingRoom }
            obsolete = project.rooms[i].image
            project.rooms[i].image = filename
        } else {
            let name = try checkedName(name, existing: project.rooms.map(\.name))
            project.rooms.append(TourRoom(id: UUID(), name: name, image: filename, links: []))
        }
        // Install the new image before committing its reference. A failed replace leaves the old room intact.
        let url = directory(projectID).appendingPathComponent(filename)
        do {
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw TourError.imageUnavailable }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.93] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw TourError.imageUnavailable }
            try write(project)
        } catch {
            try? files.removeItem(at: url)
            throw error
        }
        if let obsolete { try? files.removeItem(at: directory(projectID).appendingPathComponent(obsolete)) }
        return project
    }

    func toggleLink(projectID: UUID, from: UUID, to: UUID) throws -> TourProject {
        var project = try read(projectID)
        guard from != to, let i = project.rooms.firstIndex(where: { $0.id == from }),
              let j = project.rooms.firstIndex(where: { $0.id == to }) else { throw TourError.missingRoom }
        if project.rooms[i].links.contains(to) {
            project.rooms[i].links.removeAll { $0 == to }
            project.rooms[j].links.removeAll { $0 == from }
        } else {
            project.rooms[i].links.append(to)
            project.rooms[j].links.append(from)
        }
        try write(project)
        return project
    }

    func loadImage(projectID: UUID, room: TourRoom) throws -> CGImage {
        let url = directory(projectID).appendingPathComponent(room.image)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw TourError.imageUnavailable }
        return image
    }

    func export(_ id: UUID) throws -> URL {
        let project = try read(id)
        let tmp = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: tmp) }
        let stage = tmp.appendingPathComponent("Tour", isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: true)
        for name in ["tour.json"] + project.rooms.map(\.image) {
            try files.copyItem(at: directory(id).appendingPathComponent(name), to: stage.appendingPathComponent(name))
        }
        let zip = files.temporaryDirectory.appendingPathComponent("SweepSpike-\(UUID().uuidString).zip")
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: stage, options: .forUploading, error: &coordinationError) { archive in
            do { try files.copyItem(at: archive, to: zip) } catch { copyError = error }
        }
        if let error = coordinationError ?? copyError as NSError? { throw error }
        return zip
    }
}
