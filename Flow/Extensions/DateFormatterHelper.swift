import Foundation

/// DateFormatters partagés pour éviter de recréer ces objets coûteux à chaque appel.
/// Apple recommande de réutiliser les DateFormatter car leur initialisation est très lente.
nonisolated enum DateFormat {
    /// Format Navitia standard : "yyyyMMdd'T'HHmmss" (ex: "20260215T183000")
    static let navitia: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Europe/Paris")
        return formatter
    }()

    /// Format Navitia avec timezone Europe/Paris
    static let navitiaParisTimezone: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Europe/Paris")
        return formatter
    }()

    /// Format heure courte : "HH:mm"
    static let shortTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Europe/Paris")
        return formatter
    }()

    private static let parisTimeZone = TimeZone(identifier: "Europe/Paris") ?? .current

    /// Parseur ultra-rapide thread-safe pour les chaînes Navitia `"yyyyMMdd'T'HHmmss"` (Europe/Paris),
    /// évitant l'overhead verrou/ICU de `DateFormatter.date(from:)`.
    static func parseNavitiaDate(_ string: String) -> Date? {
        let utf8 = string.utf8
        guard utf8.count == 15 else {
            return navitiaParisTimezone.date(from: string)
        }
        var b = [UInt8]()
        b.reserveCapacity(15)
        for byte in utf8 { b.append(byte) }
        guard b[8] == 0x54 else { // 'T'
            return navitiaParisTimezone.date(from: string)
        }

        @inline(__always)
        func digit(_ byte: UInt8) -> Int? {
            guard byte >= 0x30 && byte <= 0x39 else { return nil }
            return Int(byte - 0x30)
        }

        guard let y0 = digit(b[0]), let y1 = digit(b[1]), let y2 = digit(b[2]), let y3 = digit(b[3]),
              let m0 = digit(b[4]), let m1 = digit(b[5]),
              let d0 = digit(b[6]), let d1 = digit(b[7]),
              let h0 = digit(b[9]), let h1 = digit(b[10]),
              let min0 = digit(b[11]), let min1 = digit(b[12]),
              let s0 = digit(b[13]), let s1 = digit(b[14]) else {
            return navitiaParisTimezone.date(from: string)
        }

        let year = y0 * 1000 + y1 * 100 + y2 * 10 + y3
        let month = m0 * 10 + m1
        let day = d0 * 10 + d1
        let hour = h0 * 10 + h1
        let minute = min0 * 10 + min1
        let second = s0 * 10 + s1

        guard (1...12).contains(month),
              (1...31).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second) else {
            return navitiaParisTimezone.date(from: string)
        }

        // Algorithme civil-to-days (Howard Hinnant) pour convertir en secondes UTC depuis 1970
        let yAdj = year - (month <= 2 ? 1 : 0)
        let era = (yAdj >= 0 ? yAdj : yAdj - 399) / 400
        let yoe = yAdj - era * 400
        let mAdj = month + (month > 2 ? -3 : 9)
        let doy = (153 * mAdj + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let daysSinceEpoch = era * 146097 + doe - 719468

        let wallSeconds = Double(daysSinceEpoch) * 86400.0 + Double(hour * 3600 + minute * 60 + second)
        let approx = Date(timeIntervalSince1970: wallSeconds)
        let offset1 = parisTimeZone.secondsFromGMT(for: approx)
        let pass1 = Date(timeIntervalSince1970: wallSeconds - Double(offset1))
        let offset2 = parisTimeZone.secondsFromGMT(for: pass1)
        return offset1 == offset2 ? pass1 : Date(timeIntervalSince1970: wallSeconds - Double(offset2))
    }

    // MARK: - Helpers communs

    /// Calcule le temps restant à partir d'une date Navitia (ex: "3 min", "0 min")
    static func timeRemaining(from dateString: String) -> String {
        guard let date = parseNavitiaDate(dateString) else { return "" }
        let diff = Int(date.timeIntervalSinceNow / 60)
        if diff <= 0 { return "0 min" }
        return "\(diff) min"
    }

    /// Calcule le temps restant ou écoulé (ex: "3 min", "Parti (3m)")
    static func timeRemainingWithPast(from dateString: String) -> String {
        guard let date = parseNavitiaDate(dateString) else { return "" }
        let diff = Int(date.timeIntervalSinceNow / 60)
        if diff < 0 {
            return "Parti (\(abs(diff))m)"
        } else if diff == 0 {
            return "0 min"
        }
        return "\(diff) min"
    }

    /// Formate une date Navitia en heure courte (ex: "18:30")
    static func formatTime(from dateString: String) -> String {
        guard let date = parseNavitiaDate(dateString) else { return dateString }
        return shortTime.string(from: date)
    }

    static let parisDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Europe/Paris")
        return formatter
    }()

    static func parisDayString(from date: Date) -> String {
        parisDayFormatter.string(from: date)
    }

    private static let parisCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        return cal
    }()

    static func parisMidnight(fromDayString dayString: String) -> Date? {
        guard let date = parisDayFormatter.date(from: dayString) else { return nil }
        return parisCalendar.startOfDay(for: date)
    }
}
