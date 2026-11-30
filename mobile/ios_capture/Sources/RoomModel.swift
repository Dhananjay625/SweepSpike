import CoreGraphics
import Foundation
import simd

/// A sweep's LiDAR depth as coloured points and a top-down floor plan.
///
/// Coordinates are local to the capture spot, in metres: +y up, -z the direction the user
/// faced when the sweep began. The AR session is gravity-aligned but has no compass, so
/// "the way you started" is the only stable notion of up for the plan.
struct RoomModel: @unchecked Sendable {
    let points: [SIMD3<Float>]
    let colors: [SIMD3<Float>]
    let floorPlan: FloorPlan?
}

/// Back-projects each frame's depth map through its pose and merges the points into voxels,
/// so overlapping frames do not pile duplicates onto the same wall.
struct RoomModelBuilder {
    static let voxelSize: Float = 0.02
    /// Nearer is the user's own hand; ARKit LiDAR is unreliable beyond about 5 m.
    static let depthRange: ClosedRange<Float> = 0.2...5
    /// ARKit confidence is 0 low, 1 medium, 2 high. Low is mostly edges and glass.
    static let minimumConfidence: Float = 1
    /// Every second depth pixel is still finer than a voxel at room distances.
    static let pixelStep = 2
    static let maxPoints = 600_000

    private struct Voxel {
        var position: SIMD3<Float>
        var color: SIMD3<Float>
        var count: Float
    }

    private let originYaw: Float
    private let origin: SIMD3<Float>
    private var voxels: [SIMD3<Int32>: Voxel] = [:]

    init(originYaw: Float, originPosition: SIMD3<Float>) {
        self.originYaw = originYaw
        origin = originPosition
    }

    mutating func add(_ frame: CapturedFrame) {
        guard let depths = frame.depths, frame.depthWidth > 0, frame.depthHeight > 0,
              depths.count == frame.depthWidth * frame.depthHeight,
              frame.pixels.count == frame.width * frame.height * 4 else { return }
        let confidence = frame.depthConfidence?.count == depths.count ? frame.depthConfidence : nil
        let scaleX = Float(frame.width) / Float(frame.depthWidth)
        let scaleY = Float(frame.height) / Float(frame.depthHeight)
        let fx = frame.intrinsics[0][0], fy = frame.intrinsics[1][1]
        let cx = frame.intrinsics[2][0], cy = frame.intrinsics[2][1]
        for row in stride(from: 0, to: frame.depthHeight, by: Self.pixelStep) {
            for column in stride(from: 0, to: frame.depthWidth, by: Self.pixelStep) {
                let index = row * frame.depthWidth + column
                let depth = depths[index]
                guard Self.depthRange.contains(depth),
                      (confidence?[index] ?? Self.minimumConfidence) >= Self.minimumConfidence else { continue }
                // Depth-pixel centre in stored-image pixels: both maps share one field of view.
                let u = (Float(column) + 0.5) * scaleX, v = (Float(row) + 0.5) * scaleY
                let world = frame.transform * SIMD4((u - cx) / fx * depth, -(v - cy) / fy * depth, -depth, 1)
                let local = SweepFrame.toLocal(SIMD3(world.x, world.y, world.z) - origin, originYaw: originYaw)
                guard local.x.isFinite, local.y.isFinite, local.z.isFinite else { continue }
                let pixel = (min(frame.height - 1, Int(v)) * frame.width + min(frame.width - 1, Int(u))) * 4
                let color = SIMD3(Float(frame.pixels[pixel]), Float(frame.pixels[pixel + 1]),
                                  Float(frame.pixels[pixel + 2])) / 255
                let key = SIMD3<Int32>(local / Self.voxelSize, rounding: .down)
                if var voxel = voxels[key] {
                    voxel.position += local
                    voxel.color += color
                    voxel.count += 1
                    voxels[key] = voxel
                } else if voxels.count < Self.maxPoints {
                    voxels[key] = Voxel(position: local, color: color, count: 1)
                }
            }
        }
    }

    /// nil when no frame carried usable depth, e.g. sweeps captured before LiDAR was recorded.
    func build() -> RoomModel? {
        guard !voxels.isEmpty else { return nil }
        let merged = voxels.values.map { ($0.position / $0.count, $0.color / $0.count) }
        let points = merged.map(\.0)
        return RoomModel(points: points, colors: merged.map(\.1), floorPlan: FloorPlan(points: points))
    }
}

