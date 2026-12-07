import Foundation

// Verständliche deutsche Hilfe, wenn das Setzen des Standorts scheitert (Eve-Patch).
// Prüft die Lage auf dem Handy (Mobilfunk oder WLAN, LocalDevVPN aktiv, Dienst erreichbar) und sagt,
// was zu tun ist, statt nur "Fehler 3". Muss im Hintergrund laufen, weil die Prüfung kurz dauert.
enum LocationErrorHelp {
    // Vom Abbrechen-Knopf gesetzt, wenn die App auf den Flugmodus wartet
    static var cancelWait = false

    static func text(for code: Int32, targetIP: String) -> String {
        let body: String
        switch code {
        case 1:
            body = "Die Ziel-IP ist ungültig. Stelle in den Einstellungen 10.7.0.1 ein."
        case 2:
            body = "Die Pairing-Datei fehlt oder ist kaputt. Lege sie mit iloader neu ab (Pairing-Datei verwalten, dann Ablegen) und öffne StikDebug danach neu."
        default:
            let error = NSError(domain: "StikDebug", code: Int(code), userInfo: [
                "ConnectionStage": "tunnel",
                "ConnectionTargetIP": targetIP
            ])
            body = german(ConnectionDiagnostics.diagnose(error, targetIP: targetIP), code: code)
        }
        return body + "\n\n(Fehlercode \(code))"
    }

    private static func german(_ diagnosis: ConnectionDiagnosis, code: Int32) -> String {
        switch diagnosis.problem {
        case .pairingFile, .pairingRejected:
            return "Die Pairing-Datei fehlt oder wird abgelehnt. Lege sie mit iloader neu ab (Pairing-Datei verwalten, dann Ablegen)."
        case .invalidAddress:
            return "Die Ziel-IP ist ungültig. Stelle in den Einstellungen 10.7.0.1 ein."
        case .deviceLocked:
            return "Das Handy ist gesperrt. Entsperre es und tippe noch einmal."
        case .developerMode:
            return "Der Entwicklermodus ist aus. Schalte ihn unter Einstellungen, Datenschutz & Sicherheit ein und starte das Handy neu."
        case .developerService:
            return "Der Entwickler-Dienst ist nicht bereit, vermutlich ist das Developer Disk Image nicht geladen. Verbinde dich einmal mit WLAN und lade das Image in den Einstellungen der App neu."
        case .cellular:
            return "Du hast nur Mobilfunk, ohne WLAN klappt die Verbindung so nicht. Lass LocalDevVPN an, schalte den Flugmodus ein und tippe NOCH IM FLUGMODUS auf Standort setzen oder Los. Erst wenn das geklappt hat, kannst du den Flugmodus wieder ausschalten, die Verbindung bleibt."
        case .networkUnavailable:
            return "Der Flugmodus ist an, aber die Verbindung steht noch nicht. Schalte den Flugmodus aus, prüfe LocalDevVPN und tippe noch einmal."
        case .noVPN:
            return "LocalDevVPN ist nicht verbunden. Öffne LocalDevVPN, tippe auf Verbinden, komm zurück und tippe noch einmal."
        case .vpnUnresponsive:
            return "LocalDevVPN antwortet nicht. Trenne es in LocalDevVPN und verbinde es neu, dann tippe noch einmal."
        case .serviceUnreachable:
            return "Der Pairing-Dienst des Handys ist nicht erreichbar. Starte das Handy neu, verbinde LocalDevVPN wieder und tippe noch einmal."
        case .connectionRefused:
            return "Die Verbindung wurde abgelehnt. Starte das Handy neu und tippe noch einmal."
        case .unknown:
            if code == 3 {
                return "Die Verbindung zum Handy kommt nicht zustande. Prüfe: LocalDevVPN ist verbunden, das Handy ist entsperrt. Hast du nur Mobilfunk, schalte kurz den Flugmodus ein (LocalDevVPN bleibt an) und tippe noch einmal. Hilft das nicht, starte das Handy neu."
            }
            return "Der Entwickler-Dienst antwortet nicht. Prüfe: Handy entsperrt, Entwicklermodus an, Developer Disk Image geladen. Hilft das nicht, starte das Handy neu."
        }
    }
}
