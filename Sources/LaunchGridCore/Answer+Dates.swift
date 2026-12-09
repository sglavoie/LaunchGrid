import Foundation

extension Answer {
    // MARK: Dates

    static let weekPhrases: Set<String> = [
        "week number", "week no", "week no.", "week #", "week num", "what week is it", "which week is it",
        "what week is this", "current week", "iso week", "week of the year", "what week number is it",
    ]

    static let monthNames: [String: Int] = [
        "jan": 1, "january": 1, "feb": 2, "february": 2, "mar": 3, "march": 3, "apr": 4, "april": 4, "may": 5,
        "jun": 6, "june": 6, "jul": 7, "july": 7, "aug": 8, "august": 8, "sep": 9, "sept": 9, "september": 9,
        "oct": 10, "october": 10, "nov": 11, "november": 11, "dec": 12, "december": 12,
    ]

    /// "days until dec 25" (the next one, without a year), "days since jan 1", "days until
    /// 2027-01-01"; "100 days from now", "in 3 weeks", "10 days ago"; "week number".
    static func date(_ q: String, now: Date, timeZone: TimeZone, locale: Locale) -> Answer? {
        let lower = q.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = locale
        if weekPhrases.contains(lower) { return weekNumber(now: now, timeZone: timeZone, locale: locale) }
        let counts: [(String, Bool)] = [
            ("how many days until ", true), ("how many days till ", true), ("how many days since ", false),
            ("days until ", true), ("days till ", true), ("days to ", true), ("days since ", false),
        ]
        if let (prefix, ahead) = counts.first(where: { lower.hasPrefix($0.0) }) {
            return dayCount(String(lower.dropFirst(prefix.count)), ahead: ahead, now: now, calendar: calendar, locale: locale)
        }
        return dayOffset(q, lower, now: now, calendar: calendar, locale: locale)
    }

    static func dayCount(_ text: String, ahead: Bool, now: Date, calendar: Calendar, locale: Locale) -> Answer? {
        guard let (month, day, year) = dayAndMonth(text) else { return nil }
        let today = calendar.startOfDay(for: now)
        let thisYear = calendar.component(.year, from: today)
        let target: Date
        if let year {
            guard let d = validDate(year, month, day, calendar) else { return nil }
            target = d
        } else {
            // The next one ahead, or the last one behind; today counts as either. Leap days
            // come round every four years or so.
            let years = ahead ? Array(thisYear...thisYear + 8) : Array((thisYear - 8...thisYear).reversed())
            guard let d = years.lazy.compactMap({ validDate($0, month, day, calendar) })
                .first(where: { ahead ? $0 >= today : $0 <= today }) else { return nil }
            target = d
        }
        guard let days = calendar.dateComponents([.day], from: ahead ? today : target, to: ahead ? target : today).day,
              days >= 0 else { return nil }
        let f = DateFormatter()
        f.locale = locale
        f.timeZone = calendar.timeZone
        f.setLocalizedDateFormatFromTemplate(calendar.component(.year, from: target) == thisYear ? "EEEEdMMMM" : "EEEEdMMMMy")
        return Answer(question: ahead ? String(localized: "Days until") : String(localized: "Days since"),
                      value: String(localized: "\(days) days"), note: f.string(from: target), kind: .date)
    }

    /// Midnight on that day, or nil if there's no such day ("feb 30").
    static func validDate(_ year: Int, _ month: Int, _ day: Int, _ calendar: Calendar) -> Date? {
        guard let d = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        let parts = calendar.dateComponents([.year, .month, .day], from: d)
        return parts.year == year && parts.month == month && parts.day == day ? d : nil
    }

