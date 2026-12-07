import Foundation
import CoreLocation

// Realistische Bewegung fuer simulierte Routen (Eve-Patch).
// Grundlage: Recherche "Realistische GPS Bewegung Simulation" (Desktop/reports):
//  - 1-Hz-Takt mit Jitter und seltenen 2-s-Luecken
//  - langsam wanderndes (Ornstein-Uhlenbeck) Positionsrauschen statt weissem Rauschen
//  - Geschwindigkeitsprofil mit Rampen, Kurvenlimit und zufaelligen Stopps (Ampeln, Kreuzungen)

struct MotionSample {
    let coordinate: CLLocationCoordinate2D
    let delay: TimeInterval
}

enum MotionMode: String, CaseIterable, Identifiable {
    case walk, jog, bike, scooter, car, race, train

    var id: String { rawValue }

    // Fahrzeuge, die Straßen-Routing nutzen
    var isDriving: Bool { self == .car || self == .race }

    // Auswahl in der App (scooter und train nur ueber Tagesplan-Dateien)
    static var selectable: [MotionMode] { [.walk, .jog, .bike, .car, .race] }

    var title: String {
        switch self {
        case .race: return "Rennen"
        case .walk: return "Gehen"
        case .jog: return "Joggen"
        case .bike: return "Rad"
        case .scooter: return "E-Scooter"
        case .car: return "Auto"
        case .train: return "Bahn"
        }
    }

    var icon: String {
        switch self {
        case .race: return "flag.checkered"
        case .walk: return "figure.walk"
        case .jog: return "figure.run"
        case .bike: return "bicycle"
        case .scooter: return "scooter"
        case .car: return "car.fill"
        case .train: return "tram.fill"
        }
    }

    // Kurze Erklärung für die Oberfläche
    var hint: String {
        switch self {
        case .race: return "Rennen: 130 km/h Dauertempo, auch in der Stadt, ohne Ampeln. Bremst nur vor engen Kurven, optional mit Tankstopp."
        case .walk: return "Gehen: 5 km/h auf Fußwegen, bleibt manchmal an Kreuzungen stehen."
        case .jog: return "Joggen: etwa 10 km/h auf Fußwegen, bleibt selten stehen."
        case .bike: return "Rad: etwa 16 km/h (Fußweg-Routing), hält öfter an Ampeln."
        case .scooter: return "E-Scooter: etwa 20 km/h, hält an Ampeln."
        case .car: return "Auto: Tempolimit der Straße, mit Anfahren, Bremsen vor Kurven und Ampelstopps in der Stadt."
        case .train: return "Bahn: gleichmäßig schnell, ohne Ampeln."
        }
    }

    // Wunschgeschwindigkeit in m/s
    var baseSpeed: Double {
        switch self {
        case .race: return 36.1
        case .walk: return 1.4
        case .jog: return 2.7
        case .bike: return 4.5
        case .scooter: return 5.5
        case .car: return 13.9
        case .train: return 19.0
        }
    }

    // mittleres Tempo inklusive Stopps (nur fuer die ETA-Anzeige)
    var averageSpeed: Double {
        switch self {
        case .race: return 24.0
        case .walk: return 1.3
        case .jog: return 2.5
        case .bike: return 4.0
        case .scooter: return 4.8
        case .car: return 7.0
        case .train: return 17.0
        }
    }

    var accel: Double {
        switch self {
        case .race: return 5.5
        case .walk: return 0.9
        case .jog: return 1.0
        case .bike, .scooter: return 0.8
        case .car: return 1.8
        case .train: return 0.9
        }
    }

    var decel: Double {
        switch self {
        case .race: return 8.0
        case .walk: return 1.4
        case .jog: return 1.8
        case .bike, .scooter: return 1.5
        case .car: return 2.3
        case .train: return 1.0
        }
    }

    // erlaubte Querbeschleunigung in Kurven
    var lateralAccel: Double {
        switch self {
        case .race: return 8.5
        case .walk, .jog: return 3.0
        case .bike, .scooter: return 2.5
        case .car: return 2.0
        case .train: return 1.0
        }
    }

    // relative Temposchwankung entlang der Strecke
    var speedVariation: Double {
        switch self {
        case .race: return 0.04
        case .walk: return 0.10
        case .jog: return 0.08
        case .bike, .scooter: return 0.08
        case .car: return 0.06
        case .train: return 0.02
        }
    }

