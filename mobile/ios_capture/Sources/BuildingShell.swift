import Foundation
import simd

/// A building outline from OpenStreetMap extruded to its tagged height: a CityGML LOD1 block.
struct OSMBuilding: Sendable, Identifiable {
    static let defaultLevelHeight: Float = 3

    let id: Int64
    /// Closed outline as (latitude, longitude).
    let outline: [SIMD2<Double>]
    let height: Float?
    let levels: Int?

    var levelHeight: Float {
        guard let height, let levels else { return Self.defaultLevelHeight }
        // Mistagged buildings (e.g. 3 m with 10 levels) must not squash or stretch storeys.
        return min(6, max(2, height / Float(levels)))
    }

    var totalHeight: Float {
        height ?? levels.map { Float($0) * Self.defaultLevelHeight } ?? Self.defaultLevelHeight
    }

    /// Simple outlines only: multi-part buildings (OSM relations) are not drawn.
    static func decode(_ data: Data) throws -> [OSMBuilding] {
        struct Point: Decodable { let lat: Double; let lon: Double }
        struct Element: Decodable {
            let type: String
            let id: Int64
            let geometry: [Point]?
            let tags: [String: String]?
        }
        struct Response: Decodable { let elements: [Element] }
        return try JSONDecoder().decode(Response.self, from: data).elements.compactMap { element in
            guard element.type == "way", let geometry = element.geometry, geometry.count >= 4,
                  geometry.allSatisfy({ (-90...90).contains($0.lat) && (-180...180).contains($0.lon) })
            else { return nil }
            let tags = element.tags ?? [:]
            return OSMBuilding(id: element.id, outline: geometry.map { SIMD2($0.lat, $0.lon) },
                               height: tags["height"].flatMap(metres),
                               levels: tags["building:levels"].flatMap(levelCount))
        }
    }

    /// OSM heights are metres by default; a few are written in feet.
    static func metres(_ text: String) -> Float? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let value = Float(trimmed.prefix { $0.isNumber || $0 == "." }), value > 0, value < 1000 else { return nil }
        return trimmed.contains("'") || trimmed.lowercased().contains("ft") ? value * 0.3048 : value
    }

    static func levelCount(_ text: String) -> Int? {
        guard let value = Int(text.prefix { $0.isNumber }), (1...200).contains(value) else { return nil }
        return value
    }

    /// Outline in metres around `origin` on the local tangent plane (east-north-up):
    /// x east, z south, so north is -z like SceneKit's forward. Equirectangular, which is
    /// accurate to centimetres over a few hundred metres.
    func footprint(relativeTo origin: SavedLocation) -> [SIMD2<Float>] {
        let east = 111_320 * cos(origin.latitude * .pi / 180)
        return outline.map { point in
            SIMD2(Float((point.y - origin.longitude) * east), Float(-(point.x - origin.latitude) * 111_132))
        }
    }

    /// 0 inside the outline, otherwise metres to its nearest wall.
    func distance(from origin: SavedLocation) -> Float {
        let polygon = footprint(relativeTo: origin)
        var inside = false
        for (a, b) in zip(polygon, polygon.dropFirst()) where (a.y > 0) != (b.y > 0) {
            if a.x + (0 - a.y) / (b.y - a.y) * (b.x - a.x) > 0 { inside.toggle() }
        }
        if inside { return 0 }
        return zip(polygon, polygon.dropFirst()).map { a, b in
            let edge = b - a
            let t = simd_clamp(simd_dot(-a, edge) / max(simd_length_squared(edge), .ulpOfOne), 0, 1)
            return simd_length(a + t * edge)
        }.min() ?? .infinity
    }

    /// Indoors GPS often lands outside the right outline, so offer buildings nearest first.
    static func ranked(_ buildings: [OSMBuilding], around origin: SavedLocation) -> [OSMBuilding] {
        buildings.map { ($0, $0.distance(from: origin)) }.sorted { $0.1 < $1.1 }.map(\.0)
    }
}

