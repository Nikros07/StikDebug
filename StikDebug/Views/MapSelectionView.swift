//
//  MapSelectionView.swift
//  StikDebug
//
//  Created by Stephen on 11/3/25.
//

import SwiftUI
import MapKit
import UIKit
import UniformTypeIdentifiers

private struct CoordinateSnapshot: Equatable {
    let latitude: Double
    let longitude: Double

    init(_ coordinate: CLLocationCoordinate2D) {
        latitude = coordinate.latitude
        longitude = coordinate.longitude
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

private struct RouteSearchSelection {
    let title: String
    let coordinate: CLLocationCoordinate2D
}

private enum RouteSearchField {
    case start
    case end
}

private struct RouteSimulationPlan {
    let displayCoordinates: [CLLocationCoordinate2D]
    let distance: CLLocationDistance
    let expectedTravelTime: TimeInterval
}

private enum RouteSimulationDefaults {
    static let pathSamplingDistance: CLLocationDistance = 10
    static let playbackTickInterval: TimeInterval = 0.5
    static let minimumSpeedMetersPerSecond: CLLocationSpeed = 1.0
    static let importedRouteFallbackSpeedMetersPerSecond: CLLocationSpeed = 13.4
}

private struct RoutePlaybackSample {
    let coordinate: CLLocationCoordinate2D
    let delayFromPrevious: TimeInterval
}

private struct OpenStreetMapWay {
    let geometry: [CLLocationCoordinate2D]
    let speedLimitMetersPerSecond: CLLocationSpeed
}

private enum OpenStreetMapSpeedLimitService {
    static let endpoint = URL(string: "https://overpass-api.de/api/interpreter")!
    static let copyrightURL = URL(string: "https://www.openstreetmap.org/copyright")!
    static let boundingBoxPaddingDegrees = 0.0015
    static let nearestWayThreshold: CLLocationDistance = 40
}

private struct OverpassResponse: Decodable {
    let elements: [Element]

    struct Element: Decodable {
        let tags: [String: String]?
        let geometry: [Coordinate]?
    }

    struct Coordinate: Decodable {
        let lat: Double
        let lon: Double
    }
}

private extension MKPolyline {
    var coordinateArray: [CLLocationCoordinate2D] {
        var coordinates = [CLLocationCoordinate2D](
            repeating: CLLocationCoordinate2D(latitude: 0, longitude: 0),
            count: pointCount
        )
        getCoordinates(&coordinates, range: NSRange(location: 0, length: pointCount))
        return coordinates
    }
}

private func interpolateCoordinate(
    from start: CLLocationCoordinate2D,
    to end: CLLocationCoordinate2D,
    fraction: Double
) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D(
        latitude: start.latitude + ((end.latitude - start.latitude) * fraction),
        longitude: start.longitude + ((end.longitude - start.longitude) * fraction)
    )
}

private func sampledRouteCoordinates(
    from coordinates: [CLLocationCoordinate2D],
    targetDistance: CLLocationDistance
) -> [CLLocationCoordinate2D] {
    guard coordinates.count > 1 else { return coordinates }

    var sampled = [coordinates[0]]
    for (start, end) in zip(coordinates, coordinates.dropFirst()) {
        let distance = CLLocation(latitude: start.latitude, longitude: start.longitude)
            .distance(from: CLLocation(latitude: end.latitude, longitude: end.longitude))
        let segmentCount = max(1, Int(ceil(distance / targetDistance)))
        for index in 1...segmentCount {
            let point = interpolateCoordinate(
                from: start,
                to: end,
                fraction: Double(index) / Double(segmentCount)
            )
            if sampled.last.map(CoordinateSnapshot.init) != CoordinateSnapshot(point) {
                sampled.append(point)
            }
        }
    }

    return sampled
}

private func midpointCoordinate(
    from start: CLLocationCoordinate2D,
    to end: CLLocationCoordinate2D
) -> CLLocationCoordinate2D {
    interpolateCoordinate(from: start, to: end, fraction: 0.5)
}

private func distanceAlong(_ coordinates: [CLLocationCoordinate2D]) -> CLLocationDistance {
    zip(coordinates, coordinates.dropFirst()).reduce(0) { total, pair in
        total + CLLocation(latitude: pair.0.latitude, longitude: pair.0.longitude)
            .distance(from: CLLocation(latitude: pair.1.latitude, longitude: pair.1.longitude))
    }
}

private func distanceFromPoint(
    _ point: MKMapPoint,
    toSegmentFrom start: MKMapPoint,
    to end: MKMapPoint
) -> CLLocationDistance {
    let dx = end.x - start.x
    let dy = end.y - start.y

    guard dx != 0 || dy != 0 else {
        return point.distance(to: start)
    }

    let projection = max(0, min(1, ((point.x - start.x) * dx + (point.y - start.y) * dy) / ((dx * dx) + (dy * dy))))
    let projectedPoint = MKMapPoint(
        x: start.x + (dx * projection),
        y: start.y + (dy * projection)
    )
    return point.distance(to: projectedPoint)
}

private func parseSpeedLimitMetersPerSecond(from rawValue: String) -> CLLocationSpeed? {
    let normalized = rawValue
        .lowercased()
        .split(separator: ";")
        .first?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

    guard !normalized.isEmpty else { return nil }
    guard normalized != "none",
          normalized != "signals",
          normalized != "implicit",
          normalized != "walk" else {
        return nil
    }

    let scanner = Scanner(string: normalized)
    guard let numericValue = scanner.scanDouble() else { return nil }

    if normalized.contains("mph") {
        return numericValue * 0.44704
    }
    if normalized.contains("knot") {
        return numericValue * 0.514444
    }

    return numericValue / 3.6
}

private func speedLimitMetersPerSecond(from tags: [String: String]) -> CLLocationSpeed? {
    if let maxspeed = tags["maxspeed"],
       let parsed = parseSpeedLimitMetersPerSecond(from: maxspeed) {
        return parsed
    }

    let directionalValues = [
        tags["maxspeed:forward"],
        tags["maxspeed:backward"]
    ]
        .compactMap { $0 }
        .compactMap(parseSpeedLimitMetersPerSecond(from:))

    guard !directionalValues.isEmpty else { return nil }
    return directionalValues.min()
}

private func overpassQuery(for coordinates: [CLLocationCoordinate2D]) -> String? {
    guard let first = coordinates.first else { return nil }

    var minLatitude = first.latitude
    var maxLatitude = first.latitude
    var minLongitude = first.longitude
    var maxLongitude = first.longitude

    for coordinate in coordinates.dropFirst() {
        minLatitude = min(minLatitude, coordinate.latitude)
        maxLatitude = max(maxLatitude, coordinate.latitude)
        minLongitude = min(minLongitude, coordinate.longitude)
        maxLongitude = max(maxLongitude, coordinate.longitude)
    }

    let padding = OpenStreetMapSpeedLimitService.boundingBoxPaddingDegrees
    let south = minLatitude - padding
    let west = minLongitude - padding
    let north = maxLatitude + padding
    let east = maxLongitude + padding

    let bbox = String(format: "%.6f,%.6f,%.6f,%.6f", south, west, north, east)

    return """
    [out:json][timeout:20];
    (
      way(\(bbox))[highway][maxspeed];
      way(\(bbox))[highway]["maxspeed:forward"];
      way(\(bbox))[highway]["maxspeed:backward"];
    );
    out tags geom;
    """
}

private func fetchOpenStreetMapWays(for coordinates: [CLLocationCoordinate2D]) async throws -> [OpenStreetMapWay] {
    guard let query = overpassQuery(for: coordinates) else { return [] }

    var components = URLComponents(url: OpenStreetMapSpeedLimitService.endpoint, resolvingAgainstBaseURL: false)
    components?.queryItems = [URLQueryItem(name: "data", value: query)]
    guard let url = components?.url else { return [] }

    let (data, response) = try await URLSession.shared.data(from: url)

    if let httpResponse = response as? HTTPURLResponse,
       !(200...299).contains(httpResponse.statusCode) {
        throw NSError(
            domain: "OpenStreetMapSpeedLimits",
            code: httpResponse.statusCode,
            userInfo: [NSLocalizedDescriptionKey: "Overpass returned HTTP \(httpResponse.statusCode)."]
        )
    }

    let decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)
    return decoded.elements.compactMap { element in
        guard let tags = element.tags,
              let speedLimit = speedLimitMetersPerSecond(from: tags),
              let geometry = element.geometry?.map({ CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }),
              geometry.count > 1 else {
            return nil
        }

        return OpenStreetMapWay(
            geometry: geometry,
            speedLimitMetersPerSecond: speedLimit
        )
    }
}

private func nearestSpeedLimit(
    forSegmentFrom start: CLLocationCoordinate2D,
    to end: CLLocationCoordinate2D,
    using ways: [OpenStreetMapWay]
) -> CLLocationSpeed? {
    let midpoint = MKMapPoint(midpointCoordinate(from: start, to: end))
    var bestMatch: (speed: CLLocationSpeed, distance: CLLocationDistance)?

    for way in ways {
        for (wayStart, wayEnd) in zip(way.geometry, way.geometry.dropFirst()) {
            let candidateDistance = distanceFromPoint(
                midpoint,
                toSegmentFrom: MKMapPoint(wayStart),
                to: MKMapPoint(wayEnd)
            )

            if bestMatch == nil || candidateDistance < bestMatch!.distance {
                bestMatch = (way.speedLimitMetersPerSecond, candidateDistance)
            }
        }
    }

    guard let bestMatch,
          bestMatch.distance <= OpenStreetMapSpeedLimitService.nearestWayThreshold else {
        return nil
    }

    return bestMatch.speed
}

private func buildPlaybackSamples(
    from displayCoordinates: [CLLocationCoordinate2D],
    speedWays: [OpenStreetMapWay],
    fallbackSpeedMetersPerSecond: CLLocationSpeed
) -> [RoutePlaybackSample] {
    guard let firstCoordinate = displayCoordinates.first else { return [] }

    var samples = [RoutePlaybackSample(coordinate: firstCoordinate, delayFromPrevious: 0)]

    for (start, end) in zip(displayCoordinates, displayCoordinates.dropFirst()) {
        let segmentDistance = CLLocation(latitude: start.latitude, longitude: start.longitude)
            .distance(from: CLLocation(latitude: end.latitude, longitude: end.longitude))
        guard segmentDistance > 0 else { continue }

        let speedLimit = nearestSpeedLimit(forSegmentFrom: start, to: end, using: speedWays) ?? fallbackSpeedMetersPerSecond
        let clampedSpeed = max(speedLimit, RouteSimulationDefaults.minimumSpeedMetersPerSecond)
        let segmentTravelTime = segmentDistance / clampedSpeed
        let segmentStepCount = max(1, Int(ceil(segmentTravelTime / RouteSimulationDefaults.playbackTickInterval)))
        let stepDelay = segmentTravelTime / Double(segmentStepCount)

        for index in 1...segmentStepCount {
            let coordinate = interpolateCoordinate(
                from: start,
                to: end,
                fraction: Double(index) / Double(segmentStepCount)
            )
            if samples.last.map({ CoordinateSnapshot($0.coordinate) }) != CoordinateSnapshot(coordinate) {
                samples.append(RoutePlaybackSample(coordinate: coordinate, delayFromPrevious: stepDelay))
            }
        }
    }

    return samples
}

