import CoreLocation
import Foundation

// Flug (Eve-Patch): gerade Linie auf dem Großkreis vom aktuellen Ort zum Ziel, mit Anfahren, Reiseflug und Landeanflug.
// Bewusst kein Bodenmodus: keine Straßen, keine Ampeln, wenige Punkte auch bei sehr langen Flügen.
struct FlightDestination: Identifiable {
    let id: String
    let name: String
    let latitude: Double
    let longitude: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

enum FlightPath {
    // Beliebte Ziele (Flughäfen, nur öffentliche Orte)
    static let popular: [FlightDestination] = [
        FlightDestination(id: "lhr", name: "London Heathrow", latitude: 51.4700, longitude: -0.4543),
        FlightDestination(id: "cdg", name: "Paris Charles de Gaulle", latitude: 49.0097, longitude: 2.5479),
        FlightDestination(id: "fco", name: "Rom Fiumicino", latitude: 41.8003, longitude: 12.2389),
        FlightDestination(id: "bcn", name: "Barcelona El Prat", latitude: 41.2974, longitude: 2.0833),
        FlightDestination(id: "vie", name: "Wien Schwechat", latitude: 48.1103, longitude: 16.5697),
        FlightDestination(id: "zrh", name: "Zürich", latitude: 47.4647, longitude: 8.5492),
        FlightDestination(id: "ber", name: "Berlin Brandenburg", latitude: 52.3667, longitude: 13.5033),
        FlightDestination(id: "ist", name: "Istanbul", latitude: 41.2753, longitude: 28.7519),
        FlightDestination(id: "dxb", name: "Dubai", latitude: 25.2532, longitude: 55.3657),
        FlightDestination(id: "jfk", name: "New York JFK", latitude: 40.6413, longitude: -73.7781)
    ]

    private static let earthRadius = 6_371_000.0

    // Großkreis-Winkel zwischen zwei Punkten (Bogenmaß)
    private static func angle(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let dLat = lat2 - lat1
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * atan2(h.squareRoot(), max(1 - h, 0).squareRoot())
    }

    // Punkt auf dem Großkreis bei Anteil f (0 bis 1)
    private static func point(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D, fraction f: Double, delta: Double) -> CLLocationCoordinate2D {
        let lat1 = a.latitude * .pi / 180
        let lon1 = a.longitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let lon2 = b.longitude * .pi / 180
        let sa = sin((1 - f) * delta) / sin(delta)
        let sb = sin(f * delta) / sin(delta)
        let x = sa * cos(lat1) * cos(lon1) + sb * cos(lat2) * cos(lon2)
        let y = sa * cos(lat1) * sin(lon1) + sb * cos(lat2) * sin(lon2)
        let z = sa * sin(lat1) + sb * sin(lat2)
        let lat = atan2(z, (x * x + y * y).squareRoot())
        let lon = atan2(y, x)
        return CLLocationCoordinate2D(latitude: lat * 180 / .pi, longitude: lon * 180 / .pi)
    }

    // Flugdauer in Sekunden (für Anzeige)
    static func duration(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D, speedKmh: Double = 800) -> Double {
        let total = angle(a, b) * earthRadius
        let v = max(speedKmh, 100) / 3.6
        let acc = 2.5
        let accDistance = 0.5 * acc * (v / acc) * (v / acc)
        if 2 * accDistance > total {
            return 2 * (total * acc).squareRoot() / acc
        }
        return 2 * (v / acc) + (total - 2 * accDistance) / v
    }

    // Positionen mit Abstand zum Vorgänger (delay), höchstens etwa 20 000 Stück
    static func samples(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D, speedKmh: Double = 800) -> [MotionSample] {
        let delta = angle(a, b)
        guard delta > 1e-6, delta < Double.pi - 1e-3 else { return [] }
        let total = delta * earthRadius
        let v = max(speedKmh, 100) / 3.6
        let acc = 2.5

        var peak = v
        var tAcc = v / acc
        var dAcc = 0.5 * acc * tAcc * tAcc
        if 2 * dAcc > total {
            peak = (total * acc).squareRoot()
            tAcc = peak / acc
            dAcc = total / 2
        }
        let tCruise = (total - 2 * dAcc) / peak
        let tTotal = 2 * tAcc + tCruise

        func distance(at t: Double) -> Double {
            if t <= 0 { return 0 }
            if t >= tTotal { return total }
            if t < tAcc { return 0.5 * acc * t * t }
            if t < tAcc + tCruise { return dAcc + peak * (t - tAcc) }
            let rest = tTotal - t
            return total - 0.5 * acc * rest * rest
        }

        let step = max(1.0, tTotal / 20_000.0)
        var output: [MotionSample] = []
        var t = step
        while t < tTotal {
            let fraction = distance(at: t) / total
            output.append(MotionSample(coordinate: point(from: a, to: b, fraction: fraction, delta: delta), delay: step))
            t += step
        }
        output.append(MotionSample(coordinate: b, delay: max(tTotal - (t - step), 0.5)))
        return output
    }
}