/// An Overpass request that reveals only an area: the scan is snapped to a ~100 m grid
/// (spatial cloaking) and the exact building is chosen on the phone.
struct OverpassQuery {
    /// The main OSM server is often at capacity, so the user approved two public mirrors as
    /// fallbacks. Each receives the same area-only request.
    static let endpoints = [
        URL(string: "https://overpass-api.de/api/interpreter")!,
        URL(string: "https://overpass.kumi.systems/api/interpreter")!,
        URL(string: "https://maps.mail.ru/osm/tools/overpass/api/interpreter")!,
    ]
    static let attemptTimeout: TimeInterval = 20
    static let gridDegrees = 0.001
    static let halfSpanDegrees = 0.0015
    static let maxResponseBytes = 8_000_000

    let south: Double, west: Double, north: Double, east: Double

    init(around location: SavedLocation) {
        let latitude = (location.latitude / Self.gridDegrees).rounded() * Self.gridDegrees
        let longitude = (location.longitude / Self.gridDegrees).rounded() * Self.gridDegrees
        let lonSpan = Self.halfSpanDegrees / max(0.2, cos(latitude * .pi / 180))
        south = latitude - Self.halfSpanDegrees
        north = latitude + Self.halfSpanDegrees
        west = longitude - lonSpan
        east = longitude + lonSpan
    }

    var body: String {
        let box = [south, west, north, east].map { String(format: "%.4f", $0) }.joined(separator: ",")
        return "[out:json][timeout:25];way[\"building\"](\(box));out geom;"
    }

    enum Failure: LocalizedError {
        case busy

        var errorDescription: String? {
            "OpenStreetMap's building servers are busy right now. Try again in a few minutes."
        }
    }

    /// Raw Overpass JSON from the first server that answers with readable outlines.
    func fetchData(
        send: (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    ) async throws -> Data {
        let encoded = body.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        for endpoint in Self.endpoints {
            var request = URLRequest(url: endpoint, timeoutInterval: Self.attemptTimeout)
            request.httpMethod = "POST"
            request.setValue("SweepSpike/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("data=\(encoded)".utf8)
            let reply: (Data, URLResponse)
            do {
                reply = try await send(request)
            } catch let error as URLError where error.code == .notConnectedToInternet {
                throw error  // No mirror can help without a connection.
            } catch {
                continue  // Timed out or refused: this server is busy, try the next.
            }
            // A server at capacity can still answer 200 with an HTML error page.
            guard (reply.1 as? HTTPURLResponse)?.statusCode == 200, reply.0.count <= Self.maxResponseBytes,
                  (try? OSMBuilding.decode(reply.0)) != nil else { continue }
            return reply.0
        }
        throw Failure.busy
    }
}

/// How the user lined the scanned room up inside its building, saved beside the sweep.
struct BuildingPlacement: Codable, Equatable, Sendable {
    var buildingID: Int64
    /// Radians about the up axis. Set by hand: the compass is too unreliable indoors.
    var rotation: Float
    /// Metres from the scan's GPS point in building-scene axes: x east, z south.
    var offsetX: Float
    var offsetZ: Float
    var floor: Int

    var isValid: Bool {
        rotation.isFinite && offsetX.isFinite && offsetZ.isFinite
            && abs(offsetX) < 2000 && abs(offsetZ) < 2000 && (-5...200).contains(floor)
    }

    /// Room-local points (metres from the phone, -z the start direction) into the building
    /// scene, with the room's floor standing on the chosen storey.
    func roomTransform(levelHeight: Float, roomFloorY: Float) -> simd_float4x4 {
        var transform = simd_float4x4(simd_quatf(angle: rotation, axis: SIMD3(0, 1, 0)))
        transform.columns.3 = SIMD4(offsetX, Float(floor) * levelHeight - roomFloorY, offsetZ, 1)
        return transform
    }
}

extension RoomModel {
    /// Floor height below the phone: the lowest dense layer of points, or a typical 1.4 m
    /// hold when the floor itself was never scanned.
    var floorY: Float {
        let low = points.map(\.y).filter { $0 < -0.8 && $0 > -2.2 }.sorted()
        guard low.count >= 50 else { return -1.4 }
        return low[low.count / 20]
    }
}
