import Foundation
import ImageIO

/// Decode at display resolution, including the image's EXIF orientation.
enum PanoramaImport {
    struct Opened: @unchecked Sendable {
        let image: CGImage
        let sweepID: UUID?
    }

    static func read(_ source: CGImageSource?) throws -> Opened {
        let image = try open(source)
        return Opened(image: image, sweepID: source.flatMap { SavedSweepStore.sweepID(from: $0) })
    }

    enum Failure: LocalizedError {
        case unreadable, wrongShape

        var errorDescription: String? {
            switch self {
            case .unreadable: return "This image could not be opened. Try a JPEG, HEIC, or PNG panorama."
            case .wrongShape: return "Choose a full 360° panorama that is twice as wide as it is tall, such as a photo saved by SweepSpike."
            }
        }
    }

    static func open(_ source: CGImageSource?) throws -> CGImage {
        guard let source,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw Failure.unreadable }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(orientation)
        guard (rotated ? height : width) == 2 * (rotated ? width : height) else {
            throw Failure.wrongShape
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 8192,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw Failure.unreadable
        }
        return image
    }
}

#if os(iOS)
import PhotosUI
import SwiftUI

/// Dismiss the system picker fully before presenting the spherical preview.
struct PanoramaPhotoPicker: UIViewControllerRepresentable {
    let selected: (NSItemProvider?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(selected: selected) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let selected: (NSItemProvider?) -> Void
        init(selected: @escaping (NSItemProvider?) -> Void) { self.selected = selected }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            selected(results.first?.itemProvider)
        }
    }
}

#endif
