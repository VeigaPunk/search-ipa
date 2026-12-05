import Foundation

/// ISO-8601 instants as Exa sends and expects them, without locale- or platform-dependent
/// formatters. `parse` accepts the timestamp, offset timestamp and date-only forms Exa returns
/// (Android's `publishedInstant`); `format` writes `java.time.Instant.toString`'s UTC form.
enum ExaInstant {
    /// Seconds since 1970, or nil for a blank or unreadable value.
    /// Accepts `2026-11-21T09:00:00Z`, `2026-11-21T09:00:00.123Z`, `2026-11-21T11:00:00+02:00`
    /// (seconds optional) and `2026-11-21` (midnight UTC).
    static func parse(_ value: String?) -> TimeInterval? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var scanner = Cursor(Array(value.utf8))
        guard let year = scanner.digits(4), scanner.take(UInt8(ascii: "-")),
              let month = scanner.digits(2), scanner.take(UInt8(ascii: "-")),
              let day = scanner.digits(2),
              (1...12).contains(month), (1...daysIn(month: month, year: year)).contains(day) else { return nil }
        let midnight = TimeInterval(daysFromCivil(year: year, month: month, day: day)) * 86_400
        if scanner.atEnd { return midnight }

        guard scanner.take(UInt8(ascii: "T")) || scanner.take(UInt8(ascii: "t")),
              let hour = scanner.digits(2), scanner.take(UInt8(ascii: ":")),
              let minute = scanner.digits(2), hour < 24, minute < 60 else { return nil }
        var seconds = 0.0
        if scanner.take(UInt8(ascii: ":")) {
            guard let whole = scanner.digits(2), whole < 60 else { return nil }
            seconds = Double(whole)
            if scanner.take(UInt8(ascii: ".")) {
                var scale = 0.1
                var count = 0
                while let digit = scanner.digit() {
                    seconds += Double(digit) * scale
                    scale /= 10
                    count += 1
                }
                guard (1...9).contains(count) else { return nil }
            }
        }

        let offset: Int
        if scanner.take(UInt8(ascii: "Z")) || scanner.take(UInt8(ascii: "z")) {
            offset = 0
        } else if let sign = scanner.sign() {
            guard let hours = scanner.digits(2), scanner.take(UInt8(ascii: ":")),
                  let minutes = scanner.digits(2), hours <= 18, minutes < 60 else { return nil }
            offset = sign * (hours * 3600 + minutes * 60)
        } else {
            return nil
        }
        guard scanner.atEnd else { return nil }
        return midnight + TimeInterval(hour * 3600 + minute * 60) + seconds - TimeInterval(offset)
    }

    /// `yyyy-MM-ddTHH:mm:ssZ`, with `.SSS` milliseconds when the instant has any.
    static func format(_ date: Date) -> String {
        let millis = Int64((date.timeIntervalSince1970 * 1000).rounded())
        let days = floorDiv(millis, 86_400_000)
        let ofDay = millis - days * 86_400_000
        let (year, month, day) = civilFromDays(days)
        let second = ofDay / 1000
        var text = pad(year, 4) + "-" + pad(month, 2) + "-" + pad(day, 2) + "T"
            + pad(Int(second / 3600), 2) + ":" + pad(Int(second % 3600 / 60), 2) + ":" + pad(Int(second % 60), 2)
        if ofDay % 1000 != 0 { text += "." + pad(Int(ofDay % 1000), 3) }
        return text + "Z"
    }

    // MARK: Civil calendar (proleptic Gregorian, Howard Hinnant's algorithms)

    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(month <= 2 ? year - 1 : year)
        let era = floorDiv(y, 400)
        let yoe = y - era * 400
        let m = Int64(month)
        let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func civilFromDays(_ days: Int64) -> (Int, Int, Int) {
        let z = days + 719_468
        let era = floorDiv(z, 146_097)
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        return (Int(year), Int(month), Int(day))
    }

    private static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    private static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
        let q = a / b
        return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q
    }

    private static func pad(_ value: Int, _ width: Int) -> String {
        let digits = String(value)
        return digits.count >= width ? digits : String(repeating: "0", count: width - digits.count) + digits
    }

    private struct Cursor {
        let bytes: [UInt8]
        var index = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        var atEnd: Bool { index == bytes.count }

        mutating func take(_ byte: UInt8) -> Bool {
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        mutating func digit() -> Int? {
            guard index < bytes.count, (48...57).contains(bytes[index]) else { return nil }
            defer { index += 1 }
            return Int(bytes[index] - 48)
        }

        mutating func digits(_ count: Int) -> Int? {
            var value = 0
            for _ in 0..<count {
                guard let d = digit() else { return nil }
                value = value * 10 + d
            }
            return value
        }

        mutating func sign() -> Int? {
            if take(UInt8(ascii: "+")) { return 1 }
            if take(UInt8(ascii: "-")) { return -1 }
            return nil
        }
    }
}