    /// "dec 25", "25 december", "dec 25, 2027", "25th dec 2027", "2027-01-01", "christmas",
    /// "new year".
    static func dayAndMonth(_ text: String) -> (month: Int, day: Int, year: Int?)? {
        let s = text.trimmingCharacters(in: .whitespaces)
        switch s {
        case "christmas", "xmas": return (12, 25, nil)
        case "new year", "new years", "new year's", "new year’s", "new year's day", "new year’s day": return (1, 1, nil)
        default: break
        }
        let iso = s.split(separator: "-", omittingEmptySubsequences: false)
        if iso.count == 3, iso[0].count == 4, (1...2).contains(iso[1].count), (1...2).contains(iso[2].count),
           let y = Int(iso[0]), let m = Int(iso[1]), let d = Int(iso[2]), (1...12).contains(m) {
            return (m, d, y)
        }
        let words = s.replacingOccurrences(of: ",", with: " ").split(separator: " ").map(String.init)
        guard (2...3).contains(words.count) else { return nil }
        func day(_ w: String) -> Int? {
            var t = w
            for suffix in ["st", "nd", "rd", "th"] where t.hasSuffix(suffix) { t.removeLast(2); break }
            guard t.count <= 2, let d = Int(t), (1...31).contains(d) else { return nil }
            return d
        }
        var year: Int?
        if words.count == 3 {
            guard words[2].count == 4, let y = Int(words[2]), (1900...2200).contains(y) else { return nil }
            year = y
        }
        if let m = monthNames[words[0]], let d = day(words[1]) { return (m, d, year) }
        if let d = day(words[0]), let m = monthNames[words[1]] { return (m, d, year) }
        return nil
    }

    static let offsetUnits: [String: Calendar.Component] = [
        "day": .day, "days": .day, "week": .weekOfYear, "weeks": .weekOfYear, "wk": .weekOfYear, "wks": .weekOfYear,
        "month": .month, "months": .month, "year": .year, "years": .year,
    ]

    /// "in 100 days", "100 days from now", "3 weeks from today", "10 days ago": the date then.
    static func dayOffset(_ q: String, _ lower: String, now: Date, calendar: Calendar, locale: Locale) -> Answer? {
        var words = lower.split(separator: " ").map(String.init)
        var sign = 0
        if words.first == "in" {
            words.removeFirst()
            sign = 1
        } else if words.suffix(2) == ["from", "now"] || words.suffix(2) == ["from", "today"] {
            words.removeLast(2)
            sign = 1
        } else if words.last == "ago" {
            words.removeLast()
            sign = -1
        } else if words.last == "later" {
            words.removeLast()
            sign = 1
        }
        guard sign != 0, words.count == 2, words[0].count <= 5, words[0].allSatisfy({ $0.isASCII && $0.isNumber }),
              let n = Int(words[0]), let unit = offsetUnits[words[1]],
              let date = calendar.date(byAdding: unit, value: sign * n, to: now) else { return nil }
        let full = DateFormatter()
        full.locale = locale
        full.timeZone = calendar.timeZone
        full.dateStyle = .full
        let iso = DateFormatter()
        iso.locale = Locale(identifier: "en_US_POSIX")
        iso.timeZone = calendar.timeZone
        iso.dateFormat = "yyyy-MM-dd"
        return Answer(question: q, value: full.string(from: date), note: iso.string(from: date), kind: .date)
    }

    /// The ISO 8601 week now, with the days it runs from and to.
    static func weekNumber(now: Date, timeZone: TimeZone, locale: Locale) -> Answer? {
        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = timeZone
        iso.locale = locale
        guard let week = iso.dateComponents([.weekOfYear], from: now).weekOfYear,
              let span = iso.dateInterval(of: .weekOfYear, for: now) else { return nil }
        let f = DateIntervalFormatter()
        f.locale = locale
        f.timeZone = timeZone
        // Written as usual: the ISO calendar writes "2026 Jan 12–18".
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = timeZone
        gregorian.locale = locale
        f.calendar = gregorian
        f.dateTemplate = "dMMMy"
        let range = f.string(from: span.start, to: span.end.addingTimeInterval(-1))
        return Answer(question: String(localized: "Week number"), value: String(week), note: range, kind: .date)
    }
}
