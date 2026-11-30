import CoreGraphics
import Foundation
import simd

/// Space photos by camera travel rather than by the rate ARKit delivers frames.
struct ContinuationPacing {
    private var lastRotation: simd_float3x3?
    private var lastTimestamp: TimeInterval?

    func allows(rotation: simd_float3x3, timestamp: TimeInterval) -> Bool {
        guard timestamp.isFinite else { return false }
        guard let lastRotation, let lastTimestamp else { return true }
        guard timestamp - lastTimestamp >= 0.4 else { return false }
        let relative = lastRotation.transpose * rotation
        let cosine = (relative[0][0] + relative[1][1] + relative[2][2] - 1) / 2
        return cosine.isFinite && cosine <= cos(6 * Float.pi / 180)
    }

    mutating func record(rotation: simd_float3x3, timestamp: TimeInterval) {
        lastRotation = rotation
        lastTimestamp = timestamp
    }
}

/// Bounded samples of actual missing pixels guide the whole resumed sweep.
struct ContinuationPlan {
    private struct Gap {
        let target: CaptureTarget
        let worldDirection: SIMD3<Float>
    }

    private var gaps: [Gap]
    let totalCount: Int
    var remainingCount: Int { gaps.count }
    var targets: [CaptureTarget] { gaps.map(\.target) }

    init?(mask: CGImage, originYaw: Float) {
        guard originYaw.isFinite, (1...16384).contains(mask.width), (1...8192).contains(mask.height),
              mask.bitsPerPixel == 1, mask.bitsPerComponent == 1,
              mask.bytesPerRow >= (mask.width + 7) / 8,
              mask.bytesPerRow <= mask.width,
              let data = mask.dataProvider?.data,
              CFDataGetLength(data) >= mask.bytesPerRow * mask.height,
              let bytes = CFDataGetBytePtr(data) else { return nil }
        let columns = min(72, mask.width), rows = min(36, mask.height)
        var samples: [Gap] = []
        for row in 0..<rows {
            for column in 0..<columns {
                let left = column * mask.width / columns
                let right = (column + 1) * mask.width / columns
                let top = row * mask.height / rows
                let bottom = (row + 1) * mask.height / rows
                var pixel: (x: Int, y: Int)?
                search: for y in top..<bottom {
                    for x in left..<right where bytes[y * mask.bytesPerRow + x / 8] & (0x80 >> (x % 8)) != 0 {
                        pixel = (x, y)
                        break search
                    }
                }
                guard let pixel else { continue }
                let yaw = (Float(pixel.x) + 0.5) / Float(mask.width) * 2 * .pi - .pi
                let pitch = .pi / 2 - (Float(pixel.y) + 0.5) / Float(mask.height) * .pi
                let target = CaptureTarget(yaw: yaw, pitch: pitch)
                samples.append(Gap(target: target,
                    worldDirection: SweepFrame.toWorld(target.localDirection, originYaw: originYaw)))
            }
        }
        gaps = samples
        totalCount = samples.count
    }

    func containsVisibleGap(rotation: simd_float3x3, intrinsics: simd_float3x3, width: Int, height: Int) -> Bool {
        guard let frustum = Frustum(rotation: rotation, intrinsics: intrinsics, width: width, height: height) else { return false }
        return gaps.contains { frustum.contains($0.worldDirection) }
    }

    mutating func record(rotation: simd_float3x3, intrinsics: simd_float3x3, width: Int, height: Int) {
        guard let frustum = Frustum(rotation: rotation, intrinsics: intrinsics, width: width, height: height) else { return }
        gaps.removeAll { frustum.contains($0.worldDirection) }
    }

    private struct Frustum {
        let worldToCamera: simd_float3x3
        let fx: Float, fy: Float, cx: Float, cy: Float
        let uMin: Float, uMax: Float, vMin: Float, vMax: Float

        init?(rotation: simd_float3x3, intrinsics: simd_float3x3, width: Int, height: Int) {
            guard width > 0, height > 0,
                  (0..<3).allSatisfy({ column in
                      (0..<3).allSatisfy { rotation[column][$0].isFinite && intrinsics[column][$0].isFinite }
                  }), intrinsics[0][0] > 0, intrinsics[1][1] > 0 else { return nil }
            worldToCamera = rotation.transpose
            fx = intrinsics[0][0]; fy = intrinsics[1][1]
            cx = intrinsics[2][0]; cy = intrinsics[2][1]
            uMin = Float(width) * 0.02; uMax = Float(width - 1) - uMin
            vMin = Float(height) * 0.02; vMax = Float(height - 1) - vMin
            guard uMax > uMin, vMax > vMin else { return nil }
        }

        func contains(_ direction: SIMD3<Float>) -> Bool {
            let camera = worldToCamera * direction
            guard camera.z < 0 else { return false }
            let u = fx * camera.x / -camera.z + cx
            let v = cy - fy * camera.y / -camera.z
            return u >= uMin && u <= uMax && v >= vMin && v <= vMax
        }
    }
}
