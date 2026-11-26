import Foundation
import Combine
import AppKit

enum FocusMode: String, Codable, CaseIterable {
    case classic = "经典循环", single = "专注单轮", light = "轻量循环"
}

enum FocusPhase: String, Codable {
    case work = "专注", shortBreak = "短休息", longBreak = "长休息"
}

struct FocusTask: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    static let general = Self(id: "general", title: "专注工作")
}

struct FocusSettings: Codable, Equatable {
    var mode = FocusMode.classic
    var automatic = false
    var work = 25
    var shortBreak = 5
    var longBreak = 15
    var cycle = 4
    var goal = 0
    var startHour = 0
    var sound = true

    func duration(_ phase: FocusPhase) -> Int {
        switch phase {
        case .work: return work * 60
        case .shortBreak: return shortBreak * 60
        case .longBreak: return longBreak * 60
        }
    }
}

struct FocusRecord: Codable, Identifiable {
    var id = UUID()
    let task: FocusTask
    let spans: [DateInterval]
    let ended: Date
    let completed: Bool
    var seconds: Double { spans.reduce(0) { $0 + $1.duration } }
}

struct FocusRun: Codable {
    var phase = FocusPhase.work
    var round = 1
    var upcomingRound: Int?
    var planned = 1500
    var remaining: Double = 1500
    var began: Date?
    var deadline: Date?
    var spans: [DateInterval] = []
    var task = FocusTask.general
    var hasStarted: Bool { began != nil || remaining < Double(planned) }
}

@MainActor final class FocusStore: ObservableObject {
    @Published var settings = FocusSettings() {
        didSet {
            guard !restoring else { return }
            if !run.hasStarted {
                if settings.mode != oldValue.mode {
                    run.phase = .work; run.round = 1; run.upcomingRound = nil
                } else if settings.mode == .classic && settings.cycle != oldValue.cycle {
                    run = FocusRun(planned: settings.work * 60, remaining: Double(settings.work * 60), task: run.task)
                }
                run.planned = run.phase == .work && settings.work == oldValue.work
                    ? run.planned : settings.duration(run.phase)
                run.remaining = Double(run.planned)
            }
            persist()
        }
    }
    @Published private(set) var run = FocusRun()
    @Published private(set) var records: [FocusRecord] = []
    private let defaults: UserDefaults?
    private var restoring = true

    private struct Snapshot: Codable {
        let settings: FocusSettings
        let run: FocusRun
        let records: [FocusRecord]
    }

