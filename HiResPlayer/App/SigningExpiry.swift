import Foundation

/// When this install stops opening. Apps installed from Xcode with a free Apple ID are signed for 7 days;
/// the date is in the provisioning profile Xcode puts inside the app (embedded.mobileprovision).
/// Nil for App Store / TestFlight installs (they have no such file) and in the Simulator.
enum SigningExpiry {
    static let date: Date? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return nil }
        // The file is a signed envelope with a plain XML property list inside: cut that list out and read it.
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else { return nil }
        let plist = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let dict = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any] else {
            return nil
        }
        return dict["ExpirationDate"] as? Date
    }()

    /// Whole days left (0 on the last day), or nil when unknown.
    static var daysLeft: Int? {
        guard let date else { return nil }
        return max(0, Int(date.timeIntervalSinceNow / 86_400))
    }

    /// Worth a warning: two days or less.
    static var isSoon: Bool { (daysLeft ?? .max) <= 2 }

    static var dateText: String {
        date?.formatted(date: .abbreviated, time: .shortened) ?? ""
    }
}