    // Abstand zwischen Kreuzungen/Ampeln in Metern
    var crossingSpacing: ClosedRange<Double> {
        switch self {
        case .race: return 400...800
        case .walk: return 120...300
        case .jog: return 150...350
        case .bike, .scooter: return 200...500
        case .car: return 180...420
        case .train: return 500...900
        }
    }

    // Wahrscheinlichkeit, an einer Kreuzung wirklich zu halten (Rot)
    var stopChance: Double {
        switch self {
        case .race: return 0.0
        case .walk: return 0.30
        case .jog: return 0.25
        case .bike, .scooter: return 0.45
        case .car: return 0.45
        case .train: return 0.0
        }
    }

    // Wartezeit in Sekunden, gleichverteilt (Reste der Rotphase)
    var waitRange: ClosedRange<Double> {
        switch self {
        case .race: return 1...2
        case .walk: return 3...45
        case .jog: return 3...40
        case .bike, .scooter: return 3...50
        case .car: return 4...60
        case .train: return 3...10
        }
    }

    var smoothingPasses: Int {
        switch self {
        case .race: return 2
        case .walk, .jog: return 1
        case .bike, .scooter: return 2
        case .car: return 2
        case .train: return 3
        }
    }

    // Wie weit die Position höchstens seitlich vom Weg abweichen darf (Meter bei normaler Stärke)
    var maxCrossOffset: Double {
        switch self {
        case .race: return 2.5
        case .walk, .jog: return 1.5
        case .bike, .scooter: return 1.5
        case .car: return 2.0
        case .train: return 0.5
        }
    }

    // Streuung des langsamen Positionsrauschens in Metern
    var slowNoiseSigma: Double {
        switch self {
        case .race: return 2.2
        case .walk, .jog: return 1.8
        case .bike, .scooter: return 1.8
        case .car, .train: return 2.2
        }
    }

    // Spielart fuer Tagesplan-Dateien ("walk", "bike", "scooter", "car", "train", "jog")
    static func fromFile(_ name: String?) -> MotionMode {
        guard let name = name?.lowercased() else { return .walk }
        switch name {
        case "jog", "joggen", "run": return .jog
        case "bike", "rad", "fahrrad": return .bike
        case "scooter", "e-scooter", "escooter": return .scooter
        case "car", "auto", "taxi": return .car
        case "race", "rennen", "racing": return .race
        case "train", "bahn", "s-bahn", "sbahn", "ubahn", "u-bahn": return .train
        default: return .walk
        }
    }
}

// Tempolimits entlang der Route (aus Straßendaten): kumulierte Strecke in Metern und erlaubtes Tempo in m/s.
struct SpeedLimitProfile {
    let ends: [Double]
    let speeds: [Double]

    func speed(at distance: Double) -> Double {
        guard !ends.isEmpty else { return 13.9 }
        var low = 0
        var high = ends.count - 1
        while low < high {
            let mid = (low + high) / 2
            if ends[mid] >= distance {
                high = mid
            } else {
                low = mid + 1
            }
        }
        return speeds[low]
    }
}

// Wie stark Rauschen und Zappeln ausfallen
enum MotionIntensity: String, CaseIterable, Identifiable {
    case calm, normal, wild

    var id: String { rawValue }

    var title: String {
        switch self {
        case .calm: return "Ruhig"
        case .normal: return "Natürlich"
        case .wild: return "Wild"
        }
    }

    var factor: Double {
        switch self {
        case .calm: return 0.5
        case .normal: return 1.0
        case .wild: return 1.7
        }
    }
}

// MARK: - Hilfsstrukturen

private struct Gaussian {
    private var spare: Double?

    mutating func next() -> Double {
        if let stored = spare {
            spare = nil
            return stored
        }
        var u = 0.0
        var v = 0.0
        var r = 0.0
        repeat {
            u = Double.random(in: -1...1)
            v = Double.random(in: -1...1)
            r = u * u + v * v
        } while r >= 1 || r == 0
        let factor = (-2 * log(r) / r).squareRoot()
        spare = v * factor
        return u * factor
    }
}

// Exakt diskretisierter Ornstein-Uhlenbeck-Prozess, auch bei wechselndem Zeitschritt korrekt.
private struct OUNoise {
    var value: Double
    let sigma: Double
    let tau: Double

