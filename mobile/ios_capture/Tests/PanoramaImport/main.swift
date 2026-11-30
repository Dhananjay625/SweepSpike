import Foundation
import ImageIO
import UniformTypeIdentifiers

let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
let decoded = try PanoramaImport.open(CGImageSourceCreateWithURL(fixture as CFURL, nil))
precondition(decoded.width == 2 * decoded.height)

func jpeg(_ image: CGImage, orientation: Int) -> CGImageSource? {
    let data = NSMutableData()
    let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(writer, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
    precondition(CGImageDestinationFinalize(writer))
    return CGImageSourceCreateWithData(data, nil)
}
let portrait = decoded.cropping(to: CGRect(x: 0, y: 0, width: 32, height: 64))!
let rotated = try PanoramaImport.open(jpeg(portrait, orientation: 6))
precondition(rotated.width == 64 && rotated.height == 32)
do {
    _ = try PanoramaImport.open(jpeg(portrait, orientation: 1))
    fatalError("An ordinary portrait was accepted")
} catch PanoramaImport.Failure.wrongShape {}
do {
    _ = try PanoramaImport.open(nil)
    fatalError("Missing source was accepted")
} catch PanoramaImport.Failure.unreadable {}
print("Panorama import passed for JPEG, EXIF rotation, wrong shape, and missing source.")

let savedID = UUID()
let linkedData = try SavedSweepStore.jpegData(decoded, sweepID: savedID)
let linked = try PanoramaImport.read(CGImageSourceCreateWithData(linkedData as CFData, nil))
precondition(linked.sweepID == savedID && linked.image.width == decoded.width)
let plain = try PanoramaImport.read(CGImageSourceCreateWithURL(fixture as CFURL, nil))
precondition(plain.sweepID == nil, "Legacy images must not invent sweep provenance")
print("PASS: saved-sweep identity survives JPEG import; legacy photos stay image-only.")
