import CoreImage
import SwiftUI
import simd

/// Retains the central patch of one accepted exposure. Its siblings look along
/// the same rays using the stored intrinsics and the camera pose at that instant.
struct DetailSample: @unchecked Sendable {
    let original: CGImage
    let stored: CGImage
    let storedRect: CGRect
    let intrinsics: simd_float3x3
    let transform: simd_float4x4
    let originYaw: Float

    static func make(buffer: CVPixelBuffer, stored frame: CapturedFrame, originYaw: Float) -> Self? {
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard w > 0, h > 0, frame.width > 0, frame.height > 0 else { return nil }
        let sx = CGFloat(frame.width) / CGFloat(w), sy = CGFloat(frame.height) / CGFloat(h)
        let side = min(384, w, h)
        let sourceRect = CGRect(x: (w - side) / 2, y: (h - side) / 2, width: side, height: side)
        let storedRect = CGRect(x: sourceRect.minX * sx, y: sourceRect.minY * sy,
                                width: sourceRect.width * sx, height: sourceRect.height * sy)
        // Core Image uses a bottom-left crop origin, the camera calibration a top-left origin.
        let ciRect = CGRect(x: sourceRect.minX, y: CGFloat(h) - sourceRect.maxY,
                            width: sourceRect.width, height: sourceRect.height)
        guard let original = CIContext().createCGImage(CIImage(cvPixelBuffer: buffer), from: ciRect),
              let storedImage = rgbaImage(frame.pixels, width: frame.width, height: frame.height),
              let stored = storedImage.cropping(to: storedRect.integral) else { return nil }
        return Self(original: original, stored: stored, storedRect: storedRect,
                    intrinsics: frame.intrinsics, transform: frame.transform, originYaw: originYaw)
    }

    /// PanoramaStitcher emits RGBX8 in top-left scanline order. Sample that buffer
    /// directly so the comparison needs only a patch-sized output allocation.
    func stitchedPatch(in panorama: CGImage) -> CGImage? {
        let w = panorama.width, h = panorama.height
        guard panorama.bitsPerPixel == 32, panorama.bitsPerComponent == 8,
              let data = panorama.dataProvider?.data, let pixels = CFDataGetBytePtr(data),
              CFDataGetLength(data) >= panorama.bytesPerRow * h else { return nil }
        let size = original.width
        var out = [UInt8](repeating: 255, count: size * size * 4)
        let fx = intrinsics[0][0], fy = intrinsics[1][1]
        guard fx > 0, fy > 0 else { return nil }
        for y in 0..<size {
            let v = Float(storedRect.minY) + (Float(y) + 0.5) * Float(storedRect.height) / Float(size)
            for x in 0..<size {
                let u = Float(storedRect.minX) + (Float(x) + 0.5) * Float(storedRect.width) / Float(size)
                let camera = SIMD4<Float>((u - intrinsics[2][0]) / fx, (intrinsics[2][1] - v) / fy, -1, 0)
                let ray = transform * camera
                let local = SweepFrame.toLocal(simd_normalize(SIMD3(ray.x, ray.y, ray.z)), originYaw: originYaw)
                let lon = atan2(local.x, -local.z)
                let lat = asin(max(-1, min(1, local.y)))
                let px = (lon / (2 * .pi) + 0.5) * Float(w) - 0.5
                let py = max(0, min(Float(h - 1), (0.5 - lat / .pi) * Float(h) - 0.5))
                let ix = Int(floor(px)), iy = Int(py)
                let ax = px - floor(px), ay = py - Float(iy)
                let left = ((ix % w + w) % w) * 4, right = ((ix + 1 + w) % w) * 4
                let top = iy * panorama.bytesPerRow, bottom = min(iy + 1, h - 1) * panorama.bytesPerRow
                for c in 0..<3 {
                    let t = Float(pixels[top + left + c]) * (1 - ax) + Float(pixels[top + right + c]) * ax
                    let b = Float(pixels[bottom + left + c]) * (1 - ax) + Float(pixels[bottom + right + c]) * ax
                    out[(y * size + x) * 4 + c] = UInt8(clamping: Int((t * (1 - ay) + b * ay).rounded()))
                }
            }
        }
        return Self.rgbaImage(out, width: size, height: size)
    }

    private static func rgbaImage(_ pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

struct DetailComparisonView: View {
    let sample: DetailSample
    let panorama: CGImage
    @State private var stage = 0
    @State private var stitched: CGImage?
    @State private var finished = false

    var body: some View {
        VStack {
            Picker("Capture stage", selection: $stage) {
                Text("Camera").tag(0)
                Text("Stored").tag(1)
                Text("Stitched").tag(2)
            }
            .pickerStyle(.segmented)
            if let patch = [Optional(sample.original), sample.stored, stitched][stage] {
                Image(decorative: patch, scale: 1)
                    .resizable().interpolation(.none).aspectRatio(1, contentMode: .fit)
                    .accessibilityLabel("Detail sample at selected capture stage")
            } else if finished {
                Text("The stitched sample could not be read.")
            } else {
                ProgressView()
            }
            Text("The same part of your first frame at each stage. Compare lettering and edges.")
                .font(.footnote)
            Spacer()
        }
        .padding()
        .navigationTitle("Compare detail")
        .task {
            let image = await Task.detached { [sample, panorama] in sample.stitchedPatch(in: panorama) }.value
            stitched = image
            finished = true
        }
    }
}