/// Top-down plan: a horizontal slice through the walls at 2 cm per pixel, with a 1 m grid.
struct FloorPlan: @unchecked Sendable {
    /// Architectural plans cut about 1.2 m above the floor. Measured from the phone (held
    /// ~1.4 m up), this band keeps walls and furniture even when the floor was never scanned.
    static let slice: ClosedRange<Float> = -0.9...0.3
    static let pixelsPerMeter: Float = 50
    static let maxDimension: Float = 2048
    static let margin: Float = 30
    /// A wall seen from above stacks many points; stray reflections do not.
    static let wallThreshold = 3

    let image: CGImage
    private let minX: Float
    private let minZ: Float
    private let scale: Float

    /// Image pixel for a local point; row 0 is the top, toward the start direction.
    func pixel(_ local: SIMD3<Float>) -> (x: Int, y: Int) {
        (Self.cell(local.x, minX, scale), Self.cell(local.z, minZ, scale))
    }

    private static func cell(_ value: Float, _ lower: Float, _ scale: Float) -> Int {
        Int(((value - lower) * scale + margin).rounded(.down))
    }

    init?(points: [SIMD3<Float>]) {
        let slice = points.filter { Self.slice.contains($0.y) }
        guard slice.count >= 20 else { return nil }
        // Ignore the outer 1% (reflections through windows); always include the capture spot.
        func bounds(_ values: [Float]) -> (Float, Float) {
            let sorted = values.sorted(), trim = sorted.count / 100
            return (min(sorted[trim], 0), max(sorted[sorted.count - 1 - trim], 0))
        }
        let (minX, maxX) = bounds(slice.map(\.x))
        let (minZ, maxZ) = bounds(slice.map(\.z))
        let scale = min(Self.pixelsPerMeter, (Self.maxDimension - 2 * Self.margin) / max(maxX - minX, maxZ - minZ, 0.5))
        let width = Self.cell(maxX, minX, scale) + Int(Self.margin) + 1
        let height = Self.cell(maxZ, minZ, scale) + Int(Self.margin) + 1

        var counts = [Int](repeating: 0, count: width * height)
        for point in slice {
            let x = Self.cell(point.x, minX, scale), y = Self.cell(point.z, minZ, scale)
            guard (0..<width).contains(x), (0..<height).contains(y) else { continue }
            counts[y * width + x] += 1
        }
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let memory = context.data else { return nil }
        // CoreGraphics draws y-up; flip so drawing matches memory rows and `pixel`.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let spot = CGPoint(x: CGFloat(Self.cell(0, minX, scale)), y: CGFloat(Self.cell(0, minZ, scale)))
        let step = CGFloat(scale)
        context.setStrokeColor(red: 0.88, green: 0.88, blue: 0.9, alpha: 1)
        context.setLineWidth(1)
        for x in stride(from: spot.x.truncatingRemainder(dividingBy: step), through: CGFloat(width), by: step) {
            context.move(to: CGPoint(x: x, y: 0))
            context.addLine(to: CGPoint(x: x, y: CGFloat(height)))
        }
        for y in stride(from: spot.y.truncatingRemainder(dividingBy: step), through: CGFloat(height), by: step) {
            context.move(to: CGPoint(x: 0, y: y))
            context.addLine(to: CGPoint(x: CGFloat(width), y: y))
        }
        context.strokePath()

        // Walls: a 3x3 neighbourhood count tolerates sparse LiDAR sampling at range.
        let pixels = memory.bindMemory(to: UInt8.self, capacity: width * height * 4)
        for y in 1..<max(1, height - 1) {
            for x in 1..<max(1, width - 1) {
                var total = 0
                for dy in -1...1 { for dx in -1...1 { total += counts[(y + dy) * width + x + dx] } }
                guard total >= Self.wallThreshold else { continue }
                let shade = UInt8(max(25, 110 - min(85, total)))
                let offset = (y * width + x) * 4
                pixels[offset] = shade
                pixels[offset + 1] = shade
                pixels[offset + 2] = shade
                pixels[offset + 3] = 255
            }
        }

        // Capture spot, with a tick toward the direction faced at the start (up).
        context.setFillColor(red: 0.9, green: 0.15, blue: 0.15, alpha: 1)
        context.fillEllipse(in: CGRect(x: spot.x - 6, y: spot.y - 6, width: 12, height: 12))
        context.setStrokeColor(red: 0.9, green: 0.15, blue: 0.15, alpha: 1)
        context.setLineWidth(3)
        context.move(to: spot)
        context.addLine(to: CGPoint(x: spot.x, y: spot.y - 24))
        context.strokePath()

        guard let image = context.makeImage() else { return nil }
        self.image = image
        self.minX = minX
        self.minZ = minZ
        self.scale = scale
    }
}
