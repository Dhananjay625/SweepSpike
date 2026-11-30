import CoreGraphics
import Foundation
import simd

func mask(width: Int = 720, height: Int = 360, pixels: [(Int, Int)]) -> CGImage {
    let stride = (width + 7) / 8
    var bits = [UInt8](repeating: 0, count: stride * height)
    for (x, y) in pixels { bits[y * stride + x / 8] |= 0x80 >> (x % 8) }
    return CGImage(width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1,
        bytesPerRow: stride, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
        provider: CGDataProvider(data: Data(bits) as CFData)!, decode: nil,
        shouldInterpolate: false, intent: .defaultIntent)!
}

func rotation(_ yaw: Float) -> simd_float3x3 {
    simd_float3x3(columns: (SIMD3(cos(yaw), 0, sin(yaw)), SIMD3(0, 1, 0), SIMD3(-sin(yaw), 0, cos(yaw))))
}

let identity = matrix_identity_float3x3
let intrinsics = simd_float3x3(columns: (SIMD3(50, 0, 0), SIMD3(0, 50, 0), SIMD3(32, 32, 1)))
var plan = ContinuationPlan(mask: mask(pixels: [(360, 180), (400, 180), (0, 180)]), originYaw: 0)!
precondition(plan.totalCount == 3 && plan.remainingCount == 3)
let ids = plan.targets.map(\.id)
precondition(ids == plan.targets.map(\.id), "Marker identity must stay stable while scanning")
precondition(plan.containsVisibleGap(rotation: identity, intrinsics: intrinsics, width: 64, height: 64))
plan.record(rotation: identity, intrinsics: intrinsics, width: 64, height: 64)
precondition(plan.remainingCount == 1 && plan.totalCount == 3,
    "One photograph covers both central and off-axis visible gaps while preserving the far side")
precondition(ids.contains(plan.targets[0].id))
precondition(!plan.containsVisibleGap(rotation: identity, intrinsics: intrinsics, width: 64, height: 64))
precondition(plan.containsVisibleGap(rotation: rotation(.pi), intrinsics: intrinsics, width: 64, height: 64))
plan.record(rotation: rotation(.pi), intrinsics: intrinsics, width: 64, height: 64)
precondition(plan.remainingCount == 0)
precondition(!plan.containsVisibleGap(rotation: identity, intrinsics: intrinsics, width: 64, height: 64),
    "Completed directions must not consume more frames")

var offAxis = ContinuationPlan(mask: mask(pixels: [(400, 180)]), originYaw: 0)!
precondition(abs(offAxis.targets[0].yaw) > 8 * .pi / 180)
precondition(offAxis.containsVisibleGap(rotation: identity, intrinsics: intrinsics, width: 64, height: 64),
    "A visible gap does not need to be aimed at within eight degrees")
offAxis.record(rotation: identity, intrinsics: intrinsics, width: 64, height: 64)
precondition(offAxis.remainingCount == 0)

var seam = ContinuationPlan(mask: mask(pixels: [(0, 180), (719, 180)]), originYaw: .pi / 2)!
precondition(!seam.containsVisibleGap(rotation: rotation(.pi), intrinsics: intrinsics, width: 64, height: 64))
precondition(seam.containsVisibleGap(rotation: rotation(-.pi / 2), intrinsics: intrinsics, width: 64, height: 64))
seam.record(rotation: rotation(-.pi / 2), intrinsics: intrinsics, width: 64, height: 64)
precondition(seam.remainingCount == 0, "Both sides of the equirectangular wrap seam are one visible patch")

let center = ContinuationPlan(mask: mask(pixels: [(360, 180)]), originYaw: 0)!
var edgeIntrinsics = intrinsics
edgeIntrinsics[2][0] = 0
precondition(!center.containsVisibleGap(rotation: identity, intrinsics: edgeIntrinsics, width: 64, height: 64),
    "Directions in the stitcher's excluded two-percent border must remain missing")
let upper = ContinuationPlan(mask: mask(pixels: [(360, 120)]), originYaw: 0)!
var lowPrincipalPoint = intrinsics
lowPrincipalPoint[2][1] = 55
precondition(upper.containsVisibleGap(rotation: identity, intrinsics: lowPrincipalPoint, width: 64, height: 64),
    "Positive camera Y maps upwards from the principal point")

let tiny = ContinuationPlan(mask: mask(width: 4096, height: 2048, pixels: [(3241, 1899)]), originYaw: 0)!
precondition(tiny.totalCount == 1, "One-pixel gaps away from tile centres must not be ignored")
let padded = ContinuationPlan(mask: mask(width: 73, height: 37, pixels: [(72, 36)]), originYaw: 0)!
precondition(padded.totalCount == 1, "Packed rows can include unused padding bits")
let empty = ContinuationPlan(mask: mask(pixels: []), originYaw: 0)!
precondition(empty.remainingCount == 0 && empty.totalCount == 0)
precondition(ContinuationPlan(mask: mask(pixels: []), originYaw: .nan) == nil)
let context = CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 16,
    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
precondition(ContinuationPlan(mask: context.makeImage()!, originYaw: 0) == nil)
var invalidIntrinsics = intrinsics
invalidIntrinsics[0][0] = .nan
precondition(!center.containsVisibleGap(rotation: identity, intrinsics: invalidIntrinsics, width: 64, height: 64))
precondition(!center.containsVisibleGap(rotation: identity, intrinsics: intrinsics, width: 0, height: 64))
print("PASS: automatic multi-photo continuation covers visible gaps, keeps stable targets, respects seam/origin/projection/borders, detects tiny gaps and rejects invalid input.")

var pacing = ContinuationPacing()
precondition(pacing.allows(rotation: identity, timestamp: 0))
pacing.record(rotation: identity, timestamp: 0)
precondition(!pacing.allows(rotation: rotation(.pi / 36), timestamp: 2), "Five-degree edge views must not consume another photo")
precondition(!pacing.allows(rotation: rotation(.pi / 18), timestamp: 0.2), "A quick turn must not burst-capture frames")
precondition(pacing.allows(rotation: rotation(.pi / 18), timestamp: 0.5))
precondition(!pacing.allows(rotation: identity, timestamp: 10), "Holding still must not spend the photo budget")
let roll: Float = .pi / 18
let rolled = simd_float3x3(SIMD3(cos(roll), sin(roll), 0), SIMD3(-sin(roll), cos(roll), 0), SIMD3(0, 0, 1))
precondition(pacing.allows(rotation: rolled, timestamp: 0.5), "Rolling can reveal gaps even with an unchanged forward direction")
precondition(!pacing.allows(rotation: rolled, timestamp: .nan))

var counts: [Int] = []
for rate in [15, 60] {
    var sweep = ContinuationPacing()
    var accepted = 0
    for tick in 0...(8 * rate) {
        let time = Double(tick) / Double(rate)
        let pose = rotation(Float(time) * .pi / 6)
        if sweep.allows(rotation: pose, timestamp: time) {
            sweep.record(rotation: pose, timestamp: time)
            accepted += 1
        }
    }
    precondition((16...21).contains(accepted), "An eight-second sweep must not burn the old thirty-frame allowance")
    counts.append(accepted)
}
precondition(abs(counts[0] - counts[1]) <= 2, "Photo consumption should stay close across camera delivery rates")
print("PASS: continuation pacing limits adjacent views and bursts, supports roll, and admits \(counts) photos for the same eight-second sweep at 15/60 callbacks per second.")