    init(defaults: UserDefaults?, now: Date = .now) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: "focus.snapshot"),
           let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            settings = snapshot.settings
            run = snapshot.run
            records = snapshot.records
        }
        restoring = false
        // A deadline reached while closed completes exactly one phase.
        completeIfNeeded(at: now, allowAutomatic: false)
    }

    private func persist() {
        guard let defaults,
              let data = try? JSONEncoder().encode(Snapshot(settings: settings, run: run, records: records))
        else { return }
        defaults.set(data, forKey: "focus.snapshot")
    }

    func seconds(at date: Date) -> Int {
        let value = run.deadline.map { $0.timeIntervalSince(date) } ?? run.remaining
        return max(0, Int(ceil(min(run.remaining, value))))
    }

    func timerText(at date: Date) -> String {
        let seconds = seconds(at: date)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    func setMinutes(_ value: Int) {
        guard !run.hasStarted else { return }
        run.planned = min(60, max(1, value)) * 60
        run.remaining = Double(run.planned)
        persist()
    }

    func selectTask(_ task: FocusTask) {
        guard !run.hasStarted, run.phase == .work else { return }
        run.task = task
        persist()
    }

    func toggle(at date: Date = .now) {
        if let deadline = run.deadline {
            if date >= deadline { completeIfNeeded(at: date); return }
            stopSegment(at: date)
        } else {
            start(at: date)
        }
        persist()
    }

    private func start(at date: Date) {
        run.began = date
        run.deadline = date.addingTimeInterval(run.remaining)
    }

    private func stopSegment(at date: Date) {
        if let began = run.began, let deadline = run.deadline {
            let ended = min(deadline, max(began, date))
            if ended > began, run.phase == .work { run.spans.append(DateInterval(start: began, end: ended)) }
            run.remaining = max(0, deadline.timeIntervalSince(ended))
        }
        run.began = nil
        run.deadline = nil
    }

    func completeIfNeeded(at date: Date, allowAutomatic: Bool = true) {
        guard let deadline = run.deadline, deadline <= date else { return }
        advance(at: deadline, completed: true, autoStart: allowAutomatic, automaticTime: date)
        if allowAutomatic && settings.sound { NSSound.beep() }
    }

    func skip(at date: Date = .now) {
        guard run.hasStarted || run.phase != .work else { return }
        if let deadline = run.deadline, deadline <= date { completeIfNeeded(at: date); return }
        advance(at: date, completed: false, autoStart: false, automaticTime: date)
    }

    func reset(at date: Date = .now) {
        if let deadline = run.deadline, deadline <= date {
            completeIfNeeded(at: date)
            return
        }
        stopSegment(at: date)
        record(at: date, completed: false)
        prepare(run.phase, round: run.round, upcomingRound: run.upcomingRound)
        persist()
    }

    private func record(at date: Date, completed: Bool) {
        guard run.phase == .work, !run.spans.isEmpty else { return }
        records.append(FocusRecord(task: run.task, spans: run.spans, ended: date, completed: completed))
    }

    private func prepare(_ phase: FocusPhase, round: Int, upcomingRound: Int? = nil) {
        let length = settings.duration(phase)
        run = FocusRun(phase: phase, round: round, upcomingRound: upcomingRound, planned: length, remaining: Double(length), task: run.task)
    }

    private func advance(at date: Date, completed: Bool, autoStart: Bool, automaticTime: Date) {
        stopSegment(at: date)
        record(at: date, completed: completed)
        switch run.phase {
        case .work:
            if settings.mode == .single {
                prepare(.work, round: 1)
                persist()
                return
            }
            let longBreak = completed && settings.mode == .classic && run.round >= settings.cycle
            let next = longBreak ? 1 : run.round + (completed ? 1 : 0)
            prepare(longBreak ? .longBreak : .shortBreak, round: run.round, upcomingRound: next)
        case .shortBreak, .longBreak:
            prepare(.work, round: run.upcomingRound ?? (run.phase == .longBreak ? 1 : run.round))
        }
        if settings.automatic && autoStart { start(at: automaticTime) }
        persist()
    }

    func activeSpans(at date: Date) -> [DateInterval] {
        guard run.phase == .work else { return [] }
        guard let began = run.began, let deadline = run.deadline, date > began else { return run.spans }
        return run.spans + [DateInterval(start: began, end: min(date, deadline))]
    }

    func previewRecords(now: Date) {
        records = (0..<12).map { index in
            let end = now.addingTimeInterval(-Double(index * 28_500 + 3200))
            let span = DateInterval(start: end.addingTimeInterval(-Double((index % 4 + 1) * 330)), end: end)
            return FocusRecord(task: index % 3 == 0 ? .general : FocusTask(id: "preview", title: "整理项目"),
                               spans: [span], ended: end, completed: index % 4 != 0)
        }
    }
}

enum FocusCSV {
    static func encode(_ records: [FocusRecord]) -> Data {
        let iso = ISO8601DateFormatter()
        func field(_ text: String) -> String {
            let initial = text.drop(while: { $0 == " " }).first ?? " "
            let safe = "=+-@\t\r\n".contains(initial) ? "'" + text : text
            return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var rows = ["任务,开始时间,结束时间,专注秒数,是否完成"]
        for record in records.sorted(by: { $0.ended < $1.ended }) {
            guard let first = record.spans.first else { continue }
            rows.append([field(record.task.title), iso.string(from: first.start), iso.string(from: record.ended),
                         String(Int(record.seconds.rounded())), record.completed ? "是" : "否"].joined(separator: ","))
        }
        return Data(("\u{FEFF}" + rows.joined(separator: "\r\n") + "\r\n").utf8)
    }
}

enum FocusPeriod: String, CaseIterable {
    case week = "周", month = "月", year = "年"
    var component: Calendar.Component {
        switch self {
        case .week: return .weekOfYear
        case .month: return .month
        case .year: return .year
        }
    }
}

struct FocusReport {
    let calendar: Calendar
    let startHour: Int
    let records: [FocusRecord]

