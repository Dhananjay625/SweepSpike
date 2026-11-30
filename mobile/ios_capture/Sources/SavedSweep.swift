import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import simd

struct SavedSweepSummary: Identifiable, Sendable {
    let id: UUID
    let savedAt: Date
    let coverage: Double
    let frameCount: Int
    /// Unreadable archive, listed only so the user can delete it.
    var isDamaged = false
    var address: String? = nil
}

struct SavedSweep: @unchecked Sendable {
    let id: UUID
    let frames: [CapturedFrame]
    let originYaw: Float
    let originPosition: SIMD3<Float>
    let result: PanoramaStitcher.Result
    let worldMap: Data?
    /// Where it was captured; nil keeps the archive's previous location.
    var location: SavedLocation? = nil
}

/// Where a sweep was captured. Stays on this phone: exported panoramas never carry it.
struct SavedLocation: Codable, Sendable, Equatable {
    let latitude: Double
    let longitude: Double
    /// Metres. Indoors GPS is typically 10-50 m: enough for the building, not the room.
    let accuracy: Double
    let address: String?
}

struct SavedSweepPreview: @unchecked Sendable {
    let id: UUID
    let result: PanoramaStitcher.Result
    let hasWorldMap: Bool
}

/// Each revision is complete before its atomic pointer is published. Failed saves
/// therefore leave the previous revision available, including its original frames.
actor SavedSweepStore {
    static let shared = SavedSweepStore()
    private let root: URL
    private let files = FileManager.default

    enum Failure: LocalizedError {
        case invalidArchive
        case imageEncoding

        var errorDescription: String? {
            switch self {
            case .invalidArchive: return "The saved sweep is incomplete or damaged. Its repair data could not be opened."
            case .imageEncoding: return "The panorama could not be saved as an image."
            }
        }
    }

    private struct FrameRecord: Codable {
        let width: Int
        let height: Int
        let transform: [Float]
        let intrinsics: [Float]
        let drift: Float
        let depthWidth: Int
        let depthHeight: Int
        let hasDepth: Bool
        let hasConfidence: Bool
    }

    private struct Manifest: Codable {
        let version: Int
        let id: UUID
        let savedAt: Date
        let originYaw: Float
        let originPosition: [Float]
        let coverage: Double
        let imageWidth: Int
        let imageHeight: Int
        let maskStride: Int?
        let hasWorldMap: Bool
        let frames: [FrameRecord]
        let location: SavedLocation?
    }

    init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SweepSpike/SavedSweeps", isDirectory: true)) {
        self.root = root
    }

    nonisolated static func jpegData(_ image: CGImage, sweepID: UUID?) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Failure.imageEncoding
        }
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.93]
        if let sweepID {
            properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifUserComment: "SweepSpike:" + sweepID.uuidString]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.imageEncoding }
        return data as Data
    }

    nonisolated static func sweepID(from source: CGImageSource) -> UUID? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let comment = exif[kCGImagePropertyExifUserComment] as? String,
              comment.hasPrefix("SweepSpike:") else { return nil }
        return UUID(uuidString: String(comment.dropFirst("SweepSpike:".count)))
    }

    func save(_ sweep: SavedSweep) throws {
        let result = sweep.result
        guard !sweep.frames.isEmpty, sweep.frames.count <= 1024,
              result.frameCount == sweep.frames.count,
              result.coverage.isFinite, (0...1).contains(result.coverage),
              sweep.originYaw.isFinite,
              [sweep.originPosition.x, sweep.originPosition.y, sweep.originPosition.z].allSatisfy(\.isFinite),
              (1...16384).contains(result.image.width), (1...8192).contains(result.image.height),
              result.image.width == 2 * result.image.height else { throw Failure.invalidArchive }
        var records: [FrameRecord] = []
        for frame in sweep.frames {
            let record = FrameRecord(width: frame.width, height: frame.height,
                transform: (0..<4).flatMap { column in (0..<4).map { frame.transform[column][$0] } },
                intrinsics: (0..<3).flatMap { column in (0..<3).map { frame.intrinsics[column][$0] } }, drift: frame.driftMeters,
                depthWidth: frame.depthWidth, depthHeight: frame.depthHeight,
                hasDepth: frame.depths != nil, hasConfidence: frame.depthConfidence != nil)
            try validate(record)
            guard frame.pixels.count == frame.width * frame.height * 4,
                  frame.depths.map({ $0.count == frame.depthWidth * frame.depthHeight }) ?? true,
                  frame.depthConfidence.map({ $0.count == frame.depthWidth * frame.depthHeight }) ?? true else {
                throw Failure.invalidArchive
            }
            records.append(record)
        }
        var maskData: Data?
        if let mask = result.missedAreas {
            guard mask.width == result.image.width, mask.height == result.image.height,
                  mask.bitsPerPixel == 1, mask.bitsPerComponent == 1,
                  mask.bytesPerRow >= (mask.width + 7) / 8,
                  mask.bytesPerRow <= mask.width,
                  let data = mask.dataProvider?.data,
                  CFDataGetLength(data) == mask.bytesPerRow * mask.height else { throw Failure.invalidArchive }
            maskData = data as Data
        }
        // A continuation finished without a GPS fix keeps the location the sweep already had.
        let location = sweep.location ?? (try? self.revision(sweep.id))?.1.location
        try validate(location)
        let directory = root.appendingPathComponent(sweep.id.uuidString, isDirectory: true)
        let revision = UUID().uuidString
        let stage = directory.appendingPathComponent(revision, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: true)
        excludeFromBackup()
        var committed = false
        defer { if !committed { try? files.removeItem(at: stage) } }
        for (index, frame) in sweep.frames.enumerated() {
            try Data(frame.pixels).write(to: stage.appendingPathComponent("\(index).rgba"))
            if let depth = frame.depths {
                try depth.withUnsafeBytes { try Data($0).write(to: stage.appendingPathComponent("\(index).depth")) }
            }
            if let confidence = frame.depthConfidence {
                try confidence.withUnsafeBytes { try Data($0).write(to: stage.appendingPathComponent("\(index).confidence")) }
            }
        }
        try Self.jpegData(result.image, sweepID: sweep.id).write(to: stage.appendingPathComponent("panorama.jpg"))
        try maskData?.write(to: stage.appendingPathComponent("missing.bits"))
        try sweep.worldMap?.write(to: stage.appendingPathComponent("worldmap"))
        let manifest = Manifest(version: 1, id: sweep.id, savedAt: Date(), originYaw: sweep.originYaw,
            originPosition: [sweep.originPosition.x, sweep.originPosition.y, sweep.originPosition.z],
            coverage: result.coverage, imageWidth: result.image.width, imageHeight: result.image.height,
            maskStride: result.missedAreas?.bytesPerRow, hasWorldMap: sweep.worldMap != nil, frames: records, location: location)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(manifest).write(to: stage.appendingPathComponent("manifest.plist"))
        try Data(revision.utf8).write(to: directory.appendingPathComponent("current"), options: .atomic)
        committed = true
        for previous in (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            where previous.lastPathComponent != revision && UUID(uuidString: previous.lastPathComponent) != nil {
            try? files.removeItem(at: previous)
        }
    }

    func list() throws -> [SavedSweepSummary] {
        guard files.fileExists(atPath: root.path) else { return [] }
        excludeFromBackup()
        return try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).compactMap { directory in
            guard let id = UUID(uuidString: directory.lastPathComponent),
                  files.fileExists(atPath: directory.appendingPathComponent("current").path) else { return nil }
            // One damaged archive must not hide the healthy ones.
            guard let manifest = try? revision(id).1 else {
                return SavedSweepSummary(id: id, savedAt: .distantPast, coverage: 0, frameCount: 0, isDamaged: true)
            }
            return SavedSweepSummary(id: id, savedAt: manifest.savedAt,
                                     coverage: manifest.coverage, frameCount: manifest.frames.count,
                                     address: manifest.location?.address)
        }.sorted { $0.savedAt > $1.savedAt }
    }

    func delete(_ id: UUID) throws {
        let directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        guard files.fileExists(atPath: directory.path) else { return }
        try files.removeItem(at: directory)
    }

    /// Raw frames cost hundreds of MB per sweep; panoramas worth keeping go to Photos.
    /// Best effort: failing to mark the folder must not cost the user their repair data.
    private func excludeFromBackup() {
        var url = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    func load(_ id: UUID) throws -> SavedSweep {
        let (directory, manifest) = try revision(id)
        let frames = try manifest.frames.enumerated().map { index, record in
            try frame(index, record, in: directory)
        }
        let preview = try preview(directory: directory, manifest: manifest)
        let worldMap = manifest.hasWorldMap ? try Data(contentsOf: directory.appendingPathComponent("worldmap")) : nil
        return SavedSweep(id: id, frames: frames, originYaw: manifest.originYaw,
            originPosition: SIMD3(manifest.originPosition), result: preview.result, worldMap: worldMap,
            location: manifest.location)
    }

    /// Streams frames one at a time, so a 240-photo sweep is never in memory at once.
    func roomModel(_ id: UUID) throws -> RoomModel? {
        let (directory, manifest) = try revision(id)
        var builder = RoomModelBuilder(originYaw: manifest.originYaw, originPosition: SIMD3(manifest.originPosition))
        for (index, record) in manifest.frames.enumerated() where record.hasDepth {
            builder.add(try frame(index, record, in: directory))
        }
        return builder.build()
    }

    /// Building alignment sits beside the revisions, so re-saving frames never rewrites it.
    func placement(_ id: UUID) throws -> BuildingPlacement? {
        let url = sidecar(id, "placement.json")
        guard files.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard data.count <= 4096 else { throw Failure.invalidArchive }
        let placement = try JSONDecoder().decode(BuildingPlacement.self, from: data)
        guard placement.isValid else { throw Failure.invalidArchive }
        return placement
    }

    func savePlacement(_ placement: BuildingPlacement, for id: UUID) throws {
        guard placement.isValid,
              files.fileExists(atPath: root.appendingPathComponent(id.uuidString).path) else { throw Failure.invalidArchive }
        try JSONEncoder().encode(placement).write(to: sidecar(id, "placement.json"), options: .atomic)
    }

    /// Overpass outlines cached after the first fetch: the building reopens offline and the
    /// public servers are asked once per sweep.
    func buildingData(_ id: UUID) throws -> Data? {
        let url = sidecar(id, "buildings.json")
        guard files.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard data.count <= OverpassQuery.maxResponseBytes else { throw Failure.invalidArchive }
        return data
    }

    func saveBuildingData(_ data: Data, for id: UUID) throws {
        guard data.count <= OverpassQuery.maxResponseBytes,
              files.fileExists(atPath: root.appendingPathComponent(id.uuidString).path) else { throw Failure.invalidArchive }
        try data.write(to: sidecar(id, "buildings.json"), options: .atomic)
    }

    private func sidecar(_ id: UUID, _ name: String) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true).appendingPathComponent(name)
    }

    func location(_ id: UUID) throws -> SavedLocation? {
        try revision(id).1.location
    }

    private func frame(_ index: Int, _ record: FrameRecord, in directory: URL) throws -> CapturedFrame {
        try validate(record)
        let rgba = try read(directory.appendingPathComponent("\(index).rgba"), count: record.width * record.height * 4)
        let depthCount = record.depthWidth * record.depthHeight
        return CapturedFrame(width: record.width, height: record.height, pixels: Array(rgba),
            transform: simd_float4x4(columns: (SIMD4(record.transform[0..<4]), SIMD4(record.transform[4..<8]),
                SIMD4(record.transform[8..<12]), SIMD4(record.transform[12..<16]))),
            intrinsics: simd_float3x3(columns: (SIMD3(record.intrinsics[0..<3]), SIMD3(record.intrinsics[3..<6]),
                SIMD3(record.intrinsics[6..<9]))), driftMeters: record.drift,
            depths: record.hasDepth ? try floats(directory.appendingPathComponent("\(index).depth"), count: depthCount) : nil,
            depthWidth: record.depthWidth, depthHeight: record.depthHeight,
            depthConfidence: record.hasConfidence ? try floats(directory.appendingPathComponent("\(index).confidence"), count: depthCount) : nil)
    }

    func loadPreview(_ id: UUID) throws -> SavedSweepPreview {
        let (directory, manifest) = try revision(id)
        return try preview(directory: directory, manifest: manifest)
    }

    private func preview(directory: URL, manifest: Manifest) throws -> SavedSweepPreview {
        guard let source = CGImageSourceCreateWithURL(directory.appendingPathComponent("panorama.jpg") as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == manifest.imageWidth, image.height == manifest.imageHeight else { throw Failure.invalidArchive }
        var mask: CGImage?
        if let stride = manifest.maskStride {
            guard stride >= (image.width + 7) / 8, stride <= image.width else { throw Failure.invalidArchive }
            let bits = try read(directory.appendingPathComponent("missing.bits"), count: stride * image.height)
            guard let provider = CGDataProvider(data: bits as CFData),
                  let restored = CGImage(width: image.width, height: image.height, bitsPerComponent: 1, bitsPerPixel: 1,
                    bytesPerRow: stride, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw Failure.invalidArchive }
            mask = restored
        }
        return SavedSweepPreview(id: manifest.id, result: PanoramaStitcher.Result(image: image,
            coverage: manifest.coverage, frameCount: manifest.frames.count, missedAreas: mask),
            hasWorldMap: manifest.hasWorldMap)
    }

    private func revision(_ id: UUID) throws -> (URL, Manifest) {
        let directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        let pointer = try String(contentsOf: directory.appendingPathComponent("current"), encoding: .utf8)
        guard let generation = UUID(uuidString: pointer) else { throw Failure.invalidArchive }
        let revision = directory.appendingPathComponent(generation.uuidString, isDirectory: true)
        let data = try Data(contentsOf: revision.appendingPathComponent("manifest.plist"))
        guard data.count <= 4 * 1024 * 1024 else { throw Failure.invalidArchive }
        let manifest = try PropertyListDecoder().decode(Manifest.self, from: data)
        guard manifest.version == 1, manifest.id == id, !manifest.frames.isEmpty, manifest.frames.count <= 1024,
              manifest.originPosition.count == 3, manifest.originPosition.allSatisfy(\.isFinite),
              manifest.originYaw.isFinite, manifest.coverage.isFinite, (0...1).contains(manifest.coverage),
              manifest.savedAt.timeIntervalSince1970.isFinite,
              (1...16384).contains(manifest.imageWidth), (1...8192).contains(manifest.imageHeight),
              manifest.imageWidth == 2 * manifest.imageHeight else { throw Failure.invalidArchive }
        try validate(manifest.location)
        return (revision, manifest)
    }

    private func validate(_ frame: FrameRecord) throws {
        guard (1...8192).contains(frame.width), (1...8192).contains(frame.height),
              frame.transform.count == 16, frame.transform.allSatisfy(\.isFinite),
              frame.intrinsics.count == 9, frame.intrinsics.allSatisfy(\.isFinite),
              frame.intrinsics[0] > 0, frame.intrinsics[4] > 0,
              frame.drift.isFinite, frame.drift >= 0,
              (0...8192).contains(frame.depthWidth), (0...8192).contains(frame.depthHeight),
              !frame.hasConfidence || frame.hasDepth,
              frame.hasDepth ? frame.depthWidth > 0 && frame.depthHeight > 0 : frame.depthWidth == 0 && frame.depthHeight == 0 else {
            throw Failure.invalidArchive
        }
    }

    private func validate(_ location: SavedLocation?) throws {
        guard let location else { return }
        guard (-90...90).contains(location.latitude), (-180...180).contains(location.longitude),
              location.accuracy.isFinite, location.accuracy >= 0,
              (location.address?.count ?? 0) <= 500 else { throw Failure.invalidArchive }
    }

    private func read(_ url: URL, count: Int) throws -> Data {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count == count else { throw Failure.invalidArchive }
        return data
    }

    private func floats(_ url: URL, count: Int) throws -> [Float] {
        let data = try read(url, count: count * MemoryLayout<Float>.size)
        return data.withUnsafeBytes { bytes in
            (0..<count).map { bytes.loadUnaligned(fromByteOffset: $0 * MemoryLayout<Float>.size, as: Float.self) }
        }
    }
}