    init(sigma: Double, tau: Double, gauss: inout Gaussian) {
        self.sigma = sigma
        self.tau = tau
        self.value = sigma * gauss.next()
    }

    mutating func step(dt: Double, gauss: inout Gaussian) {
        let a = exp(-dt / tau)
        value = a * value + (1 - a * a).squareRoot() * sigma * gauss.next()
    }
}

private struct LocalFrame {
    let origin: CLLocationCoordinate2D
    let metersPerDegreeLat = 110_574.0
    let metersPerDegreeLon: Double

    init(origin: CLLocationCoordinate2D) {
        self.origin = origin
        let cosLat = max(cos(origin.latitude * Double.pi / 180), 0.01)
        self.metersPerDegreeLon = 111_320.0 * cosLat
    }

    func toLocal(_ c: CLLocationCoordinate2D) -> SIMD2<Double> {
        SIMD2<Double>(
            (c.longitude - origin.longitude) * metersPerDegreeLon,
            (c.latitude - origin.latitude) * metersPerDegreeLat
        )
    }

    func toCoordinate(_ p: SIMD2<Double>) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: origin.latitude + p.y / metersPerDegreeLat,
            longitude: origin.longitude + p.x / metersPerDegreeLon
        )
    }
}

private func length(_ v: SIMD2<Double>) -> Double {
    (v.x * v.x + v.y * v.y).squareRoot()
}

private func cross(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
    a.x * b.y - a.y * b.x
}

// Gleichmaessige Punkte im Abstand ds entlang der Linie.
private func resample(_ points: [SIMD2<Double>], spacing ds: Double) -> [SIMD2<Double>] {
    guard let first = points.first else { return [] }
    var output = [first]
    var previous = first
    var distanceToNext = ds

    for point in points.dropFirst() {
        let segment = length(point - previous)
        if segment <= 0 { continue }
        let direction = (point - previous) / segment
        var offset = 0.0
        while segment - offset >= distanceToNext {
            offset += distanceToNext
            output.append(previous + direction * offset)
            distanceToNext = ds
        }
        distanceToNext -= (segment - offset)
        previous = point
    }

    if let last = points.last, let lastOut = output.last, length(last - lastOut) > 0.5 {
        output.append(last)
    }
    return output
}

// Rundet Ecken leicht ab, wie es echte Fahrer und Gehende tun.
private func smooth(_ points: [SIMD2<Double>], passes: Int) -> [SIMD2<Double>] {
    guard points.count > 2, passes > 0 else { return points }
    var current = points
    for _ in 0..<passes {
        var next = current
        for i in 1..<(current.count - 1) {
            next[i] = current[i - 1] * 0.25 + current[i] * 0.5 + current[i + 1] * 0.25
        }
        current = next
    }
    return current
}

// MARK: - Erzeugung

enum RealisticMotion {
    private static let spacing = 5.0

    // Zeitschritt wie ein echtes iPhone: etwa 1 s mit Jitter und seltenen Luecken.
    private static func nextTick(_ gauss: inout Gaussian) -> Double {
        var dt = 1.0 + 0.12 * gauss.next()
        if Double.random(in: 0..<1) < 0.015 { dt = 2.0 }
        return min(max(dt, 0.6), 2.5)
    }

