import Foundation
import CoreLocation
import MapKit

// Tankstopp fuer Fahrten (Eve-Patch): sucht eine echte Tankstelle nahe am Weg.
struct FuelStopPlan {
    let station: CLLocationCoordinate2D
    let name: String?
    // Punkt auf dem Weg, an dem abgebogen wird
    let index: Int
    // Punkt, an dem man wieder auf die Route faedelt
    let rejoinIndex: Int
}

enum FuelStop {
    // Sucht im mittleren Teil des Wegs (25 bis 75 %) die Tankstelle, die der Route am naechsten liegt.
    // Gibt nil zurueck, wenn der Weg zu kurz ist, keine Tankstelle in der Naehe liegt oder die Suche fehlschlaegt.
    static func find(along path: [CLLocationCoordinate2D]) async -> FuelStopPlan? {
        guard path.count > 10 else { return nil }

        var cumulative = [0.0]
        for i in 1..<path.count {
            let a = CLLocation(latitude: path[i - 1].latitude, longitude: path[i - 1].longitude)
            let b = CLLocation(latitude: path[i].latitude, longitude: path[i].longitude)
            cumulative.append(cumulative[i - 1] + a.distance(from: b))
        }
        let total = cumulative[cumulative.count - 1]
        guard total >= 3000 else { return nil }

        let candidates = (0..<path.count).filter { cumulative[$0] >= total * 0.25 && cumulative[$0] <= total * 0.75 }
        let target = total * Double.random(in: 0.35...0.65)
        guard !candidates.isEmpty,
              let centerIndex = candidates.first(where: { cumulative[$0] >= target }) ?? candidates.last else { return nil }

        let radius = min(max(total * 0.3, 2500), 6000)
        let request = MKLocalPointsOfInterestRequest(center: path[centerIndex], radius: radius)
        request.pointOfInterestFilter = MKPointOfInterestFilter(including: [.gasStation])
        guard let response = try? await MKLocalSearch(request: request).start() else { return nil }

        var bestDistance = Double.greatestFiniteMagnitude
        var bestIndex = 0
        var bestItem: MKMapItem?
        for item in response.mapItems {
            let coordinate = item.placemark.coordinate
            let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            for i in candidates {
                let distance = location.distance(from: CLLocation(latitude: path[i].latitude, longitude: path[i].longitude))
                if distance < bestDistance {
                    bestDistance = distance
                    bestIndex = i
                    bestItem = item
                }
            }
        }
        guard let item = bestItem, bestDistance <= 450, bestIndex > 0 else { return nil }

        // Etwa 250 m hinter der Abfahrt wieder einfaedeln
        var rejoin = bestIndex
        while rejoin < path.count - 1 && cumulative[rejoin] - cumulative[bestIndex] < 250 {
            rejoin += 1
        }
        guard total - cumulative[rejoin] > 300 else { return nil }

        return FuelStopPlan(station: item.placemark.coordinate, name: item.name, index: bestIndex, rejoinIndex: rejoin)
    }
}
