import Foundation
import simd

func square(_ id: Int, lat: Double, lon: Double, half: Double, tags: String) -> String {
    let corners = [(lat - half, lon - half), (lat - half, lon + half), (lat + half, lon + half),
                   (lat + half, lon - half), (lat - half, lon - half)]
    let geometry = corners.map { "{\"lat\":\($0.0),\"lon\":\($0.1)}" }.joined(separator: ",")
    return "{\"type\":\"way\",\"id\":\(id),\"geometry\":[\(geometry)],\"tags\":{\(tags)}}"
}

// Overpass `out geom` response: the scanned block, a shed to the north, and a stray node.
let scan = SavedLocation(latitude: 52.408, longitude: -1.51, accuracy: 20, address: nil)
let json = """
{"elements":[\(square(1, lat: 52.408, lon: -1.51, half: 0.0002,
                      tags: "\"building\":\"apartments\",\"height\":\"15 m\",\"building:levels\":\"5\"")),
\(square(2, lat: 52.409, lon: -1.51, half: 0.0001, tags: "\"building\":\"yes\"")),
{"type":"node","id":3,"lat":52.4,"lon":-1.5}]}
"""
let buildings = try OSMBuilding.decode(Data(json.utf8))
precondition(buildings.count == 2, "Only ways with outlines are buildings")
let block = buildings.first { $0.id == 1 }!
precondition(block.levels == 5 && block.height == 15 && block.levelHeight == 3 && block.totalHeight == 15)
let shed = buildings.first { $0.id == 2 }!
precondition(shed.height == nil && shed.levels == nil && shed.totalHeight == 3, "Untagged buildings are one storey")

// Heights as OpenStreetMap writes them.
precondition(OSMBuilding.metres("12.5") == 12.5 && OSMBuilding.metres("12 m") == 12)
precondition(abs(OSMBuilding.metres("40'")! - 12.192) < 0.001)
precondition(OSMBuilding.metres("tall") == nil && OSMBuilding.metres("-3") == nil && OSMBuilding.metres("0") == nil)
precondition(OSMBuilding.levelCount("4;5") == 4 && OSMBuilding.levelCount("none") == nil)

// The scan's own building is chosen on the phone; when GPS lands outside every outline, the nearest.
precondition(OSMBuilding.ranked(buildings, around: scan).map(\.id) == [1, 2])
let street = SavedLocation(latitude: 52.4087, longitude: -1.51, accuracy: 30, address: nil)
precondition(OSMBuilding.ranked(buildings, around: street).first?.id == 2)
precondition(block.distance(from: scan) == 0 && shed.distance(from: street) > 0)

// Local metres around the scan: x east, z south, so north is -z and up on a top-down view.
let outline = block.footprint(relativeTo: scan)
precondition(outline.allSatisfy { abs(abs($0.y) - 22.23) < 0.3 && abs(abs($0.x) - 13.58) < 0.3 })
let northEast = block.footprint(relativeTo: scan)[2]
precondition(northEast.x > 0 && northEast.y < 0, "North-east corner must be +x and -z")

// Privacy: the request names a ~330 m area around a snapped point, never the scan's coordinates.
let exact = SavedLocation(latitude: 52.408123, longitude: -1.509876, accuracy: 15, address: nil)
let query = OverpassQuery(around: exact)
precondition(!query.body.contains("408123") && !query.body.contains("509876"))
precondition(query.south < exact.latitude && exact.latitude < query.north)
precondition(query.west < exact.longitude && exact.longitude < query.east)
let spanNorth = (query.north - query.south) * 111_132
let spanEast = (query.east - query.west) * 111_320 * cos(exact.latitude * .pi / 180)
precondition((250...400).contains(spanNorth) && (250...400).contains(spanEast), "The box must be ~300 m square")
let neighbour = SavedLocation(latitude: 52.40825, longitude: -1.50995, accuracy: 15, address: nil)
precondition(OverpassQuery(around: neighbour).body == query.body, "Nearby scans must be indistinguishable")

// Busy or broken servers fall through to the mirrors, and every server gets the same area-only request.
func reply(_ request: URLRequest, _ status: Int, _ body: String) -> (Data, URLResponse) {
    (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
}
var asked: [URL] = []
var bodies = Set<Data>()
let fetched = try await query.fetchData { request in
    asked.append(request.url!)
    bodies.insert(request.httpBody!)
    switch asked.count {
    case 1: throw URLError(.timedOut)
    case 2: return reply(request, 200, "<html>at capacity</html>")
    default: return reply(request, 200, json)
    }
}
precondition(asked == OverpassQuery.endpoints, "Servers must be tried in the agreed order")
precondition(bodies.count == 1 && !String(decoding: bodies.first!, as: UTF8.self).contains("408123"),
             "Every server must receive the identical area-only request")
let fetchedBuildings = try OSMBuilding.decode(fetched)
precondition(fetchedBuildings.count == 2)
do {
    _ = try await query.fetchData { request in reply(request, 504, "") }
    fatalError("All servers failing must report busy")
} catch OverpassQuery.Failure.busy {}
var offlineAttempts = 0
do {
    _ = try await query.fetchData { _ in offlineAttempts += 1; throw URLError(.notConnectedToInternet) }
    fatalError("Offline must not be reported as busy")
} catch let error as URLError where error.code == .notConnectedToInternet {}
precondition(offlineAttempts == 1, "No point trying mirrors without a connection")

// Placement stands the room's floor on the chosen storey, then turns and slides it.
let placement = BuildingPlacement(buildingID: 1, rotation: .pi / 2, offsetX: 2, offsetZ: -3, floor: 2)
let transform = placement.roomTransform(levelHeight: 3, roomFloorY: -1.4)
let feet = transform * SIMD4<Float>(0, -1.4, 0, 1)
precondition(simd_distance(SIMD3(feet.x, feet.y, feet.z), SIMD3(2, 6, -3)) < 0.001, "Room floor must sit on floor 2")
let ahead = transform * SIMD4<Float>(0, 0, -1, 0)
precondition(simd_distance(SIMD3(ahead.x, ahead.y, ahead.z), SIMD3(-1, 0, 0)) < 0.001)
precondition(placement.isValid)
precondition(!BuildingPlacement(buildingID: 1, rotation: .nan, offsetX: 0, offsetZ: 0, floor: 0).isValid)
precondition(!BuildingPlacement(buildingID: 1, rotation: 0, offsetX: 0, offsetZ: 0, floor: 500).isValid)

// The room's floor comes from the scan when it was seen, else a typical 1.4 m phone height.
let seenFloor = (0..<1000).map { _ in SIMD3<Float>(0, -1.3, 0) } + (0..<200).map { _ in SIMD3<Float>(0, -1.0, 0) }
precondition(abs(RoomModel(points: seenFloor, colors: seenFloor, floorPlan: nil).floorY + 1.3) < 0.001)
precondition(RoomModel(points: [SIMD3(0, 0.5, -2)], colors: [.zero], floorPlan: nil).floorY == -1.4)

print("PASS: OSM decode/heights/levels, on-phone building choice, ENU outline, area-only snapped query, ordered mirror fallback, placement on storey with rotation, room floor estimate.")
