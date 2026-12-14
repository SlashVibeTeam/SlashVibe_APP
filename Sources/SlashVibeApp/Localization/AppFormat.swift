import Foundation

/// Dates and relative times in the UI, all formatted in the current UI language.
enum AppFormat {
    static func shortDate(_ date: Date, now: Date = Date()) -> String {
        date.formatted(monthDay(date, now: now))
    }

    static func shortDateTime(_ date: Date, now: Date = Date()) -> String {
        date.formatted(monthDay(date, now: now).hour().minute())
    }

    /// Month, day and time, never the year. For the credits reset, which is at most a month ahead: a reset in
    /// January read in December is still the next one, and the year only lengthens the line.
    static func monthDayTime(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(locale: AppLocale.resolutionLocale).month(.abbreviated).day().hour().minute())
    }

    static func fullDate(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(locale: AppLocale.resolutionLocale).year().month(.abbreviated).day())
    }

    static func relative(_ date: Date, now: Date = Date()) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = AppLocale.resolutionLocale
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: now)
    }

    /// Month and day, plus the year when the date falls outside the current calendar year: a yearly renewal a year
    /// out would otherwise read as a date just past.
    private static func monthDay(_ date: Date, now: Date) -> Date.FormatStyle {
        let style = Date.FormatStyle(locale: AppLocale.resolutionLocale).month(.abbreviated).day()
        return Calendar.current.isDate(date, equalTo: now, toGranularity: .year) ? style : style.year()
    }
}