    init(records: [FocusRecord], startHour: Int, calendar: Calendar = .current) {
        self.records = records
        self.startHour = min(23, max(0, startHour))
        var calendar = calendar
        calendar.firstWeekday = 1
        self.calendar = calendar
    }

    func day(_ time: Date) -> Date {
        let midnight = calendar.startOfDay(for: time)
        if time >= dayStart(midnight) { return midnight }
        return calendar.date(byAdding: .day, value: -1, to: midnight) ?? midnight
    }

    func dayStart(_ day: Date) -> Date {
        calendar.date(bySettingHour: startHour, minute: 0, second: 0, of: day) ?? day
    }

    func interval(_ period: FocusPeriod, offset: Int, now: Date) -> DateInterval {
        let anchor = calendar.date(byAdding: period.component, value: offset, to: day(now)) ?? day(now)
        return calendar.dateInterval(of: period.component, for: anchor) ?? DateInterval(start: anchor, duration: 1)
    }

    func days(_ interval: DateInterval) -> [Date] {
        var dates: [Date] = []
        var day = calendar.startOfDay(for: interval.start)
        while day < interval.end {
            dates.append(day)
            guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else { break }
            day = next
        }
        return dates
    }

    func actual(_ interval: DateInterval) -> DateInterval {
        DateInterval(start: dayStart(interval.start), end: dayStart(interval.end))
    }

    func dayInterval(_ day: Date) -> DateInterval {
        let next = calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86400)
        return DateInterval(start: day, end: next)
    }

    func seconds(_ interval: DateInterval, record: FocusRecord) -> Double {
        record.spans.reduce(0) { $0 + max(0, min($1.end, interval.end).timeIntervalSince(max($1.start, interval.start))) }
    }

    func seconds(_ interval: DateInterval) -> Double {
        records.reduce(0) { $0 + seconds(interval, record: $1) }
    }

    func dayTotals(_ dates: [Date]) -> [Date: Double] {
        var totals: [Date: Double] = [:]
        let targets = Set(dates)
        for record in records {
            for span in record.spans {
                var key = day(span.start)
                while dayStart(key) < span.end {
                    let interval = dayInterval(key)
                    if targets.contains(key) {
                        let range = actual(interval)
                        totals[key, default: 0] += max(0, min(span.end, range.end).timeIntervalSince(max(span.start, range.start)))
                    }
                    key = interval.end
                }
            }
        }
        return totals
    }

    func ended(in interval: DateInterval) -> [FocusRecord] {
        records.filter { $0.ended >= interval.start && $0.ended < interval.end }
    }

    func activity(in interval: DateInterval) -> [FocusRecord] {
        records.filter { seconds(interval, record: $0) > 0 }.sorted { $0.ended > $1.ended }
    }

    func streaks(at date: Date) -> (current: Int, best: Int) {
        guard let earliest = records.flatMap(\.spans).map(\.start).min() else { return (0, 0) }
        let today = day(date), start = day(earliest)
        let dates = days(DateInterval(start: start, end: max(start, dayInterval(today).end)))
        let totals = dayTotals(dates)
        var rolling = 0, best = 0, yesterday = 0
        for date in dates {
            if (totals[date] ?? 0) > 0 { rolling += 1 } else { rolling = 0 }
            best = max(best, rolling)
            if date < today { yesterday = rolling }
        }
        return ((totals[today] ?? 0) > 0 ? rolling : yesterday, best)
    }

    func timeGrid(_ interval: DateInterval) -> [[Double]] {
        let range = actual(interval)
        var columns = Array(repeating: Array(repeating: 0.0, count: 7), count: 4)
        for record in activity(in: range) {
            for span in record.spans {
                var start = max(span.start, range.start)
                let end = min(span.end, range.end)
                while start < end {
                    let hour = calendar.component(.hour, from: start)
                    let weekday = calendar.component(.weekday, from: day(start)) - 1
                    let row = hour < 6 ? 3 : hour < 12 ? 0 : hour < 18 ? 1 : 2
                    let boundary = calendar.dateInterval(of: .hour, for: start)?.end ?? start.addingTimeInterval(3600)
                    let stop = min(end, boundary)
                    columns[row][weekday] += stop.timeIntervalSince(start)
                    start = stop
                }
            }
        }
        return columns
    }
}
