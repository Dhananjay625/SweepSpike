import CoreGraphics
import Foundation
import ImageIO
import simd

@main
struct SavedSweepTest {
    static func main() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("SweepSavedTest-" + UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let store = SavedSweepStore(root: root)
        let initialList = try await store.list()
        precondition(initialList.isEmpty)
        let id = UUID()
        var pose = matrix_identity_float4x4
        pose.columns.3 = SIMD4(1, 2, 3, 1)
        let intrinsics = simd_float3x3(columns: (SIMD3(10, 0, 0), SIMD3(0, 12, 0), SIMD3(4, 4, 1)))
        let frame = CapturedFrame(width: 8, height: 8, pixels: (0..<(8 * 8 * 4)).map { UInt8($0 % 256) },
            transform: pose, intrinsics: intrinsics, driftMeters: 0.03,
            depths: [1, 2, 3, 4], depthWidth: 2, depthHeight: 2, depthConfidence: [1, 0.5, 0, 1])
        let result = PanoramaStitcher.stitch(frames: [frame], originYaw: 0.5,
            originPosition: SIMD3(1, 2, 3), width: 34, height: 17)!
        let map = Data([0, 1, 2, 3, 4])
        let original = SavedSweep(id: id, frames: [frame], originYaw: 0.5,
            originPosition: SIMD3(1, 2, 3), result: result, worldMap: map)
        try await store.save(original)
        let reopened = SavedSweepStore(root: root)
        let restored = try await reopened.load(id)
        precondition(restored.id == id && restored.frames.count == 1)
        precondition(restored.originYaw == 0.5 && restored.originPosition == SIMD3(1, 2, 3))
        precondition(restored.frames[0].pixels == frame.pixels)
        precondition(restored.frames[0].transform == frame.transform && restored.frames[0].intrinsics == frame.intrinsics)
        precondition(restored.frames[0].driftMeters == frame.driftMeters)
        precondition(restored.frames[0].depths == frame.depths && restored.frames[0].depthConfidence == frame.depthConfidence)
        precondition(restored.worldMap == map && restored.result.coverage == result.coverage)
        precondition(restored.result.frameCount == result.frameCount)
        precondition(restored.result.missedAreas!.bytesPerRow == result.missedAreas!.bytesPerRow)
        precondition(restored.result.missedAreas!.dataProvider!.data! as Data == result.missedAreas!.dataProvider!.data! as Data)
        let preview = try await reopened.loadPreview(id)
        precondition(preview.id == id && preview.hasWorldMap)
        precondition(preview.result.coverage == result.coverage && preview.result.frameCount == result.frameCount)
        precondition(preview.result.image.width == result.image.width && preview.result.image.height == result.image.height)
        precondition(preview.result.missedAreas!.dataProvider!.data! as Data == result.missedAreas!.dataProvider!.data! as Data)
        let listed = try await reopened.list()
        precondition(listed.count == 1 && listed[0].id == id && listed[0].frameCount == 1)

        let jpeg = try SavedSweepStore.jpegData(result.image, sweepID: id)
        let source = CGImageSourceCreateWithData(jpeg as CFData, nil)!
        precondition(SavedSweepStore.sweepID(from: source) == id)
        let plain = try SavedSweepStore.jpegData(result.image, sweepID: nil)
        precondition(SavedSweepStore.sweepID(from: CGImageSourceCreateWithData(plain as CFData, nil)!) == nil)

        let withoutMap = SavedSweep(id: id, frames: [frame], originYaw: 0.75,
            originPosition: .zero, result: result, worldMap: nil)
        try await store.save(withoutMap)
        let updated = try await reopened.load(id)
        precondition(updated.originYaw == 0.75 && updated.worldMap == nil)
        let updatedPreview = try await reopened.loadPreview(id)
        precondition(!updatedPreview.hasWorldMap)
        let updatedList = try await reopened.list()
        precondition(updatedList.count == 1)
        let directory = root.appendingPathComponent(id.uuidString)
        let committed = try String(contentsOf: directory.appendingPathComponent("current"), encoding: .utf8)
        let revisions = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
        precondition(revisions.count == 1)
        do {
            try await store.save(SavedSweep(id: id, frames: [], originYaw: 0, originPosition: .zero, result: result, worldMap: nil))
            fatalError("Empty source frames accepted")
        } catch SavedSweepStore.Failure.invalidArchive {}
        let afterFailure = try await store.load(id)
        precondition(afterFailure.originYaw == 0.75)
        let pointerAfterFailure = try String(contentsOf: directory.appendingPathComponent("current"), encoding: .utf8)
        precondition(pointerAfterFailure == committed)
        var invalidFrame = frame
        invalidFrame.driftMeters = .nan
        do {
            try await store.save(SavedSweep(id: UUID(), frames: [invalidFrame], originYaw: 0,
                originPosition: .zero, result: result, worldMap: nil))
            fatalError("Nonfinite geometry accepted")
        } catch SavedSweepStore.Failure.invalidArchive {}

        let revision = directory.appendingPathComponent(committed)
        let pixelURL = revision.appendingPathComponent("0.rgba")
        try Data([1, 2]).write(to: pixelURL)
        let lazyPreview = try await SavedSweepStore(root: root).loadPreview(id)
        precondition(lazyPreview.result.coverage == result.coverage)
        precondition(lazyPreview.result.missedAreas!.dataProvider!.data! as Data == result.missedAreas!.dataProvider!.data! as Data)
        do {
            _ = try await store.load(id)
            fatalError("Truncated pixels accepted")
        } catch SavedSweepStore.Failure.invalidArchive {}
        try files.removeItem(at: pixelURL)
        let previewWithoutFrames = try await SavedSweepStore(root: root).loadPreview(id)
        precondition(previewWithoutFrames.result.frameCount == 1)
        do {
            _ = try await store.load(id)
            fatalError("Missing frame accepted by full load")
        } catch {}
        try Data(frame.pixels).write(to: pixelURL)
        try Data("../../outside".utf8).write(to: directory.appendingPathComponent("current"))
        do {
            _ = try await store.load(id)
            fatalError("Traversal generation accepted")
        } catch SavedSweepStore.Failure.invalidArchive {}
        try Data(committed.utf8).write(to: directory.appendingPathComponent("current"))
        try files.removeItem(at: revision.appendingPathComponent("missing.bits"))
        do {
            _ = try await store.load(id)
            fatalError("Missing mask accepted")
        } catch {}

        // Exercise the actual persisted repair boundary: a fresh actor supplies the
        // old frames, then a new exposure is stitched and committed to the same ID.
        let repairID = UUID()
        let camera = simd_float3x3(SIMD3(44, 0, 0), SIMD3(0, 44, 0), SIMD3(32, 32, 1))
        let near = CapturedFrame(width: 64, height: 64, pixels: Array(repeating: 180, count: 64 * 64 * 4),
                                 transform: matrix_identity_float4x4, intrinsics: camera)
        let partial = PanoramaStitcher.stitch(frames: [near], originYaw: 0, originPosition: .zero,
                                              width: 258, height: 129)!
        try await store.save(SavedSweep(id: repairID, frames: [near], originYaw: 0, originPosition: .zero,
                                        result: partial, worldMap: map))
        let reopenedPartial = try await SavedSweepStore(root: root).load(repairID)
        var opposite = matrix_identity_float4x4
        opposite.columns.0.x = -1
        opposite.columns.2.z = -1
        let far = CapturedFrame(width: 64, height: 64, pixels: Array(repeating: 200, count: 64 * 64 * 4),
                                transform: opposite, intrinsics: camera)
        let combinedFrames = reopenedPartial.frames + [far]
        let stitched = PanoramaStitcher.stitch(frames: combinedFrames, originYaw: reopenedPartial.originYaw,
            originPosition: reopenedPartial.originPosition, width: 258, height: 129)!
        try await store.save(SavedSweep(id: repairID, frames: combinedFrames, originYaw: reopenedPartial.originYaw,
            originPosition: reopenedPartial.originPosition, result: stitched, worldMap: reopenedPartial.worldMap))
        let repaired = try await SavedSweepStore(root: root).load(repairID)
        precondition(repaired.id == repairID && repaired.frames.count == 2 && repaired.result.frameCount == 2)
        precondition(repaired.result.coverage > reopenedPartial.result.coverage)
        func missed(_ result: PanoramaStitcher.Result, _ x: Int, _ y: Int) -> Bool {
            let mask = result.missedAreas!
            let bytes = mask.dataProvider!.data!
            return CFDataGetBytePtr(bytes)![y * mask.bytesPerRow + x / 8] & (0x80 >> (x % 8)) != 0
        }
        var recoveredPixels = 0
        for y in 0..<129 {
            for x in 0..<258 {
                let wasMissed = missed(reopenedPartial.result, x, y)
                let stillMissed = missed(repaired.result, x, y)
                if !wasMissed { precondition(!stillMissed, "Repair removed previously captured coverage") }
                if wasMissed && !stillMissed { recoveredPixels += 1 }
            }
        }
        precondition(recoveredPixels > 0)
        precondition(missed(reopenedPartial.result, 0, 64) && !missed(repaired.result, 0, 64))
        precondition(missed(repaired.result, 129, 0), "Unseen ceiling must remain flagged")

        // One unreadable archive must not hide the healthy ones, and must stay deletable.
        let damagedID = UUID()
        let damagedDirectory = root.appendingPathComponent(damagedID.uuidString)
        try files.createDirectory(at: damagedDirectory, withIntermediateDirectories: true)
        try Data("not a revision".utf8).write(to: damagedDirectory.appendingPathComponent("current"))
        let withDamaged = try await store.list()
        precondition(withDamaged.count == 3, "A damaged archive hid the healthy saved sweeps")
        precondition(withDamaged.filter(\.isDamaged).map(\.id) == [damagedID])
        precondition(withDamaged.last?.id == damagedID, "Damaged archives sort after real sweeps")

        try await store.delete(damagedID)
        try await store.delete(repairID)
        try await store.delete(repairID)
        precondition(!files.fileExists(atPath: damagedDirectory.path))
        let afterDelete = try await store.list()
        precondition(afterDelete.map(\.id) == [id], "Delete removed the wrong sweep")

        let backup = try URL(fileURLWithPath: root.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        precondition(backup.isExcludedFromBackup == true, "Raw sweep frames must stay out of device backups")

        // Room model streams frames; only medium/high-confidence depth pixels become points.
        let roomPoints = try await store.roomModel(id)
        precondition(roomPoints?.points.isEmpty == false, "Saved LiDAR depth must produce a room model")
        let flatID = UUID()
        try await store.save(SavedSweep(id: flatID, frames: [CapturedFrame(width: 8, height: 8, pixels: frame.pixels,
            transform: pose, intrinsics: intrinsics)], originYaw: 0, originPosition: .zero, result: result, worldMap: nil))
        let flatModel = try await store.roomModel(flatID)
        precondition(flatModel == nil, "A sweep without LiDAR depth has no room model")

        // Location is stored with the sweep, kept when a later save has no fix, and validated.
        let placeID = UUID()
        let place = SavedLocation(latitude: 51.5, longitude: -0.12, accuracy: 25, address: "Example Hall, Testville")
        try await store.save(SavedSweep(id: placeID, frames: [frame], originYaw: 0, originPosition: .zero,
                                        result: result, worldMap: nil, location: place))
        let tagged = try await store.location(placeID)
        let listedPlace = try await store.list().first { $0.id == placeID }
        precondition(tagged == place && listedPlace?.address == place.address)
        try await store.save(SavedSweep(id: placeID, frames: [frame], originYaw: 0, originPosition: .zero,
                                        result: result, worldMap: nil))
        let kept = try await store.location(placeID)
        precondition(kept == place, "A continuation without a GPS fix lost the location")
        let legacy = try await store.location(id)
        precondition(legacy == nil, "Archives saved before tagging must still open")
        do {
            try await store.save(SavedSweep(id: UUID(), frames: [frame], originYaw: 0, originPosition: .zero, result: result,
                worldMap: nil, location: SavedLocation(latitude: .nan, longitude: 0, accuracy: 5, address: nil)))
            fatalError("Invalid location accepted")
        } catch SavedSweepStore.Failure.invalidArchive {}
        // Building alignment lives beside the sweep: survives later saves, goes with delete.
        let aligned = BuildingPlacement(buildingID: 42, rotation: 0.3, offsetX: 1.5, offsetZ: -2, floor: 3)
        let unaligned = try await store.placement(placeID)
        precondition(unaligned == nil)
        try await store.savePlacement(aligned, for: placeID)
        try await store.save(SavedSweep(id: placeID, frames: [frame], originYaw: 0, originPosition: .zero,
                                        result: result, worldMap: nil))
        let reloaded = try await store.placement(placeID)
        precondition(reloaded == aligned, "A later save dropped the building alignment")
        do {
            try await store.savePlacement(BuildingPlacement(buildingID: 1, rotation: .infinity, offsetX: 0,
                                                            offsetZ: 0, floor: 0), for: placeID)
            fatalError("Invalid placement accepted")
        } catch SavedSweepStore.Failure.invalidArchive {}
        do {
            try await store.savePlacement(aligned, for: UUID())
            fatalError("Placement saved for a sweep that does not exist")
        } catch SavedSweepStore.Failure.invalidArchive {}
        // Building outlines are cached after the first fetch, so reopening works offline.
        let noCache = try await store.buildingData(placeID)
        precondition(noCache == nil)
        let outlines = Data(#"{"elements":[]}"#.utf8)
        try await store.saveBuildingData(outlines, for: placeID)
        let cached = try await store.buildingData(placeID)
        precondition(cached == outlines)
        do {
            try await store.saveBuildingData(Data(count: OverpassQuery.maxResponseBytes + 1), for: placeID)
            fatalError("Oversized building cache accepted")
        } catch SavedSweepStore.Failure.invalidArchive {}
        try await store.delete(placeID)
        let afterDeletion = try await store.placement(placeID)
        let cacheAfterDeletion = try await store.buildingData(placeID)
        precondition(afterDeletion == nil && cacheAfterDeletion == nil)

        let exported = try SavedSweepStore.jpegData(result.image, sweepID: placeID)
        precondition(!String(decoding: exported, as: UTF8.self).contains("Testville"),
                     "Exported panoramas must never carry the location")
        print("PASS: saved sweep frames/depth/mask/map round-trip, Photos UUID, update/reopen/list, invalid save rollback, corrupt/missing files and traversal rejection; persisted rescan/restitch increases coverage and preserves capture provenance; damaged archives listed without blocking; delete; backup exclusion; streamed room model; location stored, preserved, validated and never exported; building placement and outline cache")
    }
}
