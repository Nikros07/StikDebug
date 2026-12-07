import Foundation
import CoreLocation

// Tagesplan-Datei ("Mein Tag" aus der Orte-Seite), Format "orte-tag-v1":
// {
//   "format": "orte-tag-v1",
//   "name": "Chill-Sonntag",
//   "schritte": [
//     { "zeit": "10:00", "art": "ort",   "name": "S-Bahn Obermenzing", "lat": 48.16, "lon": 11.46, "modus": "walk", "bleiben_min": 5 },
//     { "zeit": "18:20", "art": "ort",   "name": "Marienplatz", "lat": 48.137, "lon": 11.575, "modus": "train" },
//     { "zeit": "19:00", "art": "route", "name": "Isar-Runde", "punkte": [[48.13, 11.58], [48.12, 11.59]], "modus": "jog" }
//   ]
// }

struct DayPlan: Codable {
    var format: String?
    var name: String?
    var schritte: [DayStep]
}

struct DayStep: Codable, Identifiable {
    let id = UUID()
    var zeit: String?
    var art: String?
    var name: String?
    var lat: Double?
    var lon: Double?
    var punkte: [[Double]]?
    var modus: String?
    var bleibenMin: Double?
    var bleibenMax: Double?
    var wartenVorMin: Double?
    var wartenVorMax: Double?
    var tempo: Double?

    enum CodingKeys: String, CodingKey {
        case zeit, art, name, lat, lon, punkte, modus, tempo
        case bleibenMin = "bleiben_min"
        case bleibenMax = "bleiben_max"
        case wartenVorMin = "warten_vor_min"
        case wartenVorMax = "warten_vor_max"
    }

    // Zufällige Wartezeit vor der Abfahrt in Sekunden (zum Beispiel auf die S-Bahn)
    var waitBeforeSeconds: Double? {
        let low = wartenVorMin ?? 0
        let high = max(wartenVorMax ?? low, low)
        guard high > 0 else { return nil }
        return Double.random(in: low...high) * 60
    }

    // Zufällige Dauer des Bleibens in Minuten
    var stayMinutes: Double? {
        let low = bleibenMin ?? 0
        let high = max(bleibenMax ?? low, low)
        guard high > 0 else { return nil }
        return Double.random(in: low...high)
    }

    // Tempofaktor (0,8 = langsamer, 1,2 = schneller)
    var speedFactor: Double {
        min(max(tempo ?? 1.0, 0.4), 2.0)
    }

    var isRoute: Bool {
        (art ?? "").lowercased() == "route"
    }

    var routeCoordinates: [CLLocationCoordinate2D] {
        (punkte ?? []).compactMap { pair in
            guard pair.count >= 2 else { return nil }
            let c = CLLocationCoordinate2D(latitude: pair[0], longitude: pair[1])
            return CLLocationCoordinate2DIsValid(c) ? c : nil
        }
    }

    // Wohin es geht (bei Routen: der Startpunkt der Route)
    var targetCoordinate: CLLocationCoordinate2D? {
        if isRoute { return routeCoordinates.first }
        if let lat, let lon {
            let c = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            return CLLocationCoordinate2DIsValid(c) ? c : nil
        }
        return routeCoordinates.first
    }

    // Wo der Schritt endet (bei Routen: letzter Punkt)
    var endCoordinate: CLLocationCoordinate2D? {
        if isRoute { return routeCoordinates.last }
        return targetCoordinate
    }

    var displayName: String {
        if let name, !name.isEmpty { return name }
        return isRoute ? "Route" : "Ort"
    }

    var mode: MotionMode {
        MotionMode.fromFile(modus)
    }

    // Minuten seit Mitternacht (nil, wenn keine Uhrzeit angegeben ist)
    var minutesOfDay: Int? {
        guard let zeit else { return nil }
        let parts = zeit.split(separator: ":")
        guard parts.count >= 2, let hour = Int(parts[0]), let minute = Int(parts[1]) else { return nil }
        return hour * 60 + minute
    }

    // Wie viele Tage nach dem Start jeder Schritt liegt: Wird die Uhrzeit kleiner als beim Schritt davor, zählt er zum nächsten Tag.
    static func dayOffsets(for steps: [DayStep]) -> [Int] {
        var offsets: [Int] = []
        var offset = 0
        var previous: Int?
        for step in steps {
            if let minutes = step.minutesOfDay {
                if let previous, minutes < previous {
                    offset += 1
                }
                previous = minutes
            }
            offsets.append(offset)
        }
        return offsets
    }

    // Sekunden bis zur angegebenen Uhrzeit (am heutigen Tag plus dayOffset Tage); negativ oder nil = sofort
    func secondsUntilStart(now: Date = Date(), dayOffset: Int = 0) -> Double? {
        guard let zeit else { return nil }
        let parts = zeit.split(separator: ":")
        guard parts.count >= 2, let hour = Int(parts[0]), let minute = Int(parts[1]) else { return nil }
        var components = Calendar.current.dateComponents([.year, .month, .day], from: now)
        components.hour = hour
        components.minute = minute
        components.second = 0
        guard let target = Calendar.current.date(from: components) else { return nil }
        return target.timeIntervalSince(now) + Double(dayOffset) * 86400
    }
}

enum DayPlanFile {
    // Gibt nil zurück, wenn die Datei kein Tagesplan ist (dann läuft der normale Koordinaten-Import).
    static func load(url: URL) throws -> DayPlan? {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty,
              let plan = try? JSONDecoder().decode(DayPlan.self, from: data),
              plan.format == "orte-tag-v1",
              !plan.schritte.isEmpty else {
            return nil
        }
        return plan
    }
}

// Übergabe eines Tages per Link: stikdebug://tag?d=<base64url-JSON>
final class DayPlanInbox {
    static let shared = DayPlanInbox()
    var pending: DayPlan?
    private init() {}
}

extension Notification.Name {
    static let dayPlanReceived = Notification.Name("dayPlanReceived")
}

enum DayPlanLink {
    static func plan(from url: URL) -> DayPlan? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              var encoded = items.first(where: { $0.name == "d" })?.value else {
            return nil
        }
        encoded = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while encoded.count % 4 != 0 {
            encoded += "="
        }
        guard let data = Data(base64Encoded: encoded),
              let plan = try? JSONDecoder().decode(DayPlan.self, from: data),
              plan.format == "orte-tag-v1",
              !plan.schritte.isEmpty else {
            return nil
        }
        return plan
    }
}

// Merkt sich den laufenden Tag, damit er nach einem Abbruch (zum Beispiel wenn iOS die App beendet) fortgesetzt werden kann.
struct SavedDayRun: Codable {
    var plan: DayPlan
    var nextIndex: Int
    var savedAt: Date
}

enum DayRunStore {
    private static let key = "savedDayRun"

    static func save(plan: DayPlan, nextIndex: Int) {
        let run = SavedDayRun(plan: plan, nextIndex: nextIndex, savedAt: Date())
        if let data = try? JSONEncoder().encode(run) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func load() -> SavedDayRun? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(SavedDayRun.self, from: data)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}
