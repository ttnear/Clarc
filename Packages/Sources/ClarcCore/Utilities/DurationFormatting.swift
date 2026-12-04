import Foundation

public extension TimeInterval {
    func formattedDuration(locale: Locale) -> String {
        Duration.seconds(Int(self)).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated).locale(locale))
    }

    /// Converts seconds to "Xm Ys" or "Ys" format
    var formattedDuration: String {
        let total = Int(self)
        let m = total / 60
        let s = total % 60
        return m > 0 ? "\(m)m \(s)s" : "\(s)s"
    }
}
