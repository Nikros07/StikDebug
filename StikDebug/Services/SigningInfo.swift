import Foundation

// Liest aus dem eingebetteten Profil, wann die Signatur der App abläuft (bei der kostenlosen Apple-ID nach 7 Tagen).
enum SigningInfo {
    static var expirationDate: Date? {
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let data = FileManager.default.contents(atPath: path),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)),
              start.lowerBound < end.upperBound else {
            return nil
        }
        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let date = plist["ExpirationDate"] as? Date else {
            return nil
        }
        return date
    }
}
