import SceneKit
import SwiftUI

/// The scanned room standing inside an OpenStreetMap block model of its building.
struct BuildingShellView: View {
    let sweepID: UUID
    let location: SavedLocation
    let model: RoomModel

    /// Enough of the wall slice to line the room up by eye without slowing the canvas.
    private static let alignmentPointLimit = 4000
    /// "Different building" cycles through this many nearest outlines.
    private static let candidateLimit = 6

    @State private var buildings: [OSMBuilding] = []
    @State private var placement: BuildingPlacement?
    @State private var roomSlice: [SIMD2<Float>] = []
    @State private var loading = true
    @State private var error: String?
    @State private var saveError: String?

    private var building: OSMBuilding? { buildings.first { $0.id == placement?.buildingID } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if loading {
                    ProgressView("Fetching building outlines from OpenStreetMap… up to a minute when its servers are busy.")
                } else if let error {
                    Text(error)
                    Button("Try again") { Task { await load() } }
                } else if let building, let current = placement {
                    content(building, current)
                }
                Text("Building outlines © OpenStreetMap contributors (ODbL), fetched once from overpass-api.de or its public mirrors (kumi.systems, mail.ru) and then kept with this sweep. Only the surrounding ~300 m area is requested — never your exact location.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding()
        }
        .navigationTitle("Inside the building")
        .task { await load() }
    }

    @ViewBuilder
    private func content(_ building: OSMBuilding, _ current: BuildingPlacement) -> some View {
        let outline = building.footprint(relativeTo: location)
        let shellHeight = max(building.totalHeight, Float(current.floor + 1) * building.levelHeight)
        Text(summary(building)).font(.subheadline)
        Stepper(current.floor == 0 ? "Your floor: ground" : "Your floor: \(current.floor)",
                value: Binding(get: { current.floor }, set: { update { $0.floor = $1 }($0) }),
                in: 0...(building.levels.map { max(0, $0 - 1) } ?? 30))
        Button("Different building") { nextBuilding() }
        Text("Line your room up with the outline: drag to move it, twist with two fingers to turn it.")
            .font(.caption).foregroundStyle(.secondary)
        AlignmentCanvas(outline: outline, room: roomSlice,
                        placement: Binding(get: { current }, set: { placement = $0 }), onCommit: save)
        if let saveError { Text(saveError).font(.caption).foregroundStyle(.red) }
        BuildingSceneView(outline: outline, height: shellHeight, levelHeight: building.levelHeight, model: model,
                          roomTransform: current.roomTransform(levelHeight: building.levelHeight,
                                                               roomFloorY: model.floorY))
            .id(building.id)
            .frame(height: 380)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        Text("Drag to orbit, pinch to zoom.").font(.caption).foregroundStyle(.secondary)
    }

    private func update(_ change: @escaping (inout BuildingPlacement, Int) -> Void) -> (Int) -> Void {
        { value in
            guard var next = placement else { return }
            change(&next, value)
            placement = next
            save()
        }
    }

