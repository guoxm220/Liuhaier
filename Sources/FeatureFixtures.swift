import Foundation

@MainActor func checkFocusAndDisplayFixtures() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let focus = FocusStore(defaults: nil)
    focus.settings.sound = false
    focus.settings.work = 1
    focus.settings.shortBreak = 1
    focus.settings.longBreak = 2
    focus.settings.cycle = 2
    let task = FocusTask(id: "local:fixture", title: "Fixture")
    focus.selectTask(task)
    focus.toggle(at: start)
    focus.toggle(at: start.addingTimeInterval(15))
    let continued = start.addingTimeInterval(100)
    precondition(focus.seconds(at: continued) == 45, "paused time must not be counted")
    focus.toggle(at: continued)
    focus.completeIfNeeded(at: start.addingTimeInterval(145))
    precondition(focus.run.phase == .shortBreak && focus.run.round == 1 && focus.run.deadline == nil)
    precondition(focus.records.count == 1 && focus.records[0].seconds == 60)
    precondition(focus.records[0].spans.count == 2 && focus.records[0].task == task && focus.records[0].completed)
    focus.skip(at: start.addingTimeInterval(150))
    precondition(focus.run.phase == .work && focus.run.round == 2)
    focus.settings.automatic = true
    focus.toggle(at: start.addingTimeInterval(160))
    focus.completeIfNeeded(at: start.addingTimeInterval(220))
    precondition(focus.run.phase == .longBreak && focus.run.deadline == start.addingTimeInterval(340))
    focus.completeIfNeeded(at: start.addingTimeInterval(340))
    precondition(focus.run.phase == .work && focus.run.round == 1)
    focus.reset(at: start.addingTimeInterval(355))
    precondition(focus.records.count == 3 && !focus.records[2].completed && focus.records[2].seconds == 15)

    let light = FocusStore(defaults: nil)
    light.settings.sound = false
    light.settings.mode = .light
    light.settings.cycle = 2
    light.setMinutes(1)
    for round in 1...3 {
        let begin = start.addingTimeInterval(Double((round - 1) * 100))
        light.setMinutes(1)
        light.toggle(at: begin)
        light.completeIfNeeded(at: begin.addingTimeInterval(60))
        precondition(light.run.phase == .shortBreak && light.run.round == round)
        light.skip(at: begin.addingTimeInterval(61))
    }

    let suite = "local.simon.liuhaier.fixture." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let original = FocusStore(defaults: defaults, now: start)
    original.settings.sound = false
    original.settings.mode = .single
    original.settings.automatic = true
    original.setMinutes(1)
    original.selectTask(task)
    original.toggle(at: start)
    let firstLaunch = FocusStore(defaults: defaults, now: start.addingTimeInterval(15))
    precondition(firstLaunch.seconds(at: start.addingTimeInterval(15)) == 45 && firstLaunch.records.isEmpty)
    let secondLaunch = FocusStore(defaults: defaults, now: start.addingTimeInterval(85))
    precondition(secondLaunch.records.count == 1 && secondLaunch.records[0].seconds == 60)
    precondition(secondLaunch.run.phase == .work && secondLaunch.run.deadline == nil && secondLaunch.run.task == task)
    let thirdLaunch = FocusStore(defaults: defaults, now: start.addingTimeInterval(90))
    precondition(thirdLaunch.records.count == 1, "reopening cannot duplicate finished records")

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
    let boundary = calendar.date(from: DateComponents(year: 2026, month: 11, day: 26, hour: 4))!
    let span = DateInterval(start: boundary.addingTimeInterval(-600), end: boundary.addingTimeInterval(1200))
    let report = FocusReport(records: [FocusRecord(task: task, spans: [span], ended: span.end, completed: true)],
                             startHour: 4, calendar: calendar)
    let today = report.day(boundary)
    let yesterday = report.day(boundary.addingTimeInterval(-1))
    let totals = report.dayTotals([yesterday, today])
    precondition(totals[yesterday] == 600 && totals[today] == 1200, "custom day boundary must split intervals")
    precondition(report.streaks(at: span.end) == (2, 2))
    let period = report.interval(.week, offset: 0, now: span.end)
    let grid = report.timeGrid(period)
    precondition(grid[3].reduce(0, +) == 1800 && report.ended(in: report.actual(period)).count == 1)

    let id = UUID()
    let imported = ReminderTask(id: "system", title: "Imported", completed: false, due: nil, importedLocalID: id)
    precondition(imported.focusTask.id == "local:" + id.uuidString)
    let display = DisplayOptions(policy: .all, movable: true, hideIdle: true, hideFullscreen: false,
                                 style: .simulated, width: 50, height: 25, offsets: ["1": 60])
    precondition((try? JSONDecoder().decode(DisplayOptions.self, from: JSONEncoder().encode(display))) == display)
    let screens: [(id: UInt32, builtIn: Bool)] = [(1, true), (2, false)]
    precondition(DisplayGeometry.targetIDs(.builtIn, screens: screens, main: 2) == [1])
    precondition(DisplayGeometry.targetIDs(.main, screens: screens, main: 2) == [2])
    precondition(DisplayGeometry.targetIDs(.all, screens: screens, main: 2) == [1, 2])
    let desktop = CGRect(x: -1600, y: 120, width: 1600, height: 900)
    let base = DisplayGeometry.frame(screen: desktop, visibleHeight: 860, notchWidth: nil, notchHeight: 0,
                                     expanded: true, page: .home, displayID: 1, options: .init())
    let altered = DisplayGeometry.frame(screen: desktop, visibleHeight: 860, notchWidth: nil, notchHeight: 0,
                                        expanded: true, page: .home, displayID: 1, options: display)
    precondition(altered.midX == base.midX + 60 && altered.width == base.width + 50)
    precondition(altered.height == base.height + 25 && altered.maxY == desktop.maxY)
    precondition(DisplayGeometry.coversScreen(desktop, screen: desktop))
    precondition(!DisplayGeometry.coversScreen(desktop.insetBy(dx: 0, dy: 25), screen: desktop))
    let unsafe = FocusRecord(task: FocusTask(id: "fixture:formula", title: " =A1,\"text\""),
                             spans: [span], ended: span.end, completed: false)
    let csv = String(decoding: FocusCSV.encode([unsafe]), as: UTF8.self)
    precondition(csv.contains("\"' =A1,\"\"text\"\"\",") && csv.contains(",1800,否"))
    precondition(QuotaBackoff.delay(.rateLimited, failures: 1) == 300 && QuotaBackoff.delay(.rateLimited, failures: 4) == 1800)
    precondition(QuotaBackoff.delay(.rateLimited, failures: 9) == 1800 && QuotaBackoff.delay(.transient, failures: 1) == 60)
    precondition(QuotaBackoff.delay(.transient, failures: 3) == 240)
    func glmFailure(_ status: Int, _ retry: String? = nil, at now: Date = start) -> QuotaError {
        let headers = retry.map { ["Retry-After": $0] } ?? [:]
        return QuotaService.glmHTTPError(HTTPURLResponse(url: URL(string: "https://bigmodel.cn")!,
            statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, now: now)
    }
    precondition(glmFailure(401).failure == .auth && glmFailure(403).failure == .auth)
    precondition(glmFailure(408).failure == .transient && glmFailure(500).failure == .transient)
    precondition(glmFailure(404).failure == .invalid)
    let limited = glmFailure(429, "2400")
    precondition(limited.failure == .rateLimited && limited.retryAfter == 2400)
    precondition(QuotaBackoff.delay(.rateLimited, failures: 1, retryAfter: limited.retryAfter) == 2400)
    precondition(QuotaBackoff.delay(.rateLimited, failures: 1, retryAfter: 10) == 300)
    let retryDate = "Thu, 26 Nov 2026 07:00:00 GMT"
    let twoMinutesBefore = ISO8601DateFormatter().date(from: "2026-11-26T06:58:00Z")!
    precondition(glmFailure(429, retryDate, at: twoMinutesBefore).retryAfter == 120)
    precondition(glmFailure(429, retryDate, at: twoMinutesBefore.addingTimeInterval(200)).retryAfter == 0)
    precondition(glmFailure(429, "invalid").retryAfter == nil && glmFailure(429).retryAfter == nil)
    precondition((glmFailure(408) as Error).localizedDescription.contains("HTTP 408"))
    precondition(IslandMorph.curve(0, bouncing: true) == 0 && abs(IslandMorph.curve(1, bouncing: true) - 1) < 0.01)
    precondition(IslandMorph.curve(0.284, bouncing: true) > 1.14 && IslandMorph.curve(0.284, bouncing: false) < 1, "opening bounces, closing does not")
    var watch = ClickWatch()
    let island: (NSPoint) -> Bool = { abs($0.x) < 100 && $0.y > 900 }
    precondition(watch.release(pressed: true, pointer: NSPoint(x: 400, y: 300), inside: island) == nil)
    precondition(watch.release(pressed: false, pointer: NSPoint(x: 400, y: 300), inside: island) != nil, "outside click ends")
    precondition(watch.release(pressed: false, pointer: NSPoint(x: 400, y: 300), inside: island) == nil, "one click, one collapse")
    _ = watch.release(pressed: true, pointer: NSPoint(x: 20, y: 950), inside: island)
    precondition(watch.release(pressed: false, pointer: NSPoint(x: 20, y: 950), inside: island) == nil, "clicks on the island stay open")
    _ = watch.release(pressed: false, pointer: .zero, inside: island)
    _ = watch.release(pressed: true, pointer: NSPoint(x: 400, y: 300), inside: island)
    precondition(watch.release(pressed: true, pointer: NSPoint(x: 400, y: 300), inside: island) == nil, "holding is not a new click")
    precondition(watch.release(pressed: false, pointer: NSPoint(x: 400, y: 300), inside: island) != nil)
    print("Focus fixtures passed: pause/resume, three modes, auto/manual, restart reconciliation, streak and day boundary")
    print("Display preference round-trip and reminder import identity passed")
}