    // Eine Route abspielen: Rampen, Kurvenlimit, Stopps, Rauschen.
    static func samples(
        route: [CLLocationCoordinate2D],
        mode: MotionMode,
        intensity: Double,
        limits: SpeedLimitProfile? = nil,
        speedFactor: Double = 1.0
    ) -> [MotionSample] {
        guard route.count > 1, let origin = route.first, let lastCoordinate = route.last else { return [] }

        let frame = LocalFrame(origin: origin)
        var gauss = Gaussian()

        var points = resample(route.map { frame.toLocal($0) }, spacing: spacing)
        points = smooth(points, passes: mode.smoothingPasses)
        let n = points.count
        guard n >= 3 else {
            return [MotionSample(coordinate: lastCoordinate, delay: 1.0)]
        }
        let ds = spacing

        // Krümmung je Knoten aus drei Punkten im Abstand von 15 m (Menger-Krümmung)
        var curvature = [Double](repeating: 0, count: n)
        let k = 3
        if n > 2 * k {
            for i in k..<(n - k) {
                let a = points[i - k]
                let b = points[i]
                let c = points[i + k]
                let ab = length(b - a)
                let bc = length(c - b)
                let ac = length(c - a)
                let denominator = ab * bc * ac
                if denominator > 0.001 {
                    curvature[i] = 2 * abs(cross(b - a, c - a)) / denominator
                }
            }
        }

        // Persönlicher Faktor für diese Fahrt (manche gehen oder fahren schneller)
        var personal = min(max(1.0 + 0.09 * gauss.next(), 0.82), 1.18)
        if mode.isDriving { personal = min(max(personal, 0.9), 1.06) }
        if mode == .race { personal = min(max(personal, 0.97), 1.03) }
        personal *= speedFactor

        // Wunschtempo mit langsamer Schwankung entlang der Strecke
        var variation = 0.0
        let rho = exp(-ds / 60.0)
        var target = [Double](repeating: mode.baseSpeed, count: n)
        for i in 0..<n {
            variation = rho * variation + (1 - rho * rho).squareRoot() * mode.speedVariation * gauss.next()
            let factor = min(max(1.0 + variation, 0.7), 1.3)
            var base = mode.baseSpeed
            if mode == .car, let limits {
                base = limits.speed(at: Double(i) * ds)
            }
            target[i] = base * personal * factor
        }

        // Kurvenlimit
        var speed = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let limit = (mode.lateralAccel / max(curvature[i], 0.001)).squareRoot()
            speed[i] = min(target[i], limit)
        }

        // Stopps an Kreuzungen
        var dwell = [Double](repeating: 0, count: n)
        if mode.stopChance > 0 {
            var s = Double.random(in: mode.crossingSpacing)
            let end = Double(n - 1) * ds - 40
            // Auf schnellen Straßen (über 50 km/h) gibt es keine Ampeln
            func isFast(_ distance: Double) -> Bool {
                guard mode == .car, let limits else { return false }
                return limits.speed(at: distance) > 14.5
            }
            while s < end {
                let index = min(max(Int(s / ds), 1), n - 2)
                if !isFast(s) && Double.random(in: 0..<1) < mode.stopChance {
                    dwell[index] = Double.random(in: mode.waitRange)
                }
                s += Double.random(in: mode.crossingSpacing)
            }
            // Scharfe Abbiegungen (Kreuzungen) bremsen Auto und Rad zusätzlich kurz ab
            if mode == .car || mode == .bike || mode == .scooter {
                var i = k
                while i < n - k - 1 {
                    if curvature[i] > 0.07 {
                        if dwell[i] == 0 && !isFast(Double(i) * ds) && Double.random(in: 0..<1) < mode.stopChance * 0.5 {
                            dwell[i] = Double.random(in: 2...20)
                        }
                        i += 8
                    } else {
                        i += 1
                    }
                }
            }
        }

        // Start, Ende und Stopps stehen still
        speed[0] = 0
        speed[n - 1] = 0
        for i in 0..<n where dwell[i] > 0 {
            speed[i] = 0
        }

        // Rückwärts: rechtzeitig bremsen. Vorwärts: nur mit begrenzter Beschleunigung anfahren.
        var back = n - 2
        while back >= 0 {
            speed[back] = min(speed[back], (speed[back + 1] * speed[back + 1] + 2 * mode.decel * ds).squareRoot())
            back -= 1
        }
        for j in 0..<(n - 1) {
            speed[j + 1] = min(speed[j + 1], (speed[j] * speed[j] + 2 * mode.accel * ds).squareRoot())
        }

        // Zeitkarte: Ankunfts- und Abfahrtszeit je Knoten
        var arrive = [Double](repeating: 0, count: n)
        var depart = [Double](repeating: 0, count: n)
        for j in 0..<(n - 1) {
            let sum = max(speed[j] + speed[j + 1], 0.05)
            let duration = 2 * ds / sum
            arrive[j + 1] = depart[j] + duration
            depart[j + 1] = arrive[j + 1] + dwell[j + 1]
        }
        let total = arrive[n - 1]