    private func summary(_ building: OSMBuilding) -> String {
        switch (building.levels, building.height) {
        case let (levels?, height?): return String(format: "%d floors · %.0f m tall", levels, height)
        case let (levels?, nil): return "\(levels) floors · height not in OpenStreetMap, drawn at 3 m per floor"
        case let (nil, height?): return String(format: "%.0f m tall · floor count not in OpenStreetMap", height)
        case (nil, nil): return "Height not in OpenStreetMap · drawn at 3 m per floor"
        }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let store = SavedSweepStore.shared
            let data: Data
            if let cached = try? await store.buildingData(sweepID) {
                data = cached
            } else {
                data = try await OverpassQuery(around: location).fetchData()
                // Best effort: without the cache the next visit simply fetches again.
                try? await store.saveBuildingData(data, for: sweepID)
            }
            let fetched = OSMBuilding.ranked(try OSMBuilding.decode(data), around: location)
            guard let nearest = fetched.first else {
                error = "OpenStreetMap has no building outlines around this scan."
                return
            }
            buildings = fetched
            // An unreadable saved alignment just means starting the alignment again.
            let saved = (try? await store.placement(sweepID)) ?? nil
            placement = saved.flatMap { saved in fetched.contains { $0.id == saved.buildingID } ? saved : nil }
                ?? initialPlacement(nearest)
            let slice = model.points.filter { FloorPlan.slice.contains($0.y) }
            let step = max(1, slice.count / Self.alignmentPointLimit)
            roomSlice = stride(from: 0, to: slice.count, by: step).map { SIMD2(slice[$0].x, slice[$0].z) }
        } catch {
            self.error = error is OverpassQuery.Failure
                ? error.localizedDescription : "Couldn't reach OpenStreetMap: \(error.localizedDescription)"
        }
    }

    /// GPS indoors is often 10–50 m off, so start inside the outline when the fix landed outside it.
    private func initialPlacement(_ building: OSMBuilding) -> BuildingPlacement {
        let corners = building.footprint(relativeTo: location).dropLast()
        let start = building.distance(from: location) == 0 || corners.isEmpty
            ? SIMD2<Float>.zero : corners.reduce(.zero, +) / Float(corners.count)
        return BuildingPlacement(buildingID: building.id, rotation: 0, offsetX: start.x, offsetZ: start.y, floor: 0)
    }

    private func nextBuilding() {
        guard let index = buildings.firstIndex(where: { $0.id == placement?.buildingID }) else { return }
        placement = initialPlacement(buildings[(index + 1) % min(buildings.count, Self.candidateLimit)])
        save()
    }

    private func save() {
        guard let placement else { return }
        Task {
            do {
                try await SavedSweepStore.shared.savePlacement(placement, for: sweepID)
                saveError = nil
            } catch {
                saveError = "The alignment could not be saved: \(error.localizedDescription)"
            }
        }
    }
}

/// Top-down view: the building outline (north up) and the room's wall slice, moved by gestures.
private struct AlignmentCanvas: View {
    let outline: [SIMD2<Float>]
    let room: [SIMD2<Float>]
    @Binding var placement: BuildingPlacement
    let onCommit: () -> Void
    @GestureState private var drag = CGSize.zero
    @GestureState private var twist = Angle.zero

