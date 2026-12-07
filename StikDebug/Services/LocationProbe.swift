import CoreLocation
import Foundation

// Diagnose (Eve-Patch): zeigt, was andere Apps wie Snapchat vom System als Standort bekommen,
// waehrend ein Ort oder eine Route simuliert wird (Tempo, Kurs, ob iOS ihn als simuliert markiert).
// Laeuft nur, solange das Laufen-Panel sichtbar ist, und nur im Vordergrund.
final class LocationProbe: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var speedKmh: Double?     // nil = iOS liefert kein Tempo (speed < 0)
    @Published private(set) var course: Double?       // nil = kein Kurs
    @Published private(set) var accuracy: Double?
    @Published private(set) var simulatedBySoftware: Bool?
    @Published private(set) var updateCount = 0
    @Published private(set) var denied = false

    private let manager = CLLocationManager()
    private var running = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
    }

    func start() {
        guard !running else { return }
        running = true
        updateCount = 0
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            denied = true
        default:
            manager.startUpdatingLocation()
        }
    }

    func stop() {
        guard running else { return }
        running = false
        manager.stopUpdatingLocation()
    }

    // Eine Zeile fuer die Anzeige
    var summary: String {
        if denied { return "Standortzugriff fehlt, keine Messung möglich." }
        guard updateCount > 0 else { return "Warte auf Standort …" }
        let speed = speedKmh.map { String(format: "%.0f km/h", $0) } ?? "kein Tempo"
        let heading = course.map { String(format: "Kurs %.0f°", $0) } ?? "kein Kurs"
        var text = "Apps sehen: \(speed), \(heading)"
        if let simulatedBySoftware {
            text += simulatedBySoftware ? ", als simuliert markiert" : ", nicht als simuliert markiert"
        }
        return text
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            denied = false
            if running { manager.startUpdatingLocation() }
        case .denied, .restricted:
            denied = true
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        speedKmh = last.speed >= 0 ? last.speed * 3.6 : nil
        course = last.course >= 0 ? last.course : nil
        accuracy = last.horizontalAccuracy >= 0 ? last.horizontalAccuracy : nil
        simulatedBySoftware = last.sourceInformation?.isSimulatedBySoftware
        updateCount += 1
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Einzelne Fehler sind egal, die Messung laeuft weiter
    }
}
