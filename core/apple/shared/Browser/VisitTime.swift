import Foundation

/// When a history entry was visited: the time for today, the date and time before that.
enum VisitTime {
    static func label(
        _ date: Date,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        // The locale's own short time, as the system clock writes it: "00:52", not "0:52".
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateStyle = calendar.isDate(date, inSameDayAs: now) ? .none : .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
