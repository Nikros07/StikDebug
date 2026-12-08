import Foundation

// Liest Koordinaten aus eingefuegtem Text (Eve-Patch).
// Versteht: "48.137430, 11.575490", "48,137430 11,575490", 48°08'14.7"N 11°34'31.8"E, "N 48.1374, E 11.5755",
// Google-/Apple-Maps-Links, geo:-Links und "Lat: 48.1, Lon: 11.5".
// Ergebnis sind Zeilen im Format "lat, lon", die der vorhandene Importer versteht (mehrere Zeilen ergeben eine Route).
enum CoordinateText {
    // Jede nicht leere Zeile muss eine Koordinate sein, sonst kommt eine leere Liste zurueck
    // (so wird eine normale Ortssuche nie als Koordinate missverstanden).
    static func lines(from text: String) -> [String] {
        let rawLines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !rawLines.isEmpty else { return [] }

        var output: [String] = []
        for line in rawLines {
            guard let pair = parse(line) else { return [] }
            output.append(String(format: "%.6f, %.6f", pair.lat, pair.lon))
        }
        return output
    }

    static func parse(_ line: String) -> (lat: Double, lon: Double)? {
        let text = line.removingPercentEncoding ?? line
        let lower = text.lowercased()

        var pair: (Double, Double)?
        if lower.contains("http") || lower.hasPrefix("geo:") || lower.contains("maps") {
            pair = fromLink(text)
        }
        if pair == nil { pair = simplePair(text) }
        if pair == nil { pair = hemispherePair(text) }
        if pair == nil { pair = looseDecimals(text) }

        guard let found = pair else { return nil }
        var lat = found.0
        var lon = found.1
        // Reihenfolge "Laenge, Breite" erkennen, wenn die Breite sonst unmoeglich waere
        if abs(lat) > 90 && abs(lon) <= 90 {
            swap(&lat, &lon)
        }
        guard abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        return (lat, lon)
    }

    // MARK: - Hilfen

    private static func matches(_ pattern: String, in text: String) -> [[String?]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let full = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: full).map { match -> [String?] in
            (0..<match.numberOfRanges).map { index -> String? in
                guard let range = Range(match.range(at: index), in: text) else { return nil }
                return String(text[range])
            }
        }
    }

    private static func number(_ text: String?) -> Double? {
        guard let text else { return nil }
        return Double(text.replacingOccurrences(of: ",", with: "."))
    }

    private static func fromLink(_ text: String) -> (Double, Double)? {
        let patterns = [
            #"!3d(-?\d+\.\d+)!4d(-?\d+\.\d+)"#,
            #"[?&](?:q|ll|query|center|destination|daddr|sll)=(-?\d+\.\d+),\s*(-?\d+\.\d+)"#,
            #"geo:(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)"#,
            #"@(-?\d+\.\d+),(-?\d+\.\d+)"#
        ]
        for pattern in patterns {
            if let found = matches(pattern, in: text).first,
               found.count >= 3,
               let a = number(found[1]),
               let b = number(found[2]) {
                return (a, b)
            }
        }
        return nil
    }

    private static func simplePair(_ text: String) -> (Double, Double)? {
        let pattern = #"^\s*(-?\d{1,3}(?:[.,]\d+)?)\s*[,;/\s]\s*(-?\d{1,3}(?:[.,]\d+)?)\s*$"#
        guard let found = matches(pattern, in: text).first,
              found.count >= 3,
              let a = number(found[1]),
              let b = number(found[2]) else { return nil }
        return (a, b)
    }

    private struct Part {
        var value: Double
        var hemisphere: String?
    }

    private static func hemispherePair(_ text: String) -> (Double, Double)? {
        // Grad, Minuten, Sekunden: 48°08'14.7"N
        let dmsPattern = #"([NSEWO])?\s*(\d{1,3}(?:[.,]\d+)?)\s*[°º]\s*(?:(\d{1,2}(?:[.,]\d+)?)\s*['′’]\s*)?(?:(\d{1,2}(?:[.,]\d+)?)\s*(?:"|″|”|''|′′|’’)\s*)?(?:\s*([NSEWO])\b(?!\s*\d))?"#
        var parts: [Part] = []
        for found in matches(dmsPattern, in: text) where found.count >= 6 {
            guard let degrees = number(found[2]) else { continue }
            let minutes = number(found[3]) ?? 0
            let seconds = number(found[4]) ?? 0
            parts.append(Part(value: degrees + minutes / 60 + seconds / 3600, hemisphere: found[1] ?? found[5]))
        }

        // Dezimalgrad mit Himmelsrichtung: N 48.1374 oder 48.1374 N
        if parts.count != 2 {
            parts = []
            let pattern = #"(?:\b([NSEWO])\s*(\d{1,3}(?:[.,]\d+)?)|\b(\d{1,3}(?:[.,]\d+)?)\s*([NSEWO])\b)"#
            for found in matches(pattern, in: text) where found.count >= 5 {
                guard let value = number(found[2] ?? found[3]) else { continue }
                parts.append(Part(value: value, hemisphere: found[1] ?? found[4]))
            }
        }
        guard parts.count == 2 else { return nil }

        func signed(_ part: Part) -> Double {
            (part.hemisphere == "S" || part.hemisphere == "W") ? -part.value : part.value
        }
        var first = parts[0]
        var second = parts[1]
        let firstIsLongitude = first.hemisphere == "E" || first.hemisphere == "W" || first.hemisphere == "O"
        let secondIsLatitude = second.hemisphere == "N" || second.hemisphere == "S"
        if firstIsLongitude || secondIsLatitude {
            swap(&first, &second)
        }
        return (signed(first), signed(second))
    }

    // Zwei Dezimalzahlen mit mindestens drei Nachkommastellen irgendwo im Text ("Lat: 48.13743, Lon: 11.57549")
    private static func looseDecimals(_ text: String) -> (Double, Double)? {
        let pattern = #"(-?\d{1,3}\.\d{3,})\D{1,20}?(-?\d{1,3}\.\d{3,})"#
        guard let found = matches(pattern, in: text).first,
              found.count >= 3,
              let a = number(found[1]),
              let b = number(found[2]) else { return nil }
        return (a, b)
    }
}
