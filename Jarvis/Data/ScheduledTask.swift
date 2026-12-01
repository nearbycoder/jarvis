import Foundation
import SwiftData

/// A recurring or one-shot task scheduled to run on device for an assistant and post a notification
/// that deep-links back to that assistant's conversation.
@Model
final class ScheduledTask {
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case daily
        case weekly
        case interval
        case once

        var id: String { rawValue }

        var label: String {
            switch self {
            case .daily: "Daily"
            case .weekly: "Weekly"
            case .interval: "Interval"
            case .once: "Once"
            }
        }

        var symbol: String {
            switch self {
            case .daily: "sun.max"
            case .weekly: "calendar"
            case .interval: "repeat"
            case .once: "clock"
            }
        }
    }

    var id: UUID = UUID()
    /// Short 6-character handle used by the agent (`update_scheduled_task`, `delete_scheduled_task`, etc.).
    var shortID: String = ""
    var title: String = "Scheduled Task"
    var prompt: String = ""
    /// Raw value of `Kind`: "daily" | "weekly" | "interval" | "once".
    var scheduleKindRaw: String = Kind.daily.rawValue
    /// Local wall-clock hour (0...23) for daily/weekly schedules.
    var hour: Int = 9
    /// Local wall-clock minute (0...59) for daily/weekly schedules.
    var minute: Int = 0
    /// Calendar weekday integers (1 = Sunday ... 7 = Saturday) for weekly schedules.
    var weekdays: [Int] = []
    /// Repeat interval in minutes (minimum 15) for interval schedules.
    var intervalMinutes: Int = 60
    /// Target date for one-shot schedules.
    var oneShotDate: Date?
    /// Owner assistant's `Assistant.id`.
    var assistantID: UUID = UUID()
    /// Originating conversation's `Conversation.id` where updates are posted (created on demand if missing).
    var conversationID: UUID?
    var enabled: Bool = true
    var notifyOnComplete: Bool = true
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var nextRunAt: Date?
    var lastRunAt: Date?
    var lastRunSummary: String = ""
    var lastRunError: String = ""
    var lastAppID: String = ""
    var runCount: Int = 0

    init(
        title: String,
        prompt: String,
        kind: Kind,
        hour: Int = 9,
        minute: Int = 0,
        weekdays: [Int] = [],
        intervalMinutes: Int = 60,
        oneShotDate: Date? = nil,
        assistantID: UUID,
        conversationID: UUID? = nil,
        enabled: Bool = true,
        notifyOnComplete: Bool = true
    ) {
        self.id = UUID()
        self.shortID = Self.makeShortID()
        self.title = title
        self.prompt = prompt
        self.scheduleKindRaw = kind.rawValue
        self.hour = min(max(hour, 0), 23)
        self.minute = min(max(minute, 0), 59)
        self.weekdays = Array(Set(weekdays.filter { (1...7).contains($0) })).sorted()
        self.intervalMinutes = max(15, intervalMinutes)
        self.oneShotDate = oneShotDate
        self.assistantID = assistantID
        self.conversationID = conversationID
        self.enabled = enabled
        self.notifyOnComplete = notifyOnComplete
        self.createdAt = Date()
        self.updatedAt = Date()
        self.nextRunAt = computeNextRun(after: Date())
    }

    var kind: Kind {
        get { Kind(rawValue: scheduleKindRaw) ?? .daily }
        set { scheduleKindRaw = newValue.rawValue }
    }

    static func makeShortID() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        return String((0..<6).map { _ in alphabet.randomElement()! })
    }

    /// Computes the next run date strictly after `reference` (or returns `oneShotDate` for an unrun one-shot).
    func computeNextRun(after reference: Date = Date(), calendar: Calendar = .current) -> Date? {
        guard enabled else { return nil }
        switch kind {
        case .daily:
            var comps = DateComponents()
            comps.hour = min(max(hour, 0), 23)
            comps.minute = min(max(minute, 0), 59)
            comps.second = 0
            return calendar.nextDate(after: reference, matching: comps, matchingPolicy: .nextTime, direction: .forward)

        case .weekly:
            let validDays = Array(Set(weekdays.filter { (1...7).contains($0) })).sorted()
            guard !validDays.isEmpty else {
                var comps = DateComponents()
                comps.hour = min(max(hour, 0), 23)
                comps.minute = min(max(minute, 0), 59)
                comps.second = 0
                return calendar.nextDate(after: reference, matching: comps, matchingPolicy: .nextTime, direction: .forward)
            }
            return validDays.compactMap { weekday -> Date? in
                var comps = DateComponents()
                comps.weekday = weekday
                comps.hour = min(max(hour, 0), 23)
                comps.minute = min(max(minute, 0), 59)
                comps.second = 0
                return calendar.nextDate(after: reference, matching: comps, matchingPolicy: .nextTime, direction: .forward)
            }.min()

        case .interval:
            let step = TimeInterval(max(15, intervalMinutes) * 60)
            return reference.addingTimeInterval(step)

        case .once:
            if lastRunAt != nil { return nil }
            return oneShotDate
        }
    }

    /// Returns the next `count` upcoming run dates starting from `nextRunAt` (used to register fallback local notifications).
    func upcomingOccurrences(count: Int, from reference: Date = Date(), calendar: Calendar = .current) -> [Date] {
        guard enabled, count > 0 else { return [] }
        var dates: [Date] = []
        var cursor = nextRunAt ?? computeNextRun(after: reference, calendar: calendar)
        while let date = cursor, dates.count < count {
            if date > reference.addingTimeInterval(-60) {
                dates.append(date)
            }
            if kind == .once { break }
            cursor = computeNextRun(after: date.addingTimeInterval(1), calendar: calendar)
        }
        return dates
    }

    /// Human-readable summary of when this task runs (e.g. "Every day at 8:00 AM", "Weekdays at 9:30 AM").
    var scheduleDescription: String {
        switch kind {
        case .daily:
            return "Every day at \(Self.formattedTime(hour: hour, minute: minute))"
        case .weekly:
            let sorted = Array(Set(weekdays.filter { (1...7).contains($0) })).sorted()
            let time = Self.formattedTime(hour: hour, minute: minute)
            if sorted.isEmpty || sorted.count == 7 { return "Every day at \(time)" }
            if sorted == [2, 3, 4, 5, 6] { return "Weekdays at \(time)" }
            if sorted == [1, 7] { return "Weekends at \(time)" }
            if sorted.count == 1, let single = sorted.first {
                return "Every \(Self.weekdayFullName(single)) at \(time)"
            }
            let names = sorted.map(Self.weekdayShortName).joined(separator: ", ")
            return "\(names) at \(time)"
        case .interval:
            let mins = max(15, intervalMinutes)
            if mins % 60 == 0 {
                let hrs = mins / 60
                return hrs == 1 ? "Every hour" : "Every \(hrs) hours"
            }
            if mins > 60 {
                return "Every \(mins / 60)h \(mins % 60)m"
            }
            return "Every \(mins) minutes"
        case .once:
            if let date = oneShotDate {
                return "Once · \(date.formatted(date: .abbreviated, time: .shortened))"
            }
            return "Once"
        }
    }

    static func formattedTime(hour: Int, minute: Int) -> String {
        var comps = DateComponents()
        comps.hour = min(max(hour, 0), 23)
        comps.minute = min(max(minute, 0), 59)
        let date = Calendar.current.date(from: comps) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }

    static func weekdayShortName(_ weekday: Int) -> String {
        let symbols = Calendar.current.shortWeekdaySymbols
        guard weekday >= 1, weekday <= symbols.count else { return "?" }
        return symbols[weekday - 1]
    }

    static func weekdayFullName(_ weekday: Int) -> String {
        let symbols = Calendar.current.weekdaySymbols
        guard weekday >= 1, weekday <= symbols.count else { return "Day" }
        return symbols[weekday - 1]
    }

    /// Parses weekday labels ("mon", "monday", "weekdays", "weekends", or 1..7) into Calendar weekday ints (1=Sun..7=Sat).
    static func parseWeekdays(_ raw: [Any]) -> [Int] {
        var result = Set<Int>()
        for item in raw {
            if let num = item as? NSNumber {
                let value = num.intValue
                if (1...7).contains(value) { result.insert(value) }
                continue
            }
            guard let text = (item as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { continue }
            switch text {
            case "sun", "sunday", "0", "7": result.insert(1)
            case "mon", "monday", "1": result.insert(2)
            case "tue", "tues", "tuesday", "2": result.insert(3)
            case "wed", "weds", "wednesday", "3": result.insert(4)
            case "thu", "thur", "thurs", "thursday", "4": result.insert(5)
            case "fri", "friday", "5": result.insert(6)
            case "sat", "saturday", "6": result.insert(7)
            case "weekdays", "weekday": result.formUnion([2, 3, 4, 5, 6])
            case "weekends", "weekend": result.formUnion([1, 7])
            case "everyday", "daily", "all": result.formUnion(1...7)
            default: break
            }
        }
        return result.sorted()
    }

    /// Parses "HH:MM" (24-hour) or "8:30 AM" / "6pm" strings into `(hour, minute)`.
    static func parseTime(_ raw: String) -> (hour: Int, minute: Int)? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pattern = #"^(\d{1,2})(?::(\d{2}))?\s*(am|pm)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
              let hourRange = Range(match.range(at: 1), in: cleaned),
              var hour = Int(cleaned[hourRange]) else { return nil }
        let minute: Int
        if let minRange = Range(match.range(at: 2), in: cleaned), let parsed = Int(cleaned[minRange]) {
            minute = parsed
        } else {
            minute = 0
        }
        guard (0...59).contains(minute) else { return nil }
        if let merRange = Range(match.range(at: 3), in: cleaned) {
            let meridiem = String(cleaned[merRange])
            guard (1...12).contains(hour) else { return nil }
            if meridiem == "am" {
                hour = (hour == 12) ? 0 : hour
            } else if meridiem == "pm" {
                hour = (hour == 12) ? 12 : hour + 12
            }
        }
        guard (0...23).contains(hour) else { return nil }
        return (hour, minute)
    }

    /// Parses ISO-8601 timestamps (with or without fractional seconds/timezone) or "YYYY-MM-DD HH:MM".
    static func parseDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoFrac.date(from: trimmed) { return d }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: trimmed) { return d }

        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.timeZone = .current
            df.dateFormat = format
            if let d = df.date(from: trimmed) { return d }
        }
        return nil
    }
}
