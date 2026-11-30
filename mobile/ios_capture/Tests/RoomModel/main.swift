import CoreGraphics
import Foundation
import simd

// A 4 m x 3 m room, 2.5 m tall, scanned from its centre with the phone 1.4 m above the floor.
let halfX: Float = 2, halfZ: Float = 1.5, floorY: Float = -1.4, ceilingY: Float = 1.1
// A LiDAR-like depth map: half the photo resolution, ~65 degrees across.
let width = 256, height = 192, depthWidth = 128, depthHeight = 96
let intrinsics = simd_float3x3(columns: (SIMD3(200, 0, 0), SIMD3(0, 200, 0), SIMD3(128, 96, 1)))

func pose(yaw: Float, at position: SIMD3<Float> = .zero) -> simd_float4x4 {
    let c = cos(yaw), s = sin(yaw)
    return simd_float4x4(columns: (SIMD4(c, 0, -s, 0), SIMD4(0, 1, 0, 0), SIMD4(s, 0, c, 0),
                                   SIMD4(position, 1)))
}

func cameraRay(column: Int, row: Int) -> SIMD3<Float> {
    let u = (Float(column) + 0.5) * Float(width) / Float(depthWidth)
    let v = (Float(row) + 0.5) * Float(height) / Float(depthHeight)
    return SIMD3((u - 128) / 200, -(v - 96) / 200, -1)
}

/// What the LiDAR reports: distance along the viewing axis to the first surface of the room.
func roomFrame(yaw: Float, confidence: Float = 2) -> CapturedFrame {
    let camera = pose(yaw: yaw)
    var depths: [Float] = []
    for row in 0..<depthHeight {
        for column in 0..<depthWidth {
            let ray = camera * SIMD4(cameraRay(column: column, row: row), 0)
            var t = Float.infinity
            if ray.x != 0 { t = min(t, halfX / abs(ray.x)) }
            if ray.z != 0 { t = min(t, halfZ / abs(ray.z)) }
            if ray.y > 0 { t = min(t, ceilingY / ray.y) }
            if ray.y < 0 { t = min(t, floorY / ray.y) }
            depths.append(t)
        }
    }
    return CapturedFrame(width: width, height: height, pixels: Array(repeating: 200, count: width * height * 4),
        transform: camera, intrinsics: intrinsics, depths: depths, depthWidth: depthWidth,
        depthHeight: depthHeight, depthConfidence: Array(repeating: confidence, count: depths.count))
}

func shade(_ image: CGImage, _ pixel: (x: Int, y: Int)) -> UInt8 {
    let bytes = CFDataGetBytePtr(image.dataProvider!.data!)!
    return bytes[pixel.y * image.bytesPerRow + pixel.x * 4]
}

// Back-projection lands every point on the room's real surfaces.
var builder = RoomModelBuilder(originYaw: 0, originPosition: .zero)
for step in 0..<24 { builder.add(roomFrame(yaw: Float(step) * .pi / 12)) }
let model = builder.build()!
precondition(model.points.count > 100 && model.points.count == model.colors.count)
for point in model.points {
    let onSurface = abs(abs(point.x) - halfX) < 0.04 || abs(abs(point.z) - halfZ) < 0.04
        || abs(point.y - floorY) < 0.04 || abs(point.y - ceilingY) < 0.04
    precondition(onSurface, "Back-projected point \(point) is not on a wall, floor or ceiling")
}
precondition(model.colors.allSatisfy { abs($0.x - 200 / 255) < 0.001 }, "Points must take the photo's colour")

// The floor plan draws walls where they are, open floor as empty, and the start direction up.
let plan = model.floorPlan!
precondition(shade(plan.image, plan.pixel(SIMD3(halfX, 0, 0.5))) < 100, "Right wall missing from floor plan")
precondition(shade(plan.image, plan.pixel(SIMD3(-0.5, 0, -halfZ))) < 100, "Far wall missing from floor plan")
precondition(shade(plan.image, plan.pixel(SIMD3(0.5, 0, 0.75))) > 200, "Open floor drawn as a wall")
precondition(plan.pixel(SIMD3(0, 0, -halfZ)).y < plan.pixel(.zero).y, "The direction faced at the start must point up")
precondition(plan.pixel(SIMD3(halfX, 0, 0)).x > plan.pixel(.zero).x, "Right must stay right")

// Low-confidence LiDAR pixels (edges, glass) are noise, not geometry.
var noisy = RoomModelBuilder(originYaw: 0, originPosition: .zero)
noisy.add(roomFrame(yaw: 0, confidence: 0))
precondition(noisy.build() == nil)

// Points are local to the capture spot, with the start direction as -z, wherever the sweep began.
let start: Float = 0.7, spot = SIMD3<Float>(1, 0.5, -2)
var flat = RoomModelBuilder(originYaw: start, originPosition: spot)
flat.add(CapturedFrame(width: width, height: height, pixels: Array(repeating: 90, count: width * height * 4),
    transform: pose(yaw: -start, at: spot), intrinsics: intrinsics,
    depths: Array(repeating: 2, count: depthWidth * depthHeight), depthWidth: depthWidth, depthHeight: depthHeight))
let wall = flat.build()!.points
precondition(wall.allSatisfy { abs($0.z + 2) < 0.03 }, "A wall 2 m ahead must sit at local z = -2")
precondition(abs(wall.map(\.x).reduce(0, +) / Float(wall.count)) < 0.1, "The view must be centred straight ahead")

// Depth is recorded for the room model only; the stitcher must see exactly the run-6 input.
let deep = roomFrame(yaw: 0)
let plain = CapturedFrame(width: width, height: height, pixels: deep.pixels, transform: deep.transform,
                          intrinsics: deep.intrinsics)
let stripped = PanoramaStitcher.stitch(frames: [deep.withoutDepth], originYaw: 0, originPosition: .zero,
                                       width: 64, height: 32)!
let reference = PanoramaStitcher.stitch(frames: [plain], originYaw: 0, originPosition: .zero, width: 64, height: 32)!
precondition(stripped.image.dataProvider!.data! as Data == reference.image.dataProvider!.data! as Data,
             "Stripping depth must give a byte-identical stitch")

print("PASS: LiDAR back-projection onto room surfaces, photo colours, floor plan walls/open floor/orientation, confidence filter, capture-local frame, byte-identical depth-free stitch.")