private func prefetchRoutePlaybackSamples(
    displayCoordinates: [CLLocationCoordinate2D],
    fallbackSpeedMetersPerSecond: CLLocationSpeed
) async -> [RoutePlaybackSample] {
    let speedWays = (try? await fetchOpenStreetMapWays(for: displayCoordinates)) ?? []
    return buildPlaybackSamples(
        from: displayCoordinates,
        speedWays: speedWays,
        fallbackSpeedMetersPerSecond: fallbackSpeedMetersPerSecond
    )
}

private enum CoordinateImportError: LocalizedError {
    case emptyFile
    case noCoordinates

    var errorDescription: String? {
        switch self {
        case .emptyFile:
            return "The selected file is empty."
        case .noCoordinates:
            return "No valid coordinates were found. Use GPX, GeoJSON, JSON, CSV, or plain text with latitude and longitude values."
        }
    }
}

private enum CoordinateImportParser {
    static let supportedContentTypes: [UTType] = [
        .plainText,
        .commaSeparatedText,
        .json,
        .xml,
        UTType(filenameExtension: "gpx", conformingTo: .xml) ?? .xml,
        UTType(filenameExtension: "kml", conformingTo: .xml) ?? .xml,
        UTType(filenameExtension: "geojson", conformingTo: .json) ?? .json
    ]

    private enum CoordinateOrder {
        case latitudeLongitude
        case longitudeLatitude
    }

    static func parse(url: URL) throws -> [CLLocationCoordinate2D] {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { throw CoordinateImportError.emptyFile }

        let fileExtension = url.pathExtension.lowercased()
        if fileExtension == "json" || fileExtension == "geojson" {
            if let coordinates = try? parseJSONCoordinates(from: data),
               !coordinates.isEmpty {
                return coordinates
            }
        }

        if fileExtension == "gpx" || fileExtension == "kml" || fileExtension == "xml" {
            let coordinates = parseXMLCoordinates(from: data)
            if !coordinates.isEmpty {
                return coordinates
            }
        }

        if let text = decodedText(from: data) {
            let coordinates = parseInline(text)
            if !coordinates.isEmpty {
                return coordinates
            }
        }

        if let coordinates = try? parseJSONCoordinates(from: data),
           !coordinates.isEmpty {
            return coordinates
        }

        let coordinates = parseXMLCoordinates(from: data)
        if !coordinates.isEmpty {
            return coordinates
        }

        throw CoordinateImportError.noCoordinates
    }

    static func parseInline(_ text: String) -> [CLLocationCoordinate2D] {
        sanitized(parseTextCoordinates(from: text))
    }

    private static func decodedText(from data: Data) -> String? {
        String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .ascii)
    }

    private static func sanitized(_ coordinates: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        var result: [CLLocationCoordinate2D] = []
        for coordinate in coordinates where CLLocationCoordinate2DIsValid(coordinate) {
            if result.last.map(CoordinateSnapshot.init) == CoordinateSnapshot(coordinate) {
                continue
            }
            result.append(coordinate)
        }
        return result
    }

    private static func coordinate(
        first: Double,
        second: Double,
        order: CoordinateOrder
    ) -> CLLocationCoordinate2D? {
        let preferred: CLLocationCoordinate2D
        let fallback: CLLocationCoordinate2D

        switch order {
        case .latitudeLongitude:
            preferred = CLLocationCoordinate2D(latitude: first, longitude: second)
            fallback = CLLocationCoordinate2D(latitude: second, longitude: first)
        case .longitudeLatitude:
            preferred = CLLocationCoordinate2D(latitude: second, longitude: first)
            fallback = CLLocationCoordinate2D(latitude: first, longitude: second)
        }

        if CLLocationCoordinate2DIsValid(preferred) {
            return preferred
        }
        if CLLocationCoordinate2DIsValid(fallback) {
            return fallback
        }
        return nil
    }

    private static func parseJSONCoordinates(from data: Data) throws -> [CLLocationCoordinate2D] {
        let object = try JSONSerialization.jsonObject(with: data)
        return sanitized(coordinates(fromJSONObject: object, order: .latitudeLongitude))
    }

    private static func coordinates(
        fromJSONObject object: Any,
        order: CoordinateOrder
    ) -> [CLLocationCoordinate2D] {
        if let dictionary = object as? [String: Any] {
            if let latitude = numberValue(forAnyKey: ["latitude", "lat"], in: dictionary),
               let longitude = numberValue(forAnyKey: ["longitude", "lon", "lng"], in: dictionary),
               let coordinate = coordinate(first: latitude, second: longitude, order: .latitudeLongitude) {
                return [coordinate]
            }

            if let geometry = dictionary["geometry"] {
                return coordinates(fromJSONObject: geometry, order: order)
            }

            if let type = dictionary["type"] as? String {
                let loweredType = type.lowercased()
                if loweredType == "featurecollection",
                   let features = dictionary["features"] as? [Any] {
                    return features.flatMap { coordinates(fromJSONObject: $0, order: .longitudeLatitude) }
                }
                if loweredType == "geometrycollection",
                   let geometries = dictionary["geometries"] as? [Any] {
                    return geometries.flatMap { coordinates(fromJSONObject: $0, order: .longitudeLatitude) }
                }
                if let coordinateObject = dictionary["coordinates"] {
                    return coordinates(fromJSONObject: coordinateObject, order: .longitudeLatitude)
                }
            }

            return dictionary.values.flatMap { coordinates(fromJSONObject: $0, order: order) }
        }

        if let array = object as? [Any] {
            if array.count >= 2,
               let first = numericValue(array[0]),
               let second = numericValue(array[1]),
               let coordinate = coordinate(first: first, second: second, order: order) {
                return [coordinate]
            }

            return array.flatMap { coordinates(fromJSONObject: $0, order: order) }
        }

        return []
    }

    private static func numericValue(_ value: Any) -> Double? {
        if let number = value as? NSNumber {
            return number.doubleValue
        }
        if let string = value as? String {
            return Double(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func numberValue(forAnyKey keys: [String], in dictionary: [String: Any]) -> Double? {
        let keyedValues = Dictionary(uniqueKeysWithValues: dictionary.map { ($0.key.lowercased(), $0.value) })
        for key in keys {
            if let value = keyedValues[key],
               let number = numericValue(value) {
                return number
            }
        }
        return nil
    }

    private static func parseXMLCoordinates(from data: Data) -> [CLLocationCoordinate2D] {
        let collector = XMLCoordinateCollector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        guard parser.parse() else { return [] }
        return sanitized(collector.coordinates)
    }

    private final class XMLCoordinateCollector: NSObject, XMLParserDelegate {
        var coordinates: [CLLocationCoordinate2D] = []
        private var isCollectingKMLCoordinates = false
        private var kmlCoordinateBuffer = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let name = elementName.lowercased()
            if ["wpt", "trkpt", "rtept"].contains(name),
               let latitude = Double(attributeDict["lat"] ?? ""),
               let longitude = Double(attributeDict["lon"] ?? ""),
               let coordinate = CoordinateImportParser.coordinate(
                    first: latitude,
                    second: longitude,
                    order: .latitudeLongitude
               ) {
                coordinates.append(coordinate)
            } else if name == "coordinates" {
                isCollectingKMLCoordinates = true
                kmlCoordinateBuffer = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if isCollectingKMLCoordinates {
                kmlCoordinateBuffer += string
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard elementName.lowercased() == "coordinates" else { return }
            coordinates.append(contentsOf: CoordinateImportParser.parseKMLCoordinateText(kmlCoordinateBuffer))
            isCollectingKMLCoordinates = false
            kmlCoordinateBuffer = ""
        }
    }

    private static func parseKMLCoordinateText(_ text: String) -> [CLLocationCoordinate2D] {
        text
            .split(whereSeparator: { $0.isWhitespace })
            .compactMap { token -> CLLocationCoordinate2D? in
                let values = token
                    .split(separator: ",")
                    .compactMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                guard values.count >= 2 else { return nil }
                return coordinate(first: values[0], second: values[1], order: .longitudeLatitude)
            }
    }

    private static func parseTextCoordinates(from text: String) -> [CLLocationCoordinate2D] {
        var coordinates: [CLLocationCoordinate2D] = []
        var headerIndices: (latitude: Int, longitude: Int)?

        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let fields = splitFields(trimmed)
            if headerIndices == nil,
               let detectedHeader = detectHeader(in: fields) {
                headerIndices = detectedHeader
                continue
            }

            if let headerIndices,
               fields.indices.contains(headerIndices.latitude),
               fields.indices.contains(headerIndices.longitude),
               let latitude = numbers(in: fields[headerIndices.latitude]).first,
               let longitude = numbers(in: fields[headerIndices.longitude]).first,
               let coordinate = coordinate(first: latitude, second: longitude, order: .latitudeLongitude) {
                coordinates.append(coordinate)
                continue
            }

            let values = numbers(in: trimmed)
            if values.count >= 2,
               let coordinate = coordinate(first: values[0], second: values[1], order: .latitudeLongitude) {
                coordinates.append(coordinate)
            }
        }

        return coordinates
    }

    private static func splitFields(_ line: String) -> [String] {
        line
            .split { character in
                character == "," ||
                character == ";" ||
                character == "\t"
            }
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private static func detectHeader(in fields: [String]) -> (latitude: Int, longitude: Int)? {
        let lowered = fields.map { $0.lowercased() }
        guard let latitude = lowered.firstIndex(where: { $0 == "lat" || $0 == "latitude" }),
              let longitude = lowered.firstIndex(where: { $0 == "lon" || $0 == "lng" || $0 == "long" || $0 == "longitude" }) else {
            return nil
        }
        return (latitude, longitude)
    }

    private static func numbers(in text: String) -> [Double] {
        let pattern = #"[-+]?(?:\d+(?:\.\d*)?|\.\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let matchRange = Range(match.range, in: text) else { return nil }
            return Double(text[matchRange])
        }
    }
}

// MARK: - Bookmark Model

struct LocationBookmark: Identifiable, Codable {
    var id: UUID = UUID()
    var name: String
    var latitude: Double
    var longitude: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

// MARK: - Search Completer

@MainActor
final class LocationSearchCompleter: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var results: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func update(query: String) {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            results = []
            completer.queryFragment = ""
            return
        }
        completer.queryFragment = query
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let results = completer.results
        Task { @MainActor in self.results = results }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor in self.results = [] }
    }
}

struct LocationSimulationView: View {
    @ObservedObject private var tunnel = TunnelManager.shared
    @State private var showConnectedStatus = true
    @State private var locationConnectionNotice: String?
    @State private var connectionErrorMessage: String?
    private var isDeviceConnected: Bool {
        tunnel.isConnected && !tunnel.isStarting && tunnel.lastError == nil && connectionErrorMessage == nil
    }
    @ObservedObject private var simulationSession = LocationSimulationSession.shared
    @State private var coordinate: CLLocationCoordinate2D?
    @State private var position: MapCameraPosition = .userLocation(fallback: .automatic)

