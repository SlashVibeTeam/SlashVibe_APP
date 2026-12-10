import Foundation

/// Dates and relative times in the UI, all formatted in the current UI language.
enum AppFormat {
    static func shortDate(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(locale: AppLocale.resolutionLocale).month(.abbreviated).day())
    }

    static func shortDateTime(_ date: Date) -> String {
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
}
