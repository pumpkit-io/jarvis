import Foundation

extension ConversationRow {
    /// When the row's event happened, or nil for a time the Hub did not send in UTC.
    public var date: Date? { utcDate(time) }
}

/// The date and time shown on every message, in the reader's locale and time zone.
public struct MessageStamp: Equatable, Sendable {
    public let day: String
    public let time: String
    public let text: String

    public init(_ date: Date, now: Date = Date(), locale: Locale = .autoupdatingCurrent,
                timeZone: TimeZone = .autoupdatingCurrent) {
        self = MessageStampFormat(now: now, locale: locale, timeZone: timeZone).stamp(date)
    }

    init(day: String, time: String) {
        self.day = day
        self.time = time
        text = "\(day) \(time)"
    }
}

/// Stamps many messages with one set of styles: building them took about 6 µs of a 7.7 µs stamp on a Mac.
public struct MessageStampFormat: Equatable, Sendable {
    private let calendar: Calendar
    private let year: Int
    private let day: Date.FormatStyle
    private let time: Date.FormatStyle
    /// Autoupdating locales and zones compare equal whatever they resolve to, so equality reads what they resolve to now.
    private let resolved: [String]

    public init(now: Date = Date(), locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) {
        var calendar = locale.calendar
        calendar.timeZone = timeZone
        self.calendar = calendar
        year = calendar.component(.year, from: now)
        day = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).day().month(.abbreviated)
        time = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).hour().minute()
        // A reference stamp catches the region's day order and the 24-hour setting, which identifiers miss.
        let reference = Date(timeIntervalSince1970: 0)
        resolved = [timeZone.identifier, locale.identifier,
                    reference.formatted(day), reference.formatted(time)]
    }

    public static func == (lhs: MessageStampFormat, rhs: MessageStampFormat) -> Bool {
        lhs.year == rhs.year && lhs.resolved == rhs.resolved
    }

    public func stamp(_ date: Date) -> MessageStamp {
        let showsYear = calendar.component(.year, from: date) != year
        return MessageStamp(day: date.formatted(showsYear ? day.year() : day), time: date.formatted(time))
    }
}
