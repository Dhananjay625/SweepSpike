import CoreGraphics
import Foundation
import simd

// Opposite-facing frames keep the near wall and repair the far wall without falsely
// claiming the ceiling. Odd canvas width exercises padding at the end of each mask row.
func frame(facingAway: Bool) -> CapturedFrame {
    var pose = matrix_identity_float4x4
    if facingAway {
        pose.columns.0.x = -1
        pose.columns.2.z = -1
    }
    let intrinsics = simd_float3x3(SIMD3(44, 0, 0), SIMD3(0, 44, 0), SIMD3(32, 32, 1))
    return CapturedFrame(width: 64, height: 64, pixels: Array(repeating: 180, count: 64 * 64 * 4),
                         transform: pose, intrinsics: intrinsics)
}

func stitch(_ frames: [CapturedFrame]) -> PanoramaStitcher.Result {
    PanoramaStitcher.stitch(frames: frames, originYaw: 0, width: 257, height: 128)!
}

func missed(_ result: PanoramaStitcher.Result, _ x: Int, _ y: Int) -> Bool {
    let mask = result.missedAreas!
    let bytes = mask.dataProvider!.data!
    return CFDataGetBytePtr(bytes)![y * mask.bytesPerRow + x / 8] & (0x80 >> (x % 8)) != 0
}

let original = stitch([frame(facingAway: false)])
let repaired = stitch([frame(facingAway: false), frame(facingAway: true)])
precondition(!missed(original, 128, 64))
precondition(missed(original, 0, 64) && missed(original, 256, 64))
precondition(!missed(repaired, 0, 64) && !missed(repaired, 256, 64))
precondition(!missed(repaired, 128, 64) && missed(repaired, 128, 0))
precondition(repaired.coverage > original.coverage)
print("PASS one patch repairs both edges of the wraparound seam, preserves existing coverage and leaves the ceiling flagged.")