    @State private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @State private var routeLoadTask: Task<Void, Never>?
    @State private var routeSpeedPrefetchTask: Task<Void, Never>?
    @State private var routePlaybackTask: Task<Void, Never>?
    @State private var isBusy = false
    @State private var isLoadingRoute = false
    @State private var isPrefetchingRouteSpeeds = false
    @State private var isImportingCoordinates = false
    @State private var showAlert = false
    @State private var alertTitle = ""
    @State private var alertMessage = ""

    @State private var searchText = ""
    @StateObject private var searchCompleter = LocationSearchCompleter()
    @State private var showCoordinateImporter = false
    @State private var showRouteSearch = false
    @State private var routeStartSelection: RouteSearchSelection?
    @State private var routeEndSelection: RouteSearchSelection?
    @State private var routePlan: RouteSimulationPlan?
    @State private var routePolyline: MKPolyline?
    @State private var routePlaybackSamples: [RoutePlaybackSample] = []
    @AppStorage("routePace") private var routePaceRaw: String = MotionMode.walk.rawValue
    @AppStorage("fuelStop") private var fuelStopEnabled: Bool = true
    // 0 = Standardtempo des Modus, sonst Wunschtempo in km/h (nur Auto und Rennen)
    @AppStorage("routeSpeedKmh") private var routeSpeedKmh: Double = 0
    @State private var panel: ControlPanel = .place
    @State private var waitingForAirplane = false
    @StateObject private var locationProbe = LocationProbe()

    private enum ControlPanel: Hashable {
        case place, route, day
    }
    @AppStorage("motionIntensity") private var motionIntensityRaw: String = MotionIntensity.normal.rawValue
    @State private var routeFromSearch = false
    @State private var dayPlan: DayPlan?
    @State private var showDaySheet = false
    @State private var dayStatus: String?
    // 0 = ganzer Flug, sonst nur die ersten N Minuten fliegen und dann in der Luft stehen bleiben
    @State private var flightFirstMinutes = 0
    @State private var interruptedOffered = false

    // nil = "Straße" (altes Verhalten: Tempo nach Tempolimit der Straße)
    private var routeMode: MotionMode? {
        MotionMode(rawValue: routePaceRaw)
    }

    // Nur Auto und Straße brauchen die Tempolimits aus dem Internet; Gehen, Joggen und Rad starten sofort.
    private var needsRoadSpeeds: Bool {
        routeMode == nil || routeMode == .car
    }

    // "Noch 5 Tage gültig": wann die Installation neu signiert werden muss
    private var signingExpiryText: String? {
        guard let date = SigningInfo.expirationDate else { return nil }
        let seconds = date.timeIntervalSinceNow
        if seconds <= 0 { return "Signatur abgelaufen" }
        let days = Int(seconds / 86400)
        if days >= 1 {
            let unit = days == 1 ? "Tag" : "Tage"
            return "Noch \(days) \(unit) gültig"
        }
        return "Noch \(max(Int(seconds / 3600), 1)) Std. gültig"
    }

    // Tempo-Regler: Faktor auf das Standardtempo (Rennen 130 km/h, Auto 50 km/h Basis)
    private func motionSpeedFactor(for mode: MotionMode) -> Double {
        guard routeSpeedKmh >= 30 else { return 1.0 }
        switch mode {
        case .race: return routeSpeedKmh / 130.0
        case .car: return routeSpeedKmh / 50.0
        default: return 1.0
        }
    }

    private var motionHint: String {
        routeMode?.hint ?? "Straße: genau das Tempolimit, gleichmäßig, ohne Anfahren, Stopps oder Wackeln im Tempo."
    }

    private func speedProfile(from samples: [RoutePlaybackSample]) -> SpeedLimitProfile? {
        guard samples.count > 1 else { return nil }
        var ends: [Double] = []
        var speeds: [Double] = []
        var total = 0.0
        for (previous, sample) in zip(samples, samples.dropFirst()) {
            guard sample.delayFromPrevious > 0 else { continue }
            let distance = CLLocation(latitude: previous.coordinate.latitude, longitude: previous.coordinate.longitude)
                .distance(from: CLLocation(latitude: sample.coordinate.latitude, longitude: sample.coordinate.longitude))
            guard distance > 0 else { continue }
            total += distance
            ends.append(total)
            speeds.append(distance / sample.delayFromPrevious)
        }
        return ends.isEmpty ? nil : SpeedLimitProfile(ends: ends, speeds: speeds)
    }

    private var motionIntensity: MotionIntensity {
        MotionIntensity(rawValue: motionIntensityRaw) ?? .normal
    }
    @State private var routePlaybackCoordinate: CLLocationCoordinate2D?
    @State private var simulatedCoordinate: CLLocationCoordinate2D?
    @State private var routeRequestID = UUID()