    var body: some View {
        GeometryReader { geometry in
            let frame = PlanFrame(outline: outline, size: geometry.size)
            Canvas { context, _ in
                var shell = Path()
                for (index, point) in outline.enumerated() {
                    if index == 0 { shell.move(to: frame.screen(point)) } else { shell.addLine(to: frame.screen(point)) }
                }
                context.stroke(shell, with: .color(.cyan), lineWidth: 2)
                // Same turn as BuildingPlacement.roomTransform, so this view and the 3D model agree.
                let angle = placement.rotation - Float(twist.radians)
                let c = cos(angle), s = sin(angle)
                let shift = SIMD2(placement.offsetX + Float(drag.width) / frame.scale,
                                  placement.offsetZ + Float(drag.height) / frame.scale)
                var dots = Path()
                for point in room {
                    let screen = frame.screen(SIMD2(c * point.x + s * point.y, -s * point.x + c * point.y) + shift)
                    dots.addRect(CGRect(x: screen.x - 1, y: screen.y - 1, width: 2, height: 2))
                }
                context.fill(dots, with: .color(.orange))
            }
            .background(Color.black.opacity(0.85))
            .gesture(SimultaneousGesture(
                DragGesture()
                    .updating($drag) { value, state, _ in state = value.translation }
                    .onEnded { value in
                        placement.offsetX += Float(value.translation.width) / frame.scale
                        placement.offsetZ += Float(value.translation.height) / frame.scale
                        onCommit()
                    },
                RotationGesture()
                    .updating($twist) { value, state, _ in state = value }
                    .onEnded { value in
                        // A clockwise twist on screen is a negative turn about the up axis.
                        placement.rotation -= Float(value.radians)
                        onCommit()
                    }))
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// Fits the outline into the canvas with a 6 m border: x east to the right, z south down.
private struct PlanFrame {
    private static let borderMetres: Float = 6
    let minimum: SIMD2<Float>
    let scale: Float

    init(outline: [SIMD2<Float>], size: CGSize) {
        let lower = outline.reduce(SIMD2<Float>(repeating: .infinity)) { simd_min($0, $1) } - Self.borderMetres
        let upper = outline.reduce(SIMD2<Float>(repeating: -.infinity)) { simd_max($0, $1) } + Self.borderMetres
        let span = simd_max(upper - lower, SIMD2(repeating: 1))
        scale = max(0.01, min(Float(size.width) / span.x, Float(size.height) / span.y))
        minimum = lower
    }

    func screen(_ point: SIMD2<Float>) -> CGPoint {
        CGPoint(x: CGFloat((point.x - minimum.x) * scale), y: CGFloat((point.y - minimum.y) * scale))
    }
}

/// See-through LOD1 shell with a line at every floor, open on top, and the room inside.
private struct BuildingSceneView: UIViewRepresentable {
    let outline: [SIMD2<Float>]
    let height: Float
    let levelHeight: Float
    let model: RoomModel
    let roomTransform: simd_float4x4

    final class Coordinator {
        var room: SCNNode?
        var shell: SCNNode?
        var shellHeight: Float = -1
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .black
        view.allowsCameraControl = true
        let scene = SCNScene()
        let room = pointCloudNode(model)
        scene.rootNode.addChildNode(room)
        context.coordinator.room = room
        let corners = outline.dropLast()
        let centre = corners.isEmpty ? SIMD2<Float>.zero : corners.reduce(.zero, +) / Float(corners.count)
        let reach = max(5, corners.map { simd_distance($0, centre) }.max() ?? 10)
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zFar = 5000
        camera.simdPosition = SIMD3(centre.x + reach * 1.2, height + reach, centre.y + reach * 1.8)
        camera.simdLook(at: SIMD3(centre.x, height / 2, centre.y))
        scene.rootNode.addChildNode(camera)
        view.scene = scene
        view.pointOfView = camera
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.room?.simdTransform = roomTransform
        guard context.coordinator.shellHeight != height else { return }
        context.coordinator.shell?.removeFromParentNode()
        let shell = shellNode()
        view.scene?.rootNode.addChildNode(shell)
        context.coordinator.shell = shell
        context.coordinator.shellHeight = height
    }

    private func shellNode() -> SCNNode {
        let edges = Array(zip(outline, outline.dropFirst()))
        var walls: [SIMD3<Float>] = []
        for (a, b) in edges {
            let bottomA = SIMD3(a.x, 0, a.y), bottomB = SIMD3(b.x, 0, b.y)
            let topA = SIMD3(a.x, height, a.y), topB = SIMD3(b.x, height, b.y)
            walls += [bottomA, bottomB, topB, bottomA, topB, topA]
        }
        var lines: [SIMD3<Float>] = []
        for level in stride(from: Float(0), through: height + 0.01, by: max(levelHeight, 1)) {
            for (a, b) in edges { lines += [SIMD3(a.x, level, a.y), SIMD3(b.x, level, b.y)] }
        }
        let node = SCNNode()
        node.addChildNode(SCNNode(geometry: shellGeometry(walls, .triangles, UIColor.cyan.withAlphaComponent(0.12))))
        node.addChildNode(SCNNode(geometry: shellGeometry(lines, .line, UIColor.cyan.withAlphaComponent(0.8))))
        return node
    }

    private func shellGeometry(_ vertices: [SIMD3<Float>], _ primitive: SCNGeometryPrimitiveType,
                               _ color: UIColor) -> SCNGeometry {
        let geometry = SCNGeometry(sources: [vectorSource(vertices, .vertex)],
                                   elements: [indexElement(count: vertices.count, primitive: primitive)])
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = color
        material.isDoubleSided = true
        // Translucent walls must not hide the room's points behind them.
        material.writesToDepthBuffer = false
        geometry.firstMaterial = material
        return geometry
    }
}
