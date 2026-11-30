import MapKit
import SceneKit
import SwiftUI

/// Floor plan, LiDAR point cloud and capture location for one saved sweep.
struct RoomModelView: View {
    let sweepID: UUID
    @State private var model: RoomModel?
    @State private var location: SavedLocation?
    @State private var loading = true
    @State private var error: String?
    @State private var shareItem: ShareItem?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let location { LocationSection(location: location) }
                if loading {
                    ProgressView("Building room model…")
                } else if let error {
                    Text(error)
                } else if let model {
                    if let plan = model.floorPlan {
                        Text("Floor plan").font(.headline)
                        Image(decorative: plan.image, scale: 1)
                            .resizable().interpolation(.none).aspectRatio(contentMode: .fit)
                        Text("Red dot: where you scanned from. Its line points the way you faced when you started. Grid squares are 1 m.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button { shareItem = share(plan.image) } label: {
                            Label("Share floor plan", systemImage: "square.and.arrow.up")
                        }
                    }
                    Text("3D points").font(.headline)
                    PointCloudView(model: model)
                        .frame(height: 360)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    Text("\(model.points.count) LiDAR points · drag to orbit, pinch to zoom")
                        .font(.caption).foregroundStyle(.secondary)
                    if let location {
                        NavigationLink {
                            BuildingShellView(sweepID: sweepID, location: location, model: model)
                        } label: {
                            Label("See your room inside the building", systemImage: "building.2")
                        }
                    }
                } else {
                    Text("This sweep was captured without LiDAR depth, so it has no room model. Sweeps captured from now on include one.")
                }
            }
            .padding()
        }
        .navigationTitle("Room model")
        .sheet(item: $shareItem) { ShareSheet(url: $0.url) }
        .task { await load() }
    }

    private func load() async {
        do {
            location = try await SavedSweepStore.shared.location(sweepID)
            model = try await SavedSweepStore.shared.roomModel(sweepID)
        } catch {
            self.error = "Could not build the room model: \(error.localizedDescription)"
        }
        loading = false
    }

    private func share(_ image: CGImage) -> ShareItem? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sweep-floor-plan.png")
        guard let data = UIImage(cgImage: image).pngData() else {
            error = "The floor plan could not be encoded for sharing."
            return nil
        }
        do {
            try data.write(to: url, options: .atomic)
            return ShareItem(url: url)
        } catch {
            self.error = "Could not prepare the floor plan for sharing: \(error.localizedDescription)"
            return nil
        }
    }
}

private struct LocationSection: View {
    let location: SavedLocation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Scanned at").font(.headline)
            Text(location.address ?? String(format: "%.5f, %.5f", location.latitude, location.longitude))
            Text(String(format: "GPS accuracy ±%.0f m — indoors this finds the building, not the room. Kept on this iPhone only.",
                        location.accuracy))
                .font(.caption).foregroundStyle(.secondary)
            if #available(iOS 17.0, *) { BuildingMap(location: location) }
        }
    }
}

/// Apple's own 3D buildings around the scan, tilted so the building reads in 3D: photo-realistic
/// in Flyover cities, grey extruded blocks elsewhere, flat where Apple has no 3D data.
@available(iOS 17.0, *)
private struct BuildingMap: View {
    let location: SavedLocation
    @State private var satellite = false

    var body: some View {
        let coordinate = CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude)
        VStack(alignment: .leading, spacing: 8) {
            Picker("Map style", selection: $satellite) {
                Text("3D map").tag(false)
                Text("Satellite 3D").tag(true)
            }
            .pickerStyle(.segmented)
            Map(initialPosition: .camera(MapCamera(centerCoordinate: coordinate,
                                                   distance: max(300, location.accuracy * 6), heading: 0, pitch: 60))) {
                Marker("Scan", coordinate: coordinate)
            }
            .mapStyle(satellite ? .hybrid(elevation: .realistic) : .standard(elevation: .realistic))
            .mapControls {
                MapPitchToggle()
                MapCompass()
            }
            .frame(height: 320)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            Text("Drag two fingers up or down to tilt, twist to turn. Buildings appear in 3D where Apple Maps has 3D data.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Orbitable coloured point cloud, unlit so the photo colours read as captured.
private struct PointCloudView: UIViewRepresentable {
    let model: RoomModel

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .black
        view.allowsCameraControl = true
        let scene = SCNScene()
        scene.rootNode.addChildNode(pointCloudNode(model))
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zNear = 0.01
        camera.position = SCNVector3(0, 5, 5)
        camera.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(camera)
        view.scene = scene
        view.pointOfView = camera
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {}
}

/// The room's points as one unlit node, shared by the room and building views.
func pointCloudNode(_ model: RoomModel) -> SCNNode {
    let element = indexElement(count: model.points.count, primitive: .point)
    element.pointSize = 4
    element.minimumPointScreenSpaceRadius = 1
    element.maximumPointScreenSpaceRadius = 4
    let geometry = SCNGeometry(sources: [vectorSource(model.points, .vertex), vectorSource(model.colors, .color)],
                               elements: [element])
    geometry.firstMaterial?.lightingModel = .constant
    return SCNNode(geometry: geometry)
}

func vectorSource(_ values: [SIMD3<Float>], _ semantic: SCNGeometrySource.Semantic) -> SCNGeometrySource {
    SCNGeometrySource(data: values.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: semantic,
                      vectorCount: values.count, usesFloatComponents: true, componentsPerVector: 3,
                      bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                      dataStride: MemoryLayout<SIMD3<Float>>.stride)
}

/// Vertices drawn in order: one per point, two per line, three per triangle.
func indexElement(count: Int, primitive: SCNGeometryPrimitiveType) -> SCNGeometryElement {
    let indices = (0..<UInt32(count)).map { $0 }
    let perPrimitive = primitive == .line ? 2 : primitive == .triangles ? 3 : 1
    return SCNGeometryElement(data: indices.withUnsafeBufferPointer { Data(buffer: $0) }, primitiveType: primitive,
                              primitiveCount: count / perPrimitive, bytesPerIndex: MemoryLayout<UInt32>.size)
}
