import Foundation
import SearchCore

// Short relative timestamps shared by the tabs (Android ui/home/RelativeTime.kt).

private let minuteMillis: Int64 = 60_000

/// "Just now", "5m ago", "3h ago", "Yesterday", "4d ago", then a date ("Mar 12", or "Mar 12, 2024"
/// in another year). `millis` is milliseconds since 1970.
func relativeTime(_ millis: Int64, now: Date = Date(), timeZone: TimeZone = .current, locale: Locale = .current) -> String {
    let nowMillis = epochMillis(now)
    let elapsed = nowMillis - millis
    if elapsed > -minuteMillis && elapsed < minuteMillis { return "Just now" }
    let today = DayStamp(millis: nowMillis, timeZone: timeZone)
    if millis > nowMillis { return dateLabel(DayStamp(millis: millis, timeZone: timeZone), today: today, locale: locale) }
    let minutes = elapsed / minuteMillis
    if minutes < 60 { return "\(minutes)m ago" }
    let hours = minutes / 60
    if hours < 24 { return "\(hours)h ago" }
    return dayLabel(DayStamp(millis: millis, timeZone: timeZone), today: today, locale: locale)
}

/// Label for a story's `publishedDate` (ISO 8601: full timestamp, local date-time or bare date),
/// or nil when it is missing or unreadable. Exa reports many dates as midnight UTC, which only says
/// which day, so those get day-level labels ("Today", "Yesterday") instead of "15h ago".
func publishedLabel(_ raw: String?, now: Date = Date(), timeZone: TimeZone = .current, locale: Locale = .current) -> String? {
    guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
    let today = DayStamp(millis: epochMillis(now), timeZone: timeZone)
    if let instant = parseInstant(text) {
        let utc = DayStamp.utcCalendar.dateComponents([.hour, .minute, .second, .nanosecond], from: instant)
        let midnight = utc.hour == 0 && utc.minute == 0 && utc.second == 0 && (utc.nanosecond ?? 0) == 0
        if !midnight { return relativeTime(epochMillis(instant), now: now, timeZone: timeZone, locale: locale) }
        return dayLabel(DayStamp(date: instant, calendar: DayStamp.utcCalendar), today: today, locale: locale)
    }
    guard let date = DayStamp(isoDate: String(text.prefix(10))) else { return nil }
    return dayLabel(date, today: today, locale: locale)
}

/// A calendar day, independent of any time zone once made.
private struct DayStamp: Equatable {
    let year: Int, month: Int, day: Int

    static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    init(date: Date, calendar: Calendar) {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        year = parts.year ?? 1970
        month = parts.month ?? 1
        day = parts.day ?? 1
    }

    init(millis: Int64, timeZone: TimeZone) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.init(date: Date(timeIntervalSince1970: Double(millis) / 1000), calendar: calendar)
    }

    /// "yyyy-MM-dd"; nil when it is not a real date.
    init?(isoDate: String) {
        let parts = isoDate.split(separator: "-", omittingEmptySubsequences: false)
        guard isoDate.count == 10, parts.count == 3,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let noon = DayStamp.utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))
        else { return nil }
        // Rejects dates the calendar would roll over (2024-02-31).
        let check = DayStamp(date: noon, calendar: DayStamp.utcCalendar)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        self = check
    }

    /// Noon UTC of this day: a stable instant for day arithmetic and formatting.
    var noonUTC: Date {
        DayStamp.utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12)) ?? Date(timeIntervalSince1970: 0)
    }

    func days(until other: DayStamp) -> Int {
        DayStamp.utcCalendar.dateComponents([.day], from: noonUTC, to: other.noonUTC).day ?? 0
    }
}

private func dayLabel(_ date: DayStamp, today: DayStamp, locale: Locale) -> String {
    let days = date.days(until: today)
    if days <= 0 && date != today { return dateLabel(date, today: today, locale: locale) }
    if days == 0 { return "Today" }
    if days == 1 { return "Yesterday" }
    if days < 7 { return "\(days)d ago" }
    return dateLabel(date, today: today, locale: locale)
}

private func dateLabel(_ date: DayStamp, today: DayStamp, locale: Locale) -> String {
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = date.year == today.year ? "MMM d" : "MMM d, yyyy"
    return formatter.string(from: date.noonUTC)
}

/// A full timestamp with an offset or "Z", or a local date-time read as UTC.
private func parseInstant(_ text: String) -> Date? {
    let withFraction = ISO8601DateFormatter()
    withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    if let date = plain.date(from: text) ?? withFraction.date(from: text) { return date }
    let local = DateFormatter()
    local.locale = Locale(identifier: "en_US_POSIX")
    local.timeZone = TimeZone(identifier: "UTC")
    for format in ["yyyy-MM-dd'T'HH:mm:ss.SSSSSS", "yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm"] {
        local.dateFormat = format
        if let date = local.date(from: text) { return date }
    }
    return nil
}