    private static let routeDurationFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute]
        formatter.unitsStyle = .abbreviated
        formatter.zeroFormattingBehavior = .dropAll
        return formatter
    }()

    // Bookmarks
    @State private var bookmarks: [LocationBookmark] = []
    @State private var showBookmarks = false
    @State private var showSaveBookmark = false
    @State private var newBookmarkName = ""

    private var pairingFilePath: String {
        PairingFileStore.prepareURL().path
    }

    private var pairingExists: Bool {
        FileManager.default.fileExists(atPath: pairingFilePath)
    }

    private var deviceIP: String {
        DeviceConnectionContext.targetIPAddress
    }

    private var routeStartCoordinate: CLLocationCoordinate2D? {
        routeStartSelection?.coordinate
    }

    private var routeEndCoordinate: CLLocationCoordinate2D? {
        routeEndSelection?.coordinate
    }

    private var hasActiveSimulation: Bool {
        simulationSession.isActive || simulatedCoordinate != nil || routePlaybackTask != nil
    }

    private var isRouteRunning: Bool {
        routePlaybackTask != nil || simulationSession.routeCoordinates != nil
    }

    private var hasRouteContext: Bool {
        routeStartSelection != nil ||
        routeEndSelection != nil ||
        routePlan != nil ||
        isLoadingRoute ||
        isPrefetchingRouteSpeeds ||
        routePlaybackCoordinate != nil ||
        simulationSession.routeCoordinates != nil
    }

    private var displayedRouteCoordinate: CLLocationCoordinate2D? {
        simulationSession.routeCoordinates == nil ? routePlaybackCoordinate : simulationSession.coordinate
    }

    private var routeSummaryText: String? {
        guard let routePlan else { return nil }
        let distanceText = Measurement(
            value: routePlan.distance / 1000,
            unit: UnitLength.kilometers
        ).formatted(.measurement(width: .abbreviated, usage: .road))
        let etaSeconds: Double
        if routeMode == .car && routeSpeedKmh >= 30 {
            etaSeconds = routePlan.distance / (routeSpeedKmh / 3.6) * 1.1
        } else if routeMode == .car {
            etaSeconds = routePlan.expectedTravelTime * 1.15
        } else {
            etaSeconds = routeMode.map { routePlan.distance / ($0.averageSpeed * motionSpeedFactor(for: $0)) } ?? routePlan.expectedTravelTime
        }
        let durationText = Self.routeDurationFormatter.string(from: etaSeconds)
        if let durationText, !durationText.isEmpty {
            return "\(distanceText) • ETA \(durationText)"
        }
        return distanceText
    }

    private var routeStatusText: String {
        if simulationSession.routeCoordinates != nil {
            return "Route läuft."
        }
        if isLoadingRoute {
            return "Route wird berechnet …"
        }
        if isPrefetchingRouteSpeeds {
            return "Tempolimits werden geladen …"
        }
        if routePlan != nil {
            return "Route bereit."
        }
        if routeStartSelection != nil || routeEndSelection != nil {
            return "Wähle Start und Ziel."
        }
        return "Plane eine Route im Reiter Route."
    }

    private var routeAttributionLink: some View {
        Link(
            "Speed limit data © OpenStreetMap contributors (ODbL)",
            destination: OpenStreetMapSpeedLimitService.copyrightURL
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private var searchResultsListBase: some View {
        List(searchCompleter.results.prefix(5), id: \.self) { result in
            Button {
                selectSearchResult(result)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(result.title)
                        .font(.subheadline)
                    if !result.subtitle.isEmpty {
                        Text(result.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.plain)
        .frame(maxHeight: 350)
        .scrollDisabled(true)
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    @ViewBuilder
    private var searchResultsList: some View {
        if #available(iOS 26, *) {
            searchResultsListBase
                .glassEffect(in: .rect(cornerRadius: 12))
        } else {
            searchResultsListBase
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            MapReader { proxy in
                Map(position: $position) {
                    if hasRouteContext {
                        if let routePolyline {
                            MapPolyline(routePolyline)
                                .stroke(.blue.opacity(0.8), lineWidth: 5)
                        }
                        if let routeStartCoordinate {
                            Marker("Start", coordinate: routeStartCoordinate)
                                .tint(.green)
                        }
                        if let routeEndCoordinate {
                            Marker("End", coordinate: routeEndCoordinate)
                                .tint(.red)
                        }
                        if let displayedRouteCoordinate {
                            Marker("Current", coordinate: displayedRouteCoordinate)
                                .tint(.blue)
                        }
                    } else if let coordinate {
                        Marker("Pin", coordinate: coordinate)
                            .tint(.red)
                    }
                }
                .mapStyle(.standard(elevation: .realistic))
                .onTapGesture { point in
                    if let loc = proxy.convert(point, from: .local) {
                        applySelection(loc)
                    }
                }
                .mapControls {
                    MapCompass()
                }
            }
                .ignoresSafeArea()
                .onChange(of: coordinate.map(CoordinateSnapshot.init)) { _, new in
                    if let new {
                        position = .region(
                            MKCoordinateRegion(
                                center: new.coordinate,
                                latitudinalMeters: 1000,
                                longitudinalMeters: 1000
                            )
                        )
                    }
                }

            VStack(spacing: 0) {
                HStack {
                    if let expiry = signingExpiryText {
                        Text(expiry)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.regularMaterial, in: Capsule())
                    }
                    Spacer()
                    resetToRealButton
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                Spacer()
            }

            VStack(spacing: 0) {
                if !searchCompleter.results.isEmpty {
                    searchResultsList
                }

                Spacer()

                VStack(spacing: 12) {
                    if isImportingCoordinates {
                        ProgressView("Importing coordinates…")
                            .font(.footnote)
                    }

                    if waitingForAirplane {
                        airplaneWaitPanel
                    }

                    if isRouteRunning {
                        runningPanel
                    } else {
                        panelPicker
                        switch panel {
                        case .place:
                            if hasRouteContext {
                                Text("Eine Route ist geplant. Wechsle zum Reiter Route oder tippe auf die Karte für einen einzelnen Ort.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            } else {
                                pinControls
                            }
                        case .route:
                            routePanel
                        case .day:
                            dayPanel
                        }
                    }
                }
                .padding(16)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 34, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
                .padding(.bottom, 12)
                .padding(.horizontal, 12)
            }
        }
        .safeAreaInset(edge: .top) {
            if locationConnectionNotice != nil || !isDeviceConnected || showConnectedStatus || tunnel.connectionNotice != nil {
                Group {
                    if let notice = locationConnectionNotice {
                        Label(notice, systemImage: "airplane")
                            .font(.subheadline)
                            .foregroundStyle(.green)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        DeviceConnectionStatusView(errorMessage: connectionErrorMessage)
                    }
                }
                    .padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal)
            }
        }
        .task(id: isDeviceConnected) {
            showConnectedStatus = true
            guard isDeviceConnected else { return }
            do {
                try await Task.sleep(for: .seconds(3))
                showConnectedStatus = false
            } catch {}
        }
        .onReceive(NotificationCenter.default.publisher(for: .locationTunnelConnected).receive(on: DispatchQueue.main)) { notification in
            locationConnectionNotice = notification.object as? String
        }
        .task(id: locationConnectionNotice) {
            guard locationConnectionNotice != nil else { return }
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            locationConnectionNotice = nil
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarLeading) {
                Button {
                    showBookmarks = true
                } label: {
                    Image(systemName: "bookmark.fill")
                }

            }
            ToolbarItem(placement: .topBarTrailing) {
                TextField("Ort oder Koordinaten …", text: $searchText)
                    .padding(.leading, 6)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onChange(of: searchText) { oldValue, newValue in
                        searchCompleter.update(query: newValue)
                        // Eingefügte Koordinaten sofort übernehmen (der Text springt um mehrere Zeichen auf einmal)
                        if newValue.count - oldValue.count >= 6, !CoordinateText.lines(from: newValue).isEmpty {
                            applyCoordinatesFromSearchText()
                        }
                    }
                    .onSubmit {
                        applyCoordinatesFromSearchText()
                    }
            }
        }
        .onChange(of: hasRouteContext) { _, hasRoute in
            if hasRoute { panel = .route }
        }
        .onChange(of: showDaySheet) { _, shown in
            if shown { panel = .day }
        }
        .onChange(of: routePaceRaw) { old, new in
            // Routen aus der Suche passend zur neuen Fortbewegung neu berechnen (Importe bleiben unverändert)
            let oldDriving = old == "road" || MotionMode(rawValue: old)?.isDriving == true
            let newDriving = new == "road" || MotionMode(rawValue: new)?.isDriving == true
            if oldDriving != newDriving && routeFromSearch && !isRouteRunning && !isBusy && routeStartSelection != nil && routeEndSelection != nil {
                refreshRoute()
            }
        }
        .sheet(isPresented: $showDaySheet) {
            if let plan = dayPlan {
                DayPlanSheet(plan: plan) { scale in startDay(plan, timeScale: scale) }
            }
        }
        .alert(alertTitle, isPresented: $showAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(alertMessage)
        }
        .alert("Save Bookmark", isPresented: $showSaveBookmark) {
            TextField("Name", text: $newBookmarkName)
            Button("Save") { addBookmark() }
            Button("Cancel", role: .cancel) { newBookmarkName = "" }
        } message: {
            Text("Enter a name for this location.")
        }
        .sheet(isPresented: $showBookmarks) {
            BookmarksView(bookmarks: $bookmarks) { bookmark in
                applySelection(bookmark.coordinate)
                showBookmarks = false
            } onDelete: { offsets in
                bookmarks.remove(atOffsets: offsets)
                saveBookmarks()
            }
        }
        .sheet(isPresented: $showRouteSearch) {
            RouteSearchSheet(
                initialStart: routeStartSelection,
                initialEnd: routeEndSelection
            ) { startSelection, endSelection in
                routeStartSelection = startSelection
                routeEndSelection = endSelection
                refreshRoute()
            }
        }
        .fileImporter(
            isPresented: $showCoordinateImporter,
            allowedContentTypes: CoordinateImportParser.supportedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            importCoordinates(result)
        }
        .onReceive(NotificationCenter.default.publisher(for: .dayPlanReceived).receive(on: DispatchQueue.main)) { _ in
            takePendingDayPlan()
        }
        .onAppear {
            takePendingDayPlan()
            offerInterruptedDay()
            loadBookmarks()
            if let routeCoordinates = simulationSession.routeCoordinates {
                coordinate = nil
                routePolyline = makeRoutePolyline(for: routeCoordinates)
                routeStartSelection = routeCoordinates.first.map {
                    RouteSearchSelection(title: "Route Start", coordinate: $0)
                }
                routeEndSelection = routeCoordinates.last.map {
                    RouteSearchSelection(title: "Route End", coordinate: $0)
                }
                if let routePolyline {
                    position = .rect(routePolyline.boundingMapRect)
                }
            } else if let activeCoordinate = simulationSession.coordinate {
                coordinate = activeCoordinate
                simulatedCoordinate = activeCoordinate
            }
        }
        .onDisappear {
            locationConnectionNotice = nil
            if !isRouteRunning {
                endBackgroundTask()
            }
        }
    }

    // MARK: - Bookmarks

    private func loadBookmarks() {
        guard let data = UserDefaults.standard.data(forKey: "locationBookmarks"),
              let decoded = try? JSONDecoder().decode([LocationBookmark].self, from: data) else { return }
        bookmarks = decoded
    }

    private func saveBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: "locationBookmarks")
        }
    }

    private func addBookmark() {
        guard let coord = coordinate else { return }
        let name = newBookmarkName.trimmingCharacters(in: .whitespacesAndNewlines)
        let bookmark = LocationBookmark(
            name: name.isEmpty ? String(format: "%.4f, %.4f", coord.latitude, coord.longitude) : name,
            latitude: coord.latitude,
            longitude: coord.longitude
        )
        bookmarks.append(bookmark)
        saveBookmarks()
        newBookmarkName = ""
    }

    private func setRoutePlan(_ plan: RouteSimulationPlan?) {
        routePlan = plan
        routePolyline = plan.flatMap { makeRoutePolyline(for: $0.displayCoordinates) }
    }

    private func makeRoutePolyline(for coordinates: [CLLocationCoordinate2D]) -> MKPolyline? {
        guard coordinates.count > 1 else { return nil }
        return coordinates.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return nil }
            return MKPolyline(coordinates: baseAddress, count: buffer.count)
        }
    }

    // MARK: - Location

    private func selectSearchResult(_ result: MKLocalSearchCompletion) {
        searchText = ""
        searchCompleter.results = []

        let request = MKLocalSearch.Request(completion: result)
        MKLocalSearch(request: request).start { response, _ in
            if let item = response?.mapItems.first {
                applySelection(item.placemark.coordinate)
            }
        }
    }

    // "48,1374 11,5755" oder "48,1374; 11,5755" (deutsches Dezimalkomma) wird zu "48.1374, 11.5755"
    private func normalizedCoordinateSearch(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = #"^(-?\d{1,3}),(\d+)[\s;]+(-?\d{1,3}),(\d+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              match.numberOfRanges == 5 else {
            return text
        }
        func group(_ index: Int) -> String {
            guard let range = Range(match.range(at: index), in: trimmed) else { return "" }
            return String(trimmed[range])
        }
        return "\(group(1)).\(group(2)), \(group(3)).\(group(4))"
    }

    private func applyCoordinatesFromSearchText() {
        let lines = CoordinateText.lines(from: searchText)
        let input = lines.isEmpty ? normalizedCoordinateSearch(searchText) : lines.joined(separator: "\n")
        let importedCoordinates = CoordinateImportParser.parseInline(input)
        guard !importedCoordinates.isEmpty else { return }

        searchText = ""
        searchCompleter.results = []
        applyImportedCoordinates(importedCoordinates, sourceName: "Imported")
    }

    // Koordinaten aus dem Text der Zwischenablage übernehmen (eine Zeile = Ort, mehrere Zeilen = Route)
    private func pasteCoordinates(_ text: String) {
        let lines = CoordinateText.lines(from: text)
        let input = lines.isEmpty ? normalizedCoordinateSearch(text) : lines.joined(separator: "\n")
        let coordinates = CoordinateImportParser.parseInline(input)
        guard !coordinates.isEmpty else {
            alertTitle = "Keine Koordinaten gefunden"
            alertMessage = "Im eingefügten Text stehen keine Koordinaten. Beispiel: 48.137430, 11.575490"
            showAlert = true
            return
        }
        applyImportedCoordinates(coordinates, sourceName: "Eingefügt")
    }

    private func importCoordinates(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let sourceName = url.deletingPathExtension().lastPathComponent
            isImportingCoordinates = true

            Task {
                do {
                    let loadedPlan: DayPlan? = try await Task.detached(priority: .userInitiated) {
                        try DayPlanFile.load(url: url)
                    }.value
                    if let loadedPlan {
                        await MainActor.run {
                            isImportingCoordinates = false
                            dayPlan = loadedPlan
                            showDaySheet = true
                        }
                        return
                    }

                    let coordinates = try await Task.detached(priority: .userInitiated) {
                        try CoordinateImportParser.parse(url: url)
                    }.value

                    await MainActor.run {
                        isImportingCoordinates = false
                        applyImportedCoordinates(
                            coordinates,
                            sourceName: sourceName.isEmpty ? "Imported" : sourceName
                        )
                    }
                } catch {
                    await MainActor.run {
                        isImportingCoordinates = false
                        showImportError(error)
                    }
                }
            }
        case .failure(let error):
            showImportError(error)
        }
    }

    private func applyImportedCoordinates(
        _ importedCoordinates: [CLLocationCoordinate2D],
        sourceName: String
    ) {
        guard !isRouteRunning else { return }

        let coordinates = importedCoordinates.filter(CLLocationCoordinate2DIsValid)
        guard let firstCoordinate = coordinates.first else {
            showImportError(CoordinateImportError.noCoordinates)
            return
        }

        if coordinates.count == 1 {
            applySelection(firstCoordinate)
            return
        }

        routeLoadTask?.cancel()
        routeLoadTask = nil
        routeSpeedPrefetchTask?.cancel()
        routeSpeedPrefetchTask = nil
        routeRequestID = UUID()
        routeFromSearch = false
        setRoutePlan(nil)
        routePlaybackSamples = []
        routePlaybackCoordinate = nil
        isLoadingRoute = false
        isPrefetchingRouteSpeeds = false
        coordinate = nil

        let displayCoordinates = sampledRouteCoordinates(
            from: coordinates,
            targetDistance: RouteSimulationDefaults.pathSamplingDistance
        )

        guard displayCoordinates.count > 1,
              let lastCoordinate = displayCoordinates.last else {
            applySelection(firstCoordinate)
            return
        }

        let distance = distanceAlong(displayCoordinates)
        let fallbackSpeed = RouteSimulationDefaults.importedRouteFallbackSpeedMetersPerSecond
        routeStartSelection = RouteSearchSelection(title: "\(sourceName) Start", coordinate: firstCoordinate)
        routeEndSelection = RouteSearchSelection(title: "\(sourceName) End", coordinate: lastCoordinate)
        setRoutePlan(RouteSimulationPlan(
            displayCoordinates: displayCoordinates,
            distance: distance,
            expectedTravelTime: distance / fallbackSpeed
        ))

        if let routePolyline {
            position = .rect(routePolyline.boundingMapRect)
        }

        let requestID = UUID()
        routeRequestID = requestID
        isPrefetchingRouteSpeeds = true
        routeSpeedPrefetchTask = Task.detached(priority: .utility) {
            let playbackSamples = await prefetchRoutePlaybackSamples(
                displayCoordinates: displayCoordinates,
                fallbackSpeedMetersPerSecond: fallbackSpeed
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard routeRequestID == requestID else { return }
                routePlaybackSamples = playbackSamples
                isPrefetchingRouteSpeeds = false
            }
        }
    }

    private func showImportError(_ error: Error) {
        alertTitle = "Import Failed"
        alertMessage = error.localizedDescription
        showAlert = true
    }

    @ViewBuilder
    private var pinControls: some View {
        if let coord = coordinate {
            Text(String(format: "%.6f, %.6f", coord.latitude, coord.longitude))
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Button("Stop", action: clear)
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .disabled(!pairingExists || isBusy || !hasActiveSimulation)

                Button("Standort setzen", action: simulate)
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                    .disabled(!pairingExists || isBusy || isLoadingRoute)

                Button {
                    showSaveBookmark = true
                } label: {
                    Image(systemName: "bookmark")
                }
                .buttonStyle(.bordered)
                .tint(.blue)
                .disabled(isRouteRunning)

                // Pin wieder von der Karte nehmen (ein gesetzter Standort bleibt, bis du Stop oder Echter Standort tippst)
                Button {
                    coordinate = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.bordered)
                .tint(.secondary)
                .disabled(isRouteRunning || isBusy)
                .accessibilityLabel("Pin entfernen")
            }

            flightMenu(pin: coord)
        } else {
            Text("Tippe auf die Karte, suche oben oder füge Koordinaten ein")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            pasteCoordinatesButton

            flightMenu(pin: nil)
        }
    }

    // Flug: nur sichtbar, wenn schon ein Ort gesetzt ist (von dort geht es los)
    @ViewBuilder
    private func flightMenu(pin: CLLocationCoordinate2D?) -> some View {
        if hasActiveSimulation && !isRouteRunning {
            Menu {
                Picker("Flugdauer", selection: $flightFirstMinutes) {
                    Text("Ganzer Flug").tag(0)
                    Text("Nur erste 2 Min").tag(2)
                    Text("Nur erste 5 Min").tag(5)
                    Text("Nur erste 10 Min").tag(10)
                }
                Divider()
                if let pin {
                    Button("Zum Pin fliegen") { startFlight(to: pin, name: "Pin") }
                }
                ForEach(FlightPath.popular) { place in
                    Button(place.name) { startFlight(to: place.coordinate, name: place.name) }
                }
            } label: {
                Label("Fliegen nach …", systemImage: "airplane")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!pairingExists || isBusy)
        }
    }

    // Fortbewegung als Symbolzeile, darunter Erklärung und Stärke
    private var motionControls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                ForEach(MotionMode.selectable) { mode in
                    let selected = routePaceRaw == mode.rawValue || (mode == .car && routePaceRaw == "road")
                    Button {
                        routePaceRaw = mode.rawValue
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: mode.icon)
                                .font(.title3)
                            Text(mode.title)
                                .font(.caption2.weight(.medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(selected ? Color.accentColor : Color.secondary.opacity(0.15))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(motionHint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if routePaceRaw == "road" || routeMode == .car {
                Toggle("Genau Tempolimit (Straße)", isOn: Binding(
                    get: { routePaceRaw == "road" },
                    set: { routePaceRaw = $0 ? "road" : MotionMode.car.rawValue }
                ))
                .font(.subheadline)
            }

            if routeMode == .car || routeMode == .race {
                VStack(spacing: 2) {
                    HStack {
                        Text("Tempo")
                        Spacer()
                        Text(routeSpeedKmh >= 30 ? "\(Int(routeSpeedKmh)) km/h" : "Standard")
                            .foregroundStyle(.secondary)
                        if routeSpeedKmh >= 30 {
                            Button("Standard") { routeSpeedKmh = 0 }
                                .font(.caption)
                        }
                    }
                    .font(.subheadline)
                    Slider(
                        value: Binding(
                            get: { routeSpeedKmh >= 30 ? routeSpeedKmh : (routeMode == .race ? 130 : 50) },
                            set: { routeSpeedKmh = ($0 / 5).rounded() * 5 }
                        ),
                        in: 30...130,
                        step: 5
                    )
                }
            }

            if routeMode == .race {
                Toggle("Tankstopp unterwegs (3–8 min)", isOn: $fuelStopEnabled)
                    .font(.subheadline)
            }

            Picker("Stärke", selection: $motionIntensityRaw) {
                ForEach(MotionIntensity.allCases) { level in
                    Text(level.title).tag(level.rawValue)
                }
            }
            .pickerStyle(.segmented)
        }
        .disabled(isRouteRunning)
    }

    // Nur Mobilfunk: die App versucht im Takt zu verbinden, bis der Flugmodus an ist
    private var airplaneWaitPanel: some View {
        VStack(spacing: 8) {
            Label("Warte auf Verbindung", systemImage: "airplane")
                .font(.headline)
            Text("Du hast nur Mobilfunk. Lass LocalDevVPN an und schalte jetzt den Flugmodus ein. Sobald die Verbindung steht, setzt die App den Standort. Danach kannst du den Flugmodus wieder ausschalten.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            ProgressView()
            Button("Abbrechen") {
                LocationErrorHelp.cancelWait = true
            }
            .buttonStyle(.bordered)
        }
    }

    private var panelPicker: some View {
        Picker("Bereich", selection: $panel) {
            Text("Ort").tag(ControlPanel.place)
            Text("Route").tag(ControlPanel.route)
            Text("Tag").tag(ControlPanel.day)
        }
        .pickerStyle(.segmented)
    }

    private var pasteCoordinatesButton: some View {
        PasteButton(payloadType: String.self) { strings in
            if let text = strings.first {
                pasteCoordinates(text)
            }
        }
        .buttonBorderShape(.capsule)
        .labelStyle(.titleAndIcon)
        .tint(.blue)
        .disabled(isRouteRunning || isBusy)
    }

    // Reiter Route: ohne Route Planen/Einfügen anbieten, mit Route die Bedienung
    @ViewBuilder
    private var routePanel: some View {
        if hasRouteContext {
            routeControls
        } else {
            VStack(spacing: 10) {
                Text("Start und Ziel suchen, Koordinaten einfügen oder eine Datei laden (GPX, KML, CSV).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Button {
                    showRouteSearch = true
                } label: {
                    Label("Route planen", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isBusy)

                HStack(spacing: 10) {
                    pasteCoordinatesButton
                    Button {
                        showCoordinateImporter = true
                    } label: {
                        Label("Datei laden", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    .clipShape(Capsule())
                    .disabled(isBusy || isImportingCoordinates)
                }
            }
        }
    }

    // Reiter Tag: Datei laden oder den geladenen Tag ansehen und starten
    @ViewBuilder
    private var dayPanel: some View {
        if let plan = dayPlan {
            VStack(spacing: 10) {
                Text(plan.name ?? "Tag")
                    .font(.headline)
                Text("\(plan.schritte.count) Schritte")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button {
                    showDaySheet = true
                } label: {
                    Label("Tag ansehen und starten", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isBusy)

                Button("Anderen Tag laden") {
                    showCoordinateImporter = true
                }
                .font(.subheadline)
                .disabled(isBusy || isImportingCoordinates)
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "calendar.badge.plus")
                    .font(.system(size: 34))
                    .foregroundStyle(Color.accentColor)
                Text("Tag importieren")
                    .font(.headline)
                Text("Links von der Website „Orte“ öffnen die App von selbst. Du kannst auch eine Datei wählen.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    showCoordinateImporter = true
                } label: {
                    Label("Datei wählen", systemImage: "doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isBusy || isImportingCoordinates)
            }
        }
    }

    // Während eine Route oder ein Tag läuft: eine ruhige Ansicht mit Status und Stop
    private var runningPanel: some View {
        VStack(spacing: 12) {
            Text(dayStatus ?? "Route läuft")
                .font(.headline)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            ProgressView()
                .controlSize(.regular)

            Text(locationProbe.summary)
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if routeMode?.isDriving == true {
                Text("Für das Auto-Symbol in Snap Map: Snapchat öffnen und einige Minuten gleichmäßig fahren. Snap aktualisiert das Symbol oft erst beim Öffnen der App.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button(action: clear) {
                Label("Stop", systemImage: "stop.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(.red)
            .disabled(!pairingExists || isBusy)
        }
        .onAppear { locationProbe.start() }
        .onDisappear { locationProbe.stop() }
    }

    // Immer sichtbarer Knopf: stoppt alles (Route, Pin, Tagesplan) und stellt den echten Standort wieder her.
    private var resetToRealButton: some View {
        Button(action: clear) {
            Label("Echter Standort", systemImage: "location.fill")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 6)
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
        .clipShape(Capsule())
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        .disabled(!pairingExists || isBusy)
    }

    private var routeControls: some View {
        VStack(spacing: 10) {
            Text(routeStatusText)
                .font(.footnote)
                .foregroundStyle(.secondary)

            if let dayStatus {
                Text(dayStatus)
                    .font(.footnote.weight(.semibold))
                    .multilineTextAlignment(.center)
            }

            if isLoadingRoute || isPrefetchingRouteSpeeds {
                ProgressView()
                    .controlSize(.small)
            } else if let routeSummaryText {
                Text(routeSummaryText)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
            }

            routeAttributionLink

            motionControls

            HStack(spacing: 12) {
                Button("Stop", action: clear)
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .disabled(!pairingExists || isBusy || !hasActiveSimulation)

                Button("Los", action: simulateRoute)
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                    .disabled(
                        !pairingExists ||
                        isBusy ||
                        isLoadingRoute ||
                        routePlan == nil ||
                        (needsRoadSpeeds && (isPrefetchingRouteSpeeds || routePlaybackSamples.isEmpty))
                    )

                Button("Zurücksetzen", action: resetRouteSelection)
                    .buttonStyle(.bordered)
                    .disabled(isBusy || isRouteRunning)
            }
        }
    }

    private func simulate() {
        guard pairingExists, let coord = coordinate, !isBusy else { return }
        runLocationCommand(
            errorTitle: "Standort konnte nicht gesetzt werden",
            errorMessage: { code in
                "Could not simulate location (error \(code)). Make sure the device is connected and the DDI is mounted."
            },
            operation: { locationUpdateCode(for: coord) },
            waitForAirplane: true
        ) {
            routePlaybackCoordinate = nil
            beginBackgroundTask()
            LocationSimulationSession.shared.clearRoute()
            startResendLoop(with: coord)
        }
    }

    private func simulateRoute() {
        guard pairingExists,
              let routePlan,
              let firstCoordinate = routePlaybackSamples.first?.coordinate ?? routePlan.displayCoordinates.first,
              !isBusy else {
            return
        }
        stopResendLoop()
        cancelRoutePlayback(resetMarker: false)
        runLocationCommand(
            errorTitle: "Route konnte nicht gestartet werden",
            errorMessage: { code in
                "Could not start route simulation (error \(code)). Make sure the device is connected and the DDI is mounted."
            },
            operation: { locationUpdateCode(for: firstCoordinate) },
            waitForAirplane: true
        ) {
            beginBackgroundTask()
            let routeID = LocationSimulationSession.shared.startRoute(
                at: firstCoordinate,
                coordinates: routePlan.displayCoordinates
            )
            simulatedCoordinate = nil
            routePlaybackCoordinate = firstCoordinate
            startRoutePlayback(routeID: routeID)
        }
    }

    private func runLocationCommand(
        errorTitle: String,
        errorMessage: @escaping (Int32) -> String,
        operation: @escaping () -> Int32,
        waitForAirplane: Bool = false,
        onSuccess: @escaping () -> Void
    ) {
        isBusy = true
        LocationErrorHelp.cancelWait = false
        let targetIP = deviceIP
        LocationSimulationCommandQueue.shared.async {
            var attemptCode = operation()
            // Nur Mobilfunk: auf den Flugmodus warten und alle 2 Sekunden neu versuchen (bis zu 2 Minuten)
            if waitForAirplane, attemptCode == 3,
               let conditions = ConnectionDiagnostics.networkConditions(), conditions.cellular, !conditions.wifi {
                LocationErrorHelp.cancelWait = false
                DispatchQueue.main.async { waitingForAirplane = true }
                let deadline = Date().addingTimeInterval(120)
                while attemptCode != 0 && Date() < deadline && !LocationErrorHelp.cancelWait {
                    Thread.sleep(forTimeInterval: 2)
                    attemptCode = operation()
                }
                DispatchQueue.main.async { waitingForAirplane = false }
            }
            let code = attemptCode
            // Ursache prüfen, solange wir noch im Hintergrund sind (dauert kurz)
            let help: String? = code == 0 ? nil : LocationErrorHelp.text(for: code, targetIP: targetIP)
            DispatchQueue.main.async {
                isBusy = false
                if code != 0 && LocationErrorHelp.cancelWait {
                    LocationErrorHelp.cancelWait = false
                    return
                }
                if code == 0 {
                    connectionErrorMessage = nil
                    onSuccess()
                } else {
                    alertTitle = errorTitle
                    alertMessage = help ?? errorMessage(code)
                    connectionErrorMessage = "Code \(code): \(errorMessage(code))"
                    locationConnectionNotice = nil
                    showAlert = true
                }
            }
        }
    }

    private func clear() {
        guard pairingExists, !isBusy else { return }
        routeLoadTask?.cancel()
        routeLoadTask = nil
        routeSpeedPrefetchTask?.cancel()
        routeSpeedPrefetchTask = nil
        isLoadingRoute = false
        isPrefetchingRouteSpeeds = false
        cancelRoutePlayback(resetMarker: true)
        stopResendLoop()
        dayStatus = nil
        DayRunStore.clear()
        LocationSimulationSession.shared.clearRoute()
        runLocationCommand(
            errorTitle: "Clear Failed",
            errorMessage: { code in "Could not clear simulated location (error \(code))." },
            operation: clear_simulated_location
        ) {
            endBackgroundTask()
            LocationSimulationSession.shared.stop()
            locationConnectionNotice = nil
        }
    }

    private func beginBackgroundTask() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask { endBackgroundTask() }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    private func startResendLoop(with coordinate: CLLocationCoordinate2D) {
        simulatedCoordinate = coordinate
        LocationSimulationSession.shared.startResending(at: coordinate) {
            LocationSimulationCommandQueue.shared.async {
                _ = locationUpdateCode(for: coordinate)
            }
        }
    }

    private func stopResendLoop() {
        LocationSimulationSession.shared.pauseResending()
        simulatedCoordinate = nil
    }

    private func cancelRoutePlayback(resetMarker: Bool) {
        routePlaybackTask?.cancel()
        routePlaybackTask = nil
        if resetMarker {
            routePlaybackCoordinate = nil
        }
    }

    private func applySelection(_ coordinate: CLLocationCoordinate2D) {
        guard !isRouteRunning else { return }
        if hasRouteContext && panel != .place { return }
        if hasRouteContext {
            resetRouteSelection()
        }
        self.coordinate = coordinate
    }

    private func resetRouteSelection() {
        routeLoadTask?.cancel()
        routeLoadTask = nil
        routeSpeedPrefetchTask?.cancel()
        routeSpeedPrefetchTask = nil
        routeRequestID = UUID()
        setRoutePlan(nil)
        routeStartSelection = nil
        routeEndSelection = nil
        routePlaybackSamples = []
        routePlaybackCoordinate = nil
        isLoadingRoute = false
        isPrefetchingRouteSpeeds = false
    }

    private func refreshRoute() {
        routeLoadTask?.cancel()
        routeSpeedPrefetchTask?.cancel()
        setRoutePlan(nil)
        routePlaybackSamples = []

        guard let routeStart = routeStartSelection?.coordinate,
              let routeEnd = routeEndSelection?.coordinate else {
            isLoadingRoute = false
            isPrefetchingRouteSpeeds = false
            return
        }

        let requestID = UUID()
        routeRequestID = requestID
        isLoadingRoute = true
        isPrefetchingRouteSpeeds = false

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: routeStart))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: routeEnd))
        request.requestsAlternateRoutes = false
        request.transportType = (routeMode?.isDriving ?? true) ? .automobile : .walking
        routeFromSearch = true

        routeLoadTask = Task {
            do {
                let response = try await MKDirections(request: request).calculate()
                guard !Task.isCancelled else { return }
                guard let route = response.routes.first else {
                    throw NSError(
                        domain: "RouteSimulation",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "No drivable route was returned."]
                    )
                }

                let displayCoordinates = sampledRouteCoordinates(
                    from: route.polyline.coordinateArray,
                    targetDistance: RouteSimulationDefaults.pathSamplingDistance
                )
                let routePlan = RouteSimulationPlan(
                    displayCoordinates: displayCoordinates,
                    distance: route.distance,
                    expectedTravelTime: route.expectedTravelTime
                )

                await MainActor.run {
                    guard routeRequestID == requestID else { return }
                    self.setRoutePlan(routePlan)
                    isLoadingRoute = false
                    isPrefetchingRouteSpeeds = true
                    if let routePolyline {
                        position = .rect(routePolyline.boundingMapRect)
                    }
                }

                let fallbackSpeed = route.expectedTravelTime > 0
                    ? route.distance / route.expectedTravelTime
                    : 13.4

                await MainActor.run {
                    guard routeRequestID == requestID else { return }
                    routeSpeedPrefetchTask?.cancel()
                    routeSpeedPrefetchTask = Task.detached(priority: .utility) {
                        let playbackSamples = await prefetchRoutePlaybackSamples(
                            displayCoordinates: displayCoordinates,
                            fallbackSpeedMetersPerSecond: fallbackSpeed
                        )
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            guard routeRequestID == requestID else { return }
                            routePlaybackSamples = playbackSamples
                            isPrefetchingRouteSpeeds = false
                        }
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard routeRequestID == requestID else { return }
                    isLoadingRoute = false
                    isPrefetchingRouteSpeeds = false
                }
            } catch {
                await MainActor.run {
                    guard routeRequestID == requestID else { return }
                    isLoadingRoute = false
                    isPrefetchingRouteSpeeds = false
                    alertTitle = "Route Failed"
                    alertMessage = error.localizedDescription
                    showAlert = true
                }
            }
        }
    }

    // MARK: Tagesplan

    // Wurde die App mitten im Tag beendet, bietet sie an, ab dem unterbrochenen Schritt fortzusetzen (ein Tipp auf "Tag starten")
    private func offerInterruptedDay() {
        guard !interruptedOffered, dayPlan == nil, !isRouteRunning, let run = DayRunStore.load() else { return }
        if Date().timeIntervalSince(run.savedAt) > 24 * 3600 {
            DayRunStore.clear()
            return
        }
        let remaining = Array(run.plan.schritte.dropFirst(run.nextIndex))
        guard !remaining.isEmpty else {
            DayRunStore.clear()
            return
        }
        interruptedOffered = true
        var resumed = run.plan
        resumed.schritte = remaining
        resumed.name = (run.plan.name ?? "Tag") + " (fortsetzen ab Schritt \(run.nextIndex + 1))"
        dayPlan = resumed
        showDaySheet = true
    }

    // Tag, der per Link (stikdebug://tag?d=…) angekommen ist, zur Bestätigung anzeigen
    private func takePendingDayPlan() {
        guard let plan = DayPlanInbox.shared.pending else { return }
        DayPlanInbox.shared.pending = nil
        dayPlan = plan
        showDaySheet = true
    }

    // Flug vom aktuell gesetzten Ort zum Ziel (gerade Linie, etwa 800 km/h)
    private func startFlight(to target: CLLocationCoordinate2D, name: String) {
        guard pairingExists, !isBusy else { return }
        guard let origin = simulatedCoordinate ?? routePlaybackCoordinate ?? LocationSimulationSession.shared.coordinate else {
            alertTitle = "Flug"
            alertMessage = "Setze zuerst einen Ort, von dem du abfliegst."
            showAlert = true
            return
        }
        var motion = FlightPath.samples(from: origin, to: target)
        if flightFirstMinutes > 0 {
            // Nur die ersten Minuten fliegen, dann bleibt der Punkt in der Luft stehen
            var elapsed = 0.0
            let limit = Double(flightFirstMinutes) * 60
            motion = Array(motion.prefix { sample in
                elapsed += sample.delay
                return elapsed <= limit
            })
        }
        let endPoint = motion.last?.coordinate ?? target
        guard motion.count > 1 else {
            alertTitle = "Flug"
            alertMessage = "Start und Ziel sind zu nah beieinander oder genau gegenüber."
            showAlert = true
            return
        }
        stopResendLoop()
        cancelRoutePlayback(resetMarker: false)
        beginBackgroundTask()
        let routeID = LocationSimulationSession.shared.startRoute(at: origin, coordinates: [origin, target])
        simulatedCoordinate = nil
        routePlaybackCoordinate = origin
        let minutes = Int((FlightPath.duration(from: origin, to: target) / 60).rounded())
        dayStatus = flightFirstMinutes > 0
            ? "Flug nach \(name): nur die ersten \(flightFirstMinutes) min, dann Stopp in der Luft"
            : "Flug nach \(name), etwa \(minutes) min"
        routePlaybackTask = Task {
            let finished = await playMotion(motion, routeID: routeID)
            await MainActor.run {
                guard finished, LocationSimulationSession.shared.isCurrentRoute(routeID) else { return }
                routePlaybackTask = nil
                LocationSimulationSession.shared.clearRoute()
                dayStatus = nil
                routePlaybackCoordinate = endPoint
                startResendLoop(with: endPoint)
            }
        }
    }

    private func startDay(_ plan: DayPlan, timeScale: Double = 1.0) {
        guard pairingExists, !isBusy else { return }
        guard let first = plan.schritte.first?.targetCoordinate else {
            alertTitle = "Tag"
            alertMessage = "Der erste Schritt hat keine Koordinaten."
            showAlert = true
            return
        }
        showDaySheet = false
        stopResendLoop()
        cancelRoutePlayback(resetMarker: false)

        let steps = plan.schritte
        let intensity = motionIntensity.factor
        runLocationCommand(
            errorTitle: "Tag starten fehlgeschlagen",
            errorMessage: { code in "Der erste Ort konnte nicht gesetzt werden (Fehler \(code))." },
            operation: { locationUpdateCode(for: first) }
        ) {
            beginBackgroundTask()
            let routeID = LocationSimulationSession.shared.startRoute(at: first, coordinates: [first, first])
            simulatedCoordinate = nil
            routePlaybackCoordinate = first
            dayStatus = "Tag startet …"
            runDaySteps(steps, plan: plan, routeID: routeID, intensity: intensity, timeScale: timeScale)
        }
    }

    private func runDaySteps(_ steps: [DayStep], plan: DayPlan, routeID: UUID, intensity: Double, timeScale: Double) {
        let offsets = DayStep.dayOffsets(for: steps)
        routePlaybackTask = Task {
            var current = steps.first?.targetCoordinate

            for (index, step) in steps.enumerated() {
                guard !Task.isCancelled, LocationSimulationSession.shared.isCurrentRoute(routeID) else { return }
                let label = "Schritt \(index + 1)/\(steps.count): \(step.displayName)"
                let mode = step.mode
                DayRunStore.save(plan: plan, nextIndex: index)

                // 1. Auf die Uhrzeit warten (bleibt dabei leicht wandernd am Ort stehen)
                if let waitSeconds = step.secondsUntilStart(dayOffset: offsets[index]), waitSeconds > 1, let here = current {
                    await MainActor.run { dayStatus = "\(label) – wartet bis \(step.zeit ?? "")" }
                    let idle = RealisticMotion.idle(at: here, seconds: waitSeconds, intensity: intensity)
                    guard await playMotion(idle, routeID: routeID, timeScale: timeScale) else { return }
                }

                // 1b. Vor der Abfahrt warten (zum Beispiel auf die S-Bahn, zufällig zwischen Min und Max)
                if index > 0, let waitSeconds = step.waitBeforeSeconds, let here = current {
                    await MainActor.run { dayStatus = "\(label) – wartet etwa \(Int((waitSeconds / 60).rounded())) min vor der Abfahrt" }
                    let idle = RealisticMotion.idle(at: here, seconds: waitSeconds, intensity: intensity)
                    guard await playMotion(idle, routeID: routeID, timeScale: timeScale) else { return }
                }

                // 2. Hinfahren oder -gehen
                if index > 0, let here = current, let target = step.targetCoordinate {
                    let separation = CLLocation(latitude: here.latitude, longitude: here.longitude)
                        .distance(from: CLLocation(latitude: target.latitude, longitude: target.longitude))
                    if separation > 25 && ["flug", "plane", "flight"].contains((step.modus ?? "").lowercased()) {
                        await MainActor.run { dayStatus = "\(label) – Flug" }
                        let flight = FlightPath.samples(from: here, to: target)
                        guard await playMotion(flight, routeID: routeID, timeScale: timeScale) else { return }
                    } else if separation > 25 {
                        await MainActor.run { dayStatus = "\(label) – \(mode.title)" }
                        let path = await travelPath(from: here, to: target, mode: mode)
                        if mode == .race, fuelStopEnabled,
                           let stages = await fuelStages(path: path, mode: mode, intensity: intensity, speedFactor: step.speedFactor) {
                            for (status, samples) in stages {
                                await MainActor.run { dayStatus = "\(label) – \(status ?? mode.title)" }
                                guard await playMotion(samples, routeID: routeID, timeScale: timeScale) else { return }
                            }
                        } else {
                            let motion = RealisticMotion.samples(route: path, mode: mode, intensity: intensity, speedFactor: step.speedFactor)
                            guard await playMotion(motion, routeID: routeID, timeScale: timeScale) else { return }
                        }
                    }
                }

                // 3. Bei Routen die Route selbst ablaufen
                if step.isRoute {
                    let path = step.routeCoordinates
                    if path.count > 1 {
                        await MainActor.run { dayStatus = "\(label) – \(mode.title)" }
                        let motion = RealisticMotion.samples(route: path, mode: mode, intensity: intensity, speedFactor: step.speedFactor)
                        guard await playMotion(motion, routeID: routeID, timeScale: timeScale) else { return }
                    }
                }

                current = step.endCoordinate ?? current

                // 4. Vor Ort bleiben
                if let minutes = step.stayMinutes, let here = current {
                    // Angezeigt wird die echte Uhr: angekommen, bleibt bis, noch X min (im Zeitraffer entsprechend kürzer).
                    let arrival = Date()
                    let end = arrival.addingTimeInterval(minutes * 60 / max(timeScale, 1.0))
                    let ticker = Task {
                        while !Task.isCancelled {
                            let text = stayStatusText(label: label, arrival: arrival, end: end)
                            await MainActor.run { dayStatus = text }
                            try? await Task.sleep(nanoseconds: 5_000_000_000)
                        }
                    }
                    let idle = RealisticMotion.idle(at: here, seconds: minutes * 60, intensity: intensity)
                    let stayOK = await playMotion(idle, routeID: routeID, timeScale: timeScale)
                    ticker.cancel()
                    guard stayOK else { return }
                }
            }

            await MainActor.run {
                guard LocationSimulationSession.shared.isCurrentRoute(routeID) else { return }
                routePlaybackTask = nil
                DayRunStore.clear()
                LocationSimulationSession.shared.clearRoute()
                dayStatus = nil
                if let current {
                    routePlaybackCoordinate = current
                    startResendLoop(with: current)
                }
                alertTitle = "Tag beendet"
                alertMessage = "Dein echter Standort wird wieder hergestellt."
                showAlert = true
                clear()
            }
        }
    }

    // Statuszeile beim Bleiben: "angekommen 21:14 · bleibt bis 21:42 · noch 17 min" (zählt mit der echten Uhr herunter).
    private func stayStatusText(label: String, arrival: Date, end: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        let left = Int(ceil(max(0, end.timeIntervalSinceNow) / 60))
        let remaining = left >= 1 ? "noch \(left) min" : "gleich weiter"
        return "\(label) – angekommen \(formatter.string(from: arrival)) · bleibt bis \(formatter.string(from: end)) · \(remaining)"
    }

    // Spielt Positionen mit festen Zeitpunkten ab. Gibt false zurück, wenn abgebrochen wurde oder Senden mehrfach fehlschlug.
    private func playMotion(_ samples: [MotionSample], routeID: UUID, timeScale: Double = 1.0) async -> Bool {
        let clock = ContinuousClock()
        let startTime = clock.now
        var due = Duration.zero
        var failures = 0

        for sample in samples {
            due += .seconds(sample.delay / max(timeScale, 1.0))
            let deadline = startTime + due
            if clock.now > deadline + .seconds(1.5) { continue }
            try? await Task.sleep(until: deadline, clock: clock)
            guard !Task.isCancelled, LocationSimulationSession.shared.isCurrentRoute(routeID) else { return false }

            let code = await sendLocationUpdate(for: sample.coordinate)
            guard LocationSimulationSession.shared.isCurrentRoute(routeID) else { return false }
            if code == 0 {
                failures = 0
            } else {
                failures += 1
                if failures >= 10 {
                    await MainActor.run {
                        routePlaybackTask = nil
                        LocationSimulationSession.shared.clearRoute()
                        dayStatus = nil
                        alertTitle = "Tag abgebrochen"
                        alertMessage = "Das Senden der Position schlug mehrfach fehl (Fehler \(code)). Prüfe Verbindung und LocalDevVPN."
                        showAlert = true
                    }
                    return false
                }
                continue
            }
            await MainActor.run {
                routePlaybackCoordinate = sample.coordinate
                LocationSimulationSession.shared.updateCoordinate(sample.coordinate)
            }
        }
        return true
    }

    // Weg zwischen zwei Orten: zu Fuß/Rad per Fußweg-Routing, Auto per Straßen-Routing, Bahn als Luftlinie
    private func travelPath(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        mode: MotionMode
    ) async -> [CLLocationCoordinate2D] {
        if mode == .train { return [start, end] }

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: start))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: end))
        request.requestsAlternateRoutes = false
        request.transportType = mode.isDriving ? .automobile : .walking

        if let response = try? await MKDirections(request: request).calculate(),
           let route = response.routes.first {
            var coordinates = route.polyline.coordinateArray
            if coordinates.count > 1 {
                coordinates[0] = start
                coordinates[coordinates.count - 1] = end
                return coordinates
            }
        }
        return [start, end]
    }

    // Fahrt mit Tankstopp in drei Abschnitten (zur Tankstelle, Tanken, weiter). Gibt nil zurück, wenn keine Tankstelle passt.
    private func fuelStages(
        path: [CLLocationCoordinate2D],
        mode: MotionMode,
        intensity: Double,
        speedFactor: Double = 1.0
    ) async -> [(String?, [MotionSample])]? {
        guard let stop = await FuelStop.find(along: path) else { return nil }
        let toStation = await travelPath(from: path[stop.index], to: stop.station, mode: mode)
        let back = await travelPath(from: stop.station, to: path[stop.rejoinIndex], mode: mode)
        let first = Array(path[0...stop.index]) + toStation.dropFirst()
        let second = back + Array(path[stop.rejoinIndex...]).dropFirst()
        let stay = Double.random(in: 180...480)
        let name = stop.name ?? "Tankstelle"
        return [
            ("Fährt zur Tankstelle: \(name)", RealisticMotion.samples(route: first, mode: mode, intensity: intensity, speedFactor: speedFactor)),
            ("Tankstopp: \(name), etwa \(Int((stay / 60).rounded())) min", RealisticMotion.idle(at: stop.station, seconds: stay, intensity: intensity)),
            ("Weiter auf der Route", RealisticMotion.samples(route: second, mode: mode, intensity: intensity, speedFactor: speedFactor))
        ]
    }

    // Rennen mit Tankstopp: bis zur Tankstelle fahren, dort stehen bleiben, dann zurück auf die Route.
    private func startFuelRoutePlayback(path: [CLLocationCoordinate2D], mode: MotionMode, routeID: UUID) {
        let intensity = motionIntensity.factor
        let speedFactor = motionSpeedFactor(for: mode)
        routePlaybackTask = Task {
            var stages: [(String?, [MotionSample])] = []
            if let fuel = await fuelStages(path: path, mode: mode, intensity: intensity, speedFactor: speedFactor) {
                stages = fuel
            } else {
                stages = [(nil, RealisticMotion.samples(route: path, mode: mode, intensity: intensity, speedFactor: speedFactor))]
            }

            var lastCoordinate = path.first
            for (status, samples) in stages {
                await MainActor.run { dayStatus = status }
                guard await playMotion(samples, routeID: routeID) else { return }
                if let last = samples.last { lastCoordinate = last.coordinate }
            }

            await MainActor.run {
                guard LocationSimulationSession.shared.isCurrentRoute(routeID) else { return }
                routePlaybackTask = nil
                dayStatus = nil
                LocationSimulationSession.shared.clearRoute()
                if let lastCoordinate {
                    routePlaybackCoordinate = lastCoordinate
                    startResendLoop(with: lastCoordinate)
                }
            }
        }
    }

    private func startRoutePlayback(routeID: UUID) {
        if let mode = routeMode, mode == .race, fuelStopEnabled,
           let plan = routePlan, plan.displayCoordinates.count > 10 {
            startFuelRoutePlayback(path: plan.displayCoordinates, mode: mode, routeID: routeID)
            return
        }
        var playbackSamples = routePlaybackSamples
        if let mode = routeMode, let plan = routePlan, let startCoordinate = plan.displayCoordinates.first {
            let generated = RealisticMotion.samples(
                route: plan.displayCoordinates,
                mode: mode,
                intensity: motionIntensity.factor,
                limits: (mode == .car && routeSpeedKmh < 30) ? speedProfile(from: routePlaybackSamples) : nil,
                speedFactor: motionSpeedFactor(for: mode)
            )
            if !generated.isEmpty {
                playbackSamples = [RoutePlaybackSample(coordinate: startCoordinate, delayFromPrevious: 0)]
                    + generated.map { RoutePlaybackSample(coordinate: $0.coordinate, delayFromPrevious: $0.delay) }
            }
        }
        let samplesToPlay = playbackSamples

        routePlaybackTask = Task {
            var lastSuccessfulCoordinate = samplesToPlay.first?.coordinate
            var sendFailures = 0
            let clock = ContinuousClock()
            let startTime = clock.now
            var due = Duration.zero

            for sample in samplesToPlay.dropFirst() {
                due += .seconds(sample.delayFromPrevious)
                let deadline = startTime + due
                // Zu spät dran (z. B. nach Hänger): Punkt überspringen, nicht im Schwall nachholen
                if clock.now > deadline + .seconds(1.5) { continue }
                try? await Task.sleep(until: deadline, clock: clock)
                guard !Task.isCancelled,
                      LocationSimulationSession.shared.isCurrentRoute(routeID) else {
                    return
                }

                let code = await sendLocationUpdate(for: sample.coordinate)
                guard LocationSimulationSession.shared.isCurrentRoute(routeID) else { return }
                if code != 0 {
                    sendFailures += 1
                    if sendFailures < 5 { continue }
                } else {
                    sendFailures = 0
                }
                guard code == 0 else {
                    await MainActor.run {
                        routePlaybackTask = nil
                        routePlaybackCoordinate = lastSuccessfulCoordinate
                        LocationSimulationSession.shared.clearRoute()
                        if let lastSuccessfulCoordinate {
                            startResendLoop(with: lastSuccessfulCoordinate)
                        }
                        alertTitle = "Route abgebrochen"
                        alertMessage = LocationErrorHelp.text(for: code, targetIP: deviceIP)
                        connectionErrorMessage = "Route abgebrochen (Fehlercode \(code))"
                        locationConnectionNotice = nil
                        showAlert = true
                    }
                    return
                }

                lastSuccessfulCoordinate = sample.coordinate
                await MainActor.run {
                    routePlaybackCoordinate = sample.coordinate
                    LocationSimulationSession.shared.updateCoordinate(sample.coordinate)
                }
            }

            await MainActor.run {
                guard LocationSimulationSession.shared.isCurrentRoute(routeID) else { return }
                routePlaybackTask = nil
                // The route has ended; while it stays set, isRouteRunning keeps
                // map taps, search, bookmarks and Reset disabled.
                LocationSimulationSession.shared.clearRoute()
                if let lastSuccessfulCoordinate {
                    routePlaybackCoordinate = lastSuccessfulCoordinate
                    startResendLoop(with: lastSuccessfulCoordinate)
                }
            }
        }
    }

    private func sendLocationUpdate(for coordinate: CLLocationCoordinate2D) async -> Int32 {
        await withCheckedContinuation { continuation in
            LocationSimulationCommandQueue.shared.async {
                continuation.resume(returning: locationUpdateCode(for: coordinate))
            }
        }
    }

    private func locationUpdateCode(for coordinate: CLLocationCoordinate2D) -> Int32 {
        simulate_location(deviceIP, coordinate.latitude, coordinate.longitude, pairingFilePath)
    }
}

private struct RouteSearchSheet: View {
    @Environment(\.dismiss) private var dismiss

    let initialStart: RouteSearchSelection?
    let initialEnd: RouteSearchSelection?
    let onApply: (RouteSearchSelection, RouteSearchSelection) -> Void

    @StateObject private var startCompleter = LocationSearchCompleter()
    @StateObject private var endCompleter = LocationSearchCompleter()
    @State private var startQuery: String
    @State private var endQuery: String
    @State private var startSelection: RouteSearchSelection?
    @State private var endSelection: RouteSearchSelection?
    @State private var isResolvingSelection = false
    @State private var errorMessage: String?
    @FocusState private var focusedField: RouteSearchField?

    init(
        initialStart: RouteSearchSelection?,
        initialEnd: RouteSearchSelection?,
        onApply: @escaping (RouteSearchSelection, RouteSearchSelection) -> Void
    ) {
        self.initialStart = initialStart
        self.initialEnd = initialEnd
        self.onApply = onApply
        _startQuery = State(initialValue: initialStart?.title ?? "")
        _endQuery = State(initialValue: initialEnd?.title ?? "")
        _startSelection = State(initialValue: initialStart)
        _endSelection = State(initialValue: initialEnd)
    }

    private var activeResults: [MKLocalSearchCompletion] {
        switch focusedField {
        case .start:
            return startCompleter.results
        case .end:
            return endCompleter.results
        case .none:
            return []
        }
    }

    private var canApply: Bool {
        startSelection != nil && endSelection != nil && !isResolvingSelection
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                routeField(
                    title: "Start".localized,
                    icon: "circle.fill",
                    tint: .green,
                    text: $startQuery,
                    selection: startSelection,
                    field: .start
                )

                routeField(
                    title: "End".localized,
                    icon: "flag.checkered.circle.fill",
                    tint: .red,
                    text: $endQuery,
                    selection: endSelection,
                    field: .end
                )

                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                if isResolvingSelection {
                    ProgressView("Resolving location…")
                        .font(.footnote)
                } else if !activeResults.isEmpty {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(activeResults.enumerated()), id: \.element) { index, result in
                                Button {
                                    resolve(result)
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(result.title)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        if !result.subtitle.isEmpty {
                                            Text(result.subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }
                                    .padding(.vertical, 10)
                                    .padding(.horizontal, 12)
                                }
                                .buttonStyle(.plain)

                                if index < activeResults.count - 1 {
                                    Divider()
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 260)
                } else {
                    Text("Search for a start and destination to build the route.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }
            .padding(16)
            .navigationTitle("Simulate Route")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Use Route") {
                        guard let startSelection, let endSelection else { return }
                        onApply(startSelection, endSelection)
                        dismiss()
                    }
                    .disabled(!canApply)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            if startSelection == nil {
                focusedField = .start
            } else if endSelection == nil {
                focusedField = .end
            }
        }
    }

    private func routeField(
        title: String,
        icon: String,
        tint: Color,
        text: Binding<String>,
        selection: RouteSearchSelection?,
        field: RouteSearchField
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Image(systemName: icon)
                    .foregroundStyle(tint)

                TextField(title, text: text)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: field)
                    .submitLabel(field == .start ? .next : .done)
                    .onChange(of: text.wrappedValue) { _, newValue in
                        errorMessage = nil
                        update(query: newValue, for: field)
                    }
                    .onSubmit {
                        if field == .start {
                            focusedField = .end
                        } else {
                            focusedField = nil
                        }
                    }
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 4)

            if let selection {
                Text(String(format: "%.5f, %.5f", selection.coordinate.latitude, selection.coordinate.longitude))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func update(query: String, for field: RouteSearchField) {
        switch field {
        case .start:
            if query != startSelection?.title {
                startSelection = nil
            }
            startCompleter.update(query: query)
        case .end:
            if query != endSelection?.title {
                endSelection = nil
            }
            endCompleter.update(query: query)
        }
    }

    private func resolve(_ completion: MKLocalSearchCompletion) {
        let field = focusedField ?? .start
        let request = MKLocalSearch.Request(completion: completion)
        isResolvingSelection = true
        errorMessage = nil

        MKLocalSearch(request: request).start { response, error in
            DispatchQueue.main.async {
                isResolvingSelection = false

                guard let item = response?.mapItems.first else {
                    errorMessage = error?.localizedDescription ?? "Could not resolve that location."
                    return
                }

                let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let title = name.isEmpty ? completion.title : name
                let selection = RouteSearchSelection(title: title, coordinate: item.placemark.coordinate)

                switch field {
                case .start:
                    startSelection = selection
                    startQuery = title
                    startCompleter.results = []
                    focusedField = .end
                case .end:
                    endSelection = selection
                    endQuery = title
                    endCompleter.results = []
                    focusedField = nil
                }
            }
        }
    }
}

// MARK: - Bookmarks Sheet

struct BookmarksView: View {
    @Binding var bookmarks: [LocationBookmark]
    let onSelect: (LocationBookmark) -> Void
    let onDelete: (IndexSet) -> Void

    var body: some View {
        NavigationStack {
            Group {
                if bookmarks.isEmpty {
                    ContentUnavailableView(
                        "No Bookmarks",
                        systemImage: "bookmark.slash",
                        description: Text("Drop a pin on the map and tap the bookmark icon to save a location.")
                    )
                } else {
                    List {
                        ForEach(bookmarks) { bookmark in
                            Button {
                                onSelect(bookmark)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bookmark.name)
                                        .foregroundStyle(.primary)
                                    Text(String(format: "%.6f, %.6f", bookmark.latitude, bookmark.longitude))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .onDelete(perform: onDelete)
                    }
                }
            }
            .navigationTitle("Bookmarks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !bookmarks.isEmpty {
                    EditButton()
                }
            }
        }
    }
}

private struct DayPlanSheet: View {
    let plan: DayPlan
    let onStart: (Double) -> Void
    @State private var timeScale = 1.0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(plan.schritte) { step in
                        HStack(spacing: 12) {
                            Text(step.zeit ?? "–")
                                .font(.body.monospacedDigit())
                                .frame(width: 54, alignment: .leading)
                            Image(systemName: step.mode.icon)
                                .frame(width: 24)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(step.displayName)
                                Text(detailText(for: step))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("\(plan.schritte.count) Schritte")
                } footer: {
                    Text("Der erste Ort wird sofort gesetzt. Liegt seine Uhrzeit in der Zukunft, wartet die App dort bis dahin. Danach läuft alles von allein: warten bis zur Uhrzeit, gehen, fahren, bleiben. Wird die App von iOS beendet, bietet sie dir beim nächsten Öffnen an, den Tag fortzusetzen. Die App sollte offen bleiben.")
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 6) {
                    Picker("Zeitraffer", selection: $timeScale) {
                        Text("Echtzeit").tag(1.0)
                        Text("×5").tag(5.0)
                        Text("×20").tag(20.0)
                    }
                    .pickerStyle(.segmented)
                    Text("Zeitraffer nur zum Testen: Der Tag läuft schneller ab, die Bewegung sieht dann schneller aus.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(.regularMaterial)
            }
            .navigationTitle(plan.name ?? "Tag")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Abbrechen") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Tag starten") { onStart(timeScale) }
                }
            }
        }
    }

    private func detailText(for step: DayStep) -> String {
        var parts = [step.mode.title, step.isRoute ? "Route" : "Ort"]
        if let low = step.wartenVorMin, low > 0 || (step.wartenVorMax ?? 0) > 0 {
            parts.append("wartet vorher \(Int(low))–\(Int(max(step.wartenVorMax ?? low, low))) min")
        }
        if let minutes = step.bleibenMin, minutes > 0 {
            parts.append("bleibt \(Int(minutes))–\(Int(max(step.bleibenMax ?? minutes, minutes))) min")
        }
        if let tempo = step.tempo, abs(tempo - 1.0) > 0.01 {
            parts.append(tempo < 1 ? "langsamer" : "schneller")
        }
        return parts.joined(separator: " · ")
    }
}
