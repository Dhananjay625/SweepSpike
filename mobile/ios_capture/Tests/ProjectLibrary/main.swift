import Foundation
import CoreGraphics

@main
struct ProjectLibraryTest {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TourLibrary(root: root)
        let project = try await store.create(name: "Flat")
        let context = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let first = try await store.saveRoom(context.makeImage()!, projectID: project.id, name: "Kitchen", replacing: nil)
        let second = try await store.saveRoom(context.makeImage()!, projectID: project.id, name: "Hall", replacing: nil)
        let kitchen = first.rooms[0], hall = second.rooms[1]
        _ = try await store.toggleLink(projectID: project.id, from: kitchen.id, to: hall.id)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
        let replacement = try await store.saveRoom(context.makeImage()!, projectID: project.id, name: "", replacing: kitchen.id)
        let reopened = TourLibrary(root: root)
        let projects = try await reopened.list()
        let rooms = projects[0].rooms
        precondition(rooms.count == 2 && rooms[0].name == "Kitchen" && rooms[0].id == kitchen.id)
        precondition(rooms[0].image != kitchen.image && rooms[1].image == hall.image)
        precondition(rooms[0].links == [hall.id] && rooms[1].links == [kitchen.id])
        let decoded = try await reopened.loadImage(projectID: project.id, room: rooms[0])
        precondition(decoded.width == 64)
        let archive = try await reopened.export(project.id)
        defer { try? FileManager.default.removeItem(at: archive) }
        let destination = root.appendingPathComponent("Unpacked")
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-q", archive.path, "-d", destination.path]
        try unzip.run()
        unzip.waitUntilExit()
        precondition(unzip.terminationStatus == 0)
        let entries = FileManager.default.enumerator(at: destination, includingPropertiesForKeys: nil)!
        let urls = entries.compactMap { $0 as? URL }
        let manifest = urls.first { $0.lastPathComponent == "tour.json" }!
        let exported = try JSONDecoder().decode(TourProject.self, from: Data(contentsOf: manifest))
        precondition(exported.rooms.map(\.image) == replacement.rooms.map(\.image))
        for room in exported.rooms {
            precondition(FileManager.default.fileExists(atPath: manifest.deletingLastPathComponent().appendingPathComponent(room.image).path))
        }
        precondition(!urls.contains { $0.lastPathComponent == kitchen.image })
        print("PASS: create, save, link, replace, reopen, view, ZIP manifest and referenced images")
    }
}
