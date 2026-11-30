import SwiftUI

struct GapReview: View {
    let image: CGImage
    let mask: CGImage
    let onContinue: (() async -> String?)?
    @State private var showingMap = true
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Toggle("Show missed areas", isOn: $showingMap)
            ZStack {
                Image(decorative: image, scale: 1).resizable()
                if showingMap {
                    Color.pink.opacity(0.85).mask(
                        Image(decorative: mask, scale: 1).resizable().luminanceToAlpha())
                }
            }
            .aspectRatio(2, contentMode: .fit)
            Text(message ?? "Pink shows the areas left to capture. Continue scanning to fill them — no region selection needed.")
                .font(.footnote)
            if let onContinue {
                Button(busy ? "Opening scanner…" : "Continue scanning") {
                    busy = true
                    Task {
                        message = await onContinue()
                        busy = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
            }
            Spacer()
        }
        .padding()
        .navigationTitle("Missed areas")
    }
}

/// Keep the original capture visible while the live camera fills the rest.
struct ContinuationReference: View {
    let image: CGImage
    let mask: CGImage?
    let aim: CGPoint?
    let recognising: Bool
    let addedFrames: Int
    let distance: Float?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Your previous scan").font(.caption.bold())
                Spacer()
                Text("\(addedFrames) new photos").font(.caption.monospacedDigit())
            }
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    Image(decorative: image, scale: 1).resizable()
                    if let mask {
                        Color.pink.opacity(0.7).mask(
                            Image(decorative: mask, scale: 1).resizable().luminanceToAlpha())
                    }
                    if let aim, !recognising {
                        Image(systemName: "scope")
                            .font(.title3.bold())
                            .foregroundStyle(.white)
                            .shadow(color: .black, radius: 2)
                            .position(x: aim.x * geometry.size.width, y: aim.y * geometry.size.height)
                    }
                }
            }
            .aspectRatio(2, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            if recognising {
                Label("Look around this room to match your previous scan. Capture starts automatically.", systemImage: "viewfinder")
                    .font(.caption)
            } else {
                Text("Pink marks the gaps when you resumed. The crosshair follows your camera. Finish to update this panorama.")
                    .font(.caption2)
                if let distance, distance > CaptureQuality.driftWarningMeters {
                    Text(String(format: "Lens is %.2f m from the original spot — move closer for better alignment.", distance))
                        .font(.caption2).foregroundStyle(.yellow)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(10)
        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }
}
