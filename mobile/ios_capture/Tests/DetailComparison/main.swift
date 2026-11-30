import CoreVideo
import Foundation
import simd

// Exercise the camera crop and stitched perspective reprojection using a frame
// whose two color ramps distinguish a vertical flip from a horizontal flip.
let width = 512, height = 384
var buffer: CVPixelBuffer?
precondition(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
let cameraBuffer = buffer!
CVPixelBufferLockBaseAddress(cameraBuffer, [])
let rowBytes = CVPixelBufferGetBytesPerRow(cameraBuffer)
let base = CVPixelBufferGetBaseAddress(cameraBuffer)!.assumingMemoryBound(to: UInt8.self)
var stored = [UInt8](repeating: 255, count: width * height)
for y in 0..<height {
    for x in 0..<width {
        let i = y * rowBytes + x * 4
        base[i] = 40
        base[i + 1] = UInt8(y / 2)
        base[i + 2] = UInt8(x / 2)
        base[i + 3] = 255
        if x % 2 == 0 && y % 2 == 0 {
            let j = ((y / 2) * (width / 2) + x / 2) * 4
            stored[j] = base[i + 2]
            stored[j + 1] = base[i + 1]
            stored[j + 2] = 40
        }
    }
}
CVPixelBufferUnlockBaseAddress(cameraBuffer, [])
let intrinsics = simd_float3x3(columns: (SIMD3(150, 0, 0), SIMD3(0, 150, 0), SIMD3(128, 96, 1)))
let frame = CapturedFrame(width: width / 2, height: height / 2, pixels: stored,
                          transform: matrix_identity_float4x4, intrinsics: intrinsics)
// Place the target across the panorama seam, also testing longitude wrapping.
let yaw: Float = .pi
let sample = DetailSample.make(buffer: cameraBuffer, stored: frame, originYaw: yaw)!
let panorama = PanoramaStitcher.stitch(frames: [frame], originYaw: yaw, originPosition: .zero, width: 1024, height: 512)!
let patch = sample.stitchedPatch(in: panorama.image)!
precondition(sample.original.width == 384 && sample.stored.width == 192 && patch.width == 384)

func rgb(_ image: CGImage, _ x: Int, _ y: Int) -> [Int] {
    let crop = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))!
    var bytes = [UInt8](repeating: 0, count: 4)
    let ctx = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    return bytes.prefix(3).map(Int.init)
}

for (x, y) in [(48, 272), (240, 64), (192, 192)] {
    let reference = rgb(sample.stored, x / 2, y / 2)
    for image in [sample.original, patch] {
        let matched = rgb(image, x, y)
        precondition(zip(reference, matched).allSatisfy { abs($0 - $1) <= 5 },
                     "at \(x),\(y) expected \(reference), found \(matched)")
    }
}
print("PASS: original, half-resolution stored frame and seam-crossing stitch align at matched scale.")