        // Rauschen
        let noiseScale = max(intensity, 0.05)
        var slowX = OUNoise(sigma: mode.slowNoiseSigma * noiseScale, tau: 50, gauss: &gauss)
        var slowY = OUNoise(sigma: mode.slowNoiseSigma * noiseScale, tau: 50, gauss: &gauss)
        var fastX = OUNoise(sigma: 0.55 * noiseScale, tau: 4, gauss: &gauss)
        var fastY = OUNoise(sigma: 0.55 * noiseScale, tau: 4, gauss: &gauss)

        var output: [MotionSample] = []
        var time = 0.0
        var lastTime = 0.0
        var segment = 0

        while true {
            let dt = nextTick(&gauss)
            time += dt
            if time >= total { break }

            while segment < n - 2 && arrive[segment + 1] <= time {
                segment += 1
            }

            var position = points[segment]
            var moving = false
            if time >= depart[segment] {
                let tau = time - depart[segment]
                let duration = max(arrive[segment + 1] - depart[segment], 0.001)
                let v0 = speed[segment]
                let v1 = speed[segment + 1]
                let acceleration = (v1 - v0) / duration
                let travelled = v0 * tau + 0.5 * acceleration * tau * tau
                let fraction = min(max(travelled / ds, 0), 1)
                position = points[segment] + (points[segment + 1] - points[segment]) * fraction
                moving = true
            }

            slowX.step(dt: dt, gauss: &gauss)
            slowY.step(dt: dt, gauss: &gauss)
            fastX.step(dt: dt, gauss: &gauss)
            fastY.step(dt: dt, gauss: &gauss)
            let fastScale = moving ? 1.0 : 0.4
            let noiseX = slowX.value + fastX.value * fastScale
            let noiseY = slowY.value + fastY.value * fastScale

            // Entlang des Wegs wirkt das Rauschen frei (sieht aus wie Temposchwankung).
            // Quer zum Weg wird es klein gehalten, damit die Position auf dem Weg bleibt.
            var offset = SIMD2<Double>(noiseX, noiseY)
            let heading = points[segment + 1] - points[segment]
            let headingLength = length(heading)
            if headingLength > 0.001 {
                let direction = heading / headingLength
                let normal = SIMD2<Double>(-direction.y, direction.x)
                let along = min(max(noiseX * direction.x + noiseY * direction.y, -6.0), 6.0)
                let across = noiseX * normal.x + noiseY * normal.y
                let limit = mode.maxCrossOffset * min(max(noiseScale, 0.6), 1.7)
                let acrossLimited = min(max(across * 0.4, -limit), limit)
                offset = direction * along + normal * acrossLimited
            }
            let noisy = position + offset
            output.append(MotionSample(coordinate: frame.toCoordinate(noisy), delay: dt))
            lastTime = time
        }

        output.append(MotionSample(coordinate: lastCoordinate, delay: max(total - lastTime, 0.4)))
        return output
    }

    // Stehen bleiben: leichtes Wandern der Position, wie bei echtem GPS im Stillstand.
    static func idle(
        at coordinate: CLLocationCoordinate2D,
        seconds: Double,
        intensity: Double
    ) -> [MotionSample] {
        guard seconds > 0 else { return [] }
        let frame = LocalFrame(origin: coordinate)
        var gauss = Gaussian()
        let noiseScale = max(intensity, 0.05)
        var slowX = OUNoise(sigma: 1.3 * noiseScale, tau: 90, gauss: &gauss)
        var slowY = OUNoise(sigma: 1.3 * noiseScale, tau: 90, gauss: &gauss)
        var fastX = OUNoise(sigma: 0.25 * noiseScale, tau: 5, gauss: &gauss)
        var fastY = OUNoise(sigma: 0.25 * noiseScale, tau: 5, gauss: &gauss)

        var output: [MotionSample] = []
        var time = 0.0
        while time < seconds {
            // Beim Stehen reicht ein Update alle paar Sekunden (schont Akku und Verbindung)
            let dt = nextTick(&gauss) * 2.5
            time += dt
            slowX.step(dt: dt, gauss: &gauss)
            slowY.step(dt: dt, gauss: &gauss)
            fastX.step(dt: dt, gauss: &gauss)
            fastY.step(dt: dt, gauss: &gauss)
            let point = SIMD2<Double>(slowX.value + fastX.value, slowY.value + fastY.value)
            output.append(MotionSample(coordinate: frame.toCoordinate(point), delay: dt))
        }
        return output
    }
}
