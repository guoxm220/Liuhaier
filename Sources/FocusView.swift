import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class FocusViewState: ObservableObject {
    @Published var period = FocusPeriod.week
    @Published var offset = 0
    @Published var selection: Date?
    @Published var exportMessage = ""
}

struct FocusRing: View {
    @ObservedObject var focus: FocusStore
    let now: Date
    var accent = Color.orange

    var body: some View {
        let remaining = Double(focus.seconds(at: now)) / Double(max(1, focus.run.planned))
        ZStack {
            Circle().stroke(accent.opacity(0.17), lineWidth: 7)
            Circle().trim(from: 0, to: min(1, remaining) * 0.94)
                .stroke(accent.opacity(focus.run.deadline == nil ? 0.53 : 1),
                        style: StrokeStyle(lineWidth: 7, lineCap: .round))
                .rotationEffect(.degrees(-79))
            Button { focus.toggle() } label: {
                Text(focus.timerText(at: now)).foregroundStyle(.white).monospacedDigit()
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .frame(width: 56, height: 53)
                    .contentShape(Circle())
            }.accessibilityLabel(focus.run.deadline == nil ? "开始\(focus.run.phase.rawValue)" : "暂停\(focus.run.phase.rawValue)")

            VStack {
                HStack {
                    control("arrow.counterclockwise", label: "重置本轮") { focus.reset() }
                    Spacer()
                }
                Spacer()
                HStack {
                    control(focus.run.deadline == nil ? "play.fill" : "pause.fill", label: "开始或暂停") { focus.toggle() }
                    Spacer()
                    control("forward.end.fill", label: "跳过本轮") { focus.skip() }
                        .disabled(!focus.run.hasStarted && focus.run.phase == .work)
                }
            }.frame(width: 77, height: 77)
        }.frame(width: 69, height: 69).padding(.horizontal, 4)
    }

    private func control(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 8, weight: .bold))
                .foregroundStyle(.white).frame(width: 18, height: 18)
                .background(Color(white: 0.24), in: Circle())
        }.buttonStyle(.plain).accessibilityLabel(label).help(label)
    }
}

struct FocusDashboard: View {
    @ObservedObject var model: IslandModel
    @ObservedObject var focus: FocusStore
    @ObservedObject var reminders: ReminderLink
    @ObservedObject var state: FocusViewState
    @StateObject private var timerState = TimerViewState()

    private var report: FocusReport { FocusReport(records: focus.records, startHour: focus.settings.startHour) }
    private var interval: DateInterval { report.interval(state.period, offset: state.offset, now: model.now) }
    private var today: Date { report.day(model.now) }
    private var tasks: [FocusTask] {
        let active = model.useReminders
            ? reminders.items.filter { !$0.completed }.map(\.focusTask)
            : model.todos.filter { !$0.done }.map { FocusTask(id: "local:\($0.id)", title: $0.title) }
        let options = [FocusTask.general] + active
        return options.contains(where: { $0.id == focus.run.task.id }) ? options : options + [focus.run.task]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                islandPreview
                timer
                statistics
                distribution
                history
            }
            .padding(22)
            .frame(maxWidth: 1050)
            .frame(maxWidth: .infinity)
        }
        .frame(minWidth: 710, minHeight: 540)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { if model.useReminders { reminders.refresh() } }
    }

    private var islandPreview: some View {
        HStack {
            Label("灵动岛预览", systemImage: "rectangle.topthird.inset.filled")
                .font(.caption.weight(.medium)).foregroundStyle(.white.opacity(0.72))
            Spacer()
            Text(focus.run.phase.rawValue).font(.caption).foregroundStyle(.white.opacity(0.72))
        }
        // IslandShape curves inward by 22 pt before the content margin.
        .padding(.horizontal, 42).frame(height: 104)
        .overlay {
            FocusRing(focus: focus, now: model.now, accent: IslandPalette.tint(1, 0.64, 0.28, saturation: model.saturation))
        }
        .background(IslandShape().fill(.black))
    }

    private var timer: some View {
        let run = focus.run
        let active = run.deadline != nil
        let todayRange = report.actual(report.dayInterval(today))
        let live = focus.activeSpans(at: model.now).reduce(0.0) {
            $0 + max(0, min($1.end, todayRange.end).timeIntervalSince(max($1.start, todayRange.start)))
        }
        let todaySeconds = report.seconds(todayRange) + live
        let total = focus.settings.mode == .single ? 1 : focus.settings.mode == .light ? nil : focus.settings.cycle
        return VStack(alignment: .leading, spacing: 13) {
            HStack {
                Circle().fill(active ? Color.blue : Color.secondary).frame(width: 7, height: 7)
                Text(active ? run.phase.rawValue + "中" : run.hasStarted ? "已暂停" : "待开始")
                if !active && !run.hasStarted && run.phase != .work {
                    Text(run.phase.rawValue).foregroundStyle(.secondary)
                }
                if let total {
                    HStack(spacing: 3) {
                        ForEach(1...total, id: \.self) { round in
                            Capsule().fill(round <= run.round ? Color.blue : Color.secondary.opacity(0.23))
                                .frame(width: 15, height: 4)
                        }
                    }
                }
                Text(total.map { "第 \(min(run.round, $0)) / \($0) 轮" } ?? "第 \(run.round) 轮")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("今日 \(Int(todaySeconds / 60)) 分钟" +
                     (focus.settings.goal > 0 ? " / \(focus.settings.goal) 分钟" : ""))
                    .foregroundStyle(.secondary)
                Button {
                    NSApp.keyWindow?.performZoom(nil)
                } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .buttonStyle(.plain).help("调整专注窗口大小").accessibilityLabel("调整窗口大小")
                Menu {
                    Button("重置本轮") { focus.reset() }
                    Button("跳过本轮") { focus.skip() }
                        .disabled(!run.hasStarted && run.phase == .work)
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton)
                    .fixedSize().accessibilityLabel("计时操作")
            }
            Picker("专注任务", selection: Binding(
                get: { focus.run.task.id },
                set: { id in if let task = tasks.first(where: { $0.id == id }) { focus.selectTask(task) } }
            )) {
                ForEach(tasks) { task in Text(task.title).tag(task.id) }
            }.labelsHidden().fixedSize().disabled(run.hasStarted || run.phase != .work)
            HStack(alignment: .center) {
                Text(focus.timerText(at: model.now)).font(.system(size: 89, weight: .semibold, design: .rounded))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.48)
                Spacer()
                Button { focus.skip() } label: { Image(systemName: "forward.end.fill").padding(3) }
                    .help("跳过本轮").disabled(!run.hasStarted && run.phase == .work)
                Button { focus.toggle() } label: {
                    Label(active ? "暂停" : run.hasStarted ? "继续" : "开始" + run.phase.rawValue,
                          systemImage: active ? "pause.fill" : "play.fill")
                }.buttonStyle(.borderedProminent).controlSize(.large)
            }
            Text(nextPhaseText).foregroundStyle(.secondary)
            VStack(spacing: 4) {
                ZStack {
                    Canvas { context, size in
                        for i in 0...60 {
                            let x = size.width * Double(i) / 60
                            let path = Path { p in
                                p.move(to: CGPoint(x: x, y: 0))
                                p.addLine(to: CGPoint(x: x, y: i % 5 == 0 ? 16 : 8))
                            }
                            context.stroke(path, with: .color((i <= run.planned / 60 ? Color.blue : Color.secondary).opacity(0.6)), lineWidth: 1)
                        }
                    }.frame(height: 16).allowsHitTesting(false)
                    Slider(value: Binding(get: { Double(run.planned / 60) },
                                          set: { focus.setMinutes(Int($0.rounded())) }), in: 1...60, step: 1)
                        .accessibilityLabel("本轮时长").disabled(run.hasStarted)
                }
                HStack {
                    ForEach([1, 15, 30, 45, 60], id: \.self) { tick in
                        Text("\(tick)").frame(maxWidth: .infinity, alignment: tick == 1 ? .leading : tick == 60 ? .trailing : .center)
                    }
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }.padding(19).background(card, in: RoundedRectangle(cornerRadius: 16))
    }

    private var nextPhaseText: String {
        if focus.run.phase != .work { return "休息结束后开始下一轮专注" }
        if focus.settings.mode == .single { return "单轮结束后停止计时" }
        let long = focus.settings.mode == .classic && focus.run.round >= focus.settings.cycle
        let minutes = long ? focus.settings.longBreak : focus.settings.shortBreak
        return (focus.run.hasStarted ? "" : "拖动刻度调整本轮时长 · ") + "之后休息 \(minutes) 分钟"
    }

    private var statistics: some View {
        let range = interval
        let actual = report.actual(range)
        let previous = report.interval(state.period, offset: state.offset - 1, now: model.now)
        let total = report.seconds(actual)
        let days = report.days(range)
        let totals = report.dayTotals(days)
        let activeDays = totals.values.filter { $0 > 0 }.count
        let finished = report.ended(in: actual)
        let completed = finished.filter(\.completed).count
        let previousTotal = report.seconds(report.actual(previous))
        let streak = report.streaks(at: min(model.now, actual.end.addingTimeInterval(-1)))
        let elapsedDays = days.filter { $0 <= today }.count
        let selected = state.selection.flatMap { range.contains($0) && $0 < range.end ? $0 : nil }
            ?? min(today, days.last ?? today)
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("专注统计", systemImage: "waveform").font(.headline)
                Spacer()
                Button("导出记录", systemImage: "square.and.arrow.up", action: export)
                    .disabled(focus.records.isEmpty)
            }
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Picker("统计范围", selection: $state.period) {
                        ForEach(FocusPeriod.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 165)
                        .onChange(of: state.period) { _, _ in state.offset = 0; state.selection = nil }
                    Spacer()
                    Button { state.offset -= 1; state.selection = nil } label: { Image(systemName: "chevron.left") }.accessibilityLabel("上一周期")
                    Text(range.start.formatted(.dateTime.month().day()) + " 至 " + (days.last ?? range.start).formatted(.dateTime.month().day()))
                        .font(.callout.monospacedDigit())
                    Button { state.offset += 1; state.selection = nil } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel("下一周期").disabled(state.offset == 0)
                }
                HStack(spacing: 12) {
                    metric("总专注", "\(Int(total / 60)) 分钟", previousTotal > 0 ? "上周期 \(Int(previousTotal / 60)) 分钟" : "上周期没有记录")
                    metric("完成轮数", "\(completed) 轮", "完成率 \(finished.isEmpty ? 0 : completed * 100 / finished.count)%")
                    metric("日均", "\(Int(total / 60 / Double(max(1, elapsedDays)))) 分钟", "\(activeDays) 天有专注")
                    metric("连续", "\(streak.current) 天", "最佳 \(streak.best) 天")
                }
                FocusChart(report: report, period: state.period, current: range, previous: previous, today: today,
                           selected: selected, select: { state.selection = $0 })
                if state.period == .year, let month = report.calendar.dateInterval(of: .month, for: selected) {
                    recordDetails(month, title: selected.formatted(.dateTime.year().month()))
                } else {
                    dayDetails(selected)
                }
            }.padding(16).background(card, in: RoundedRectangle(cornerRadius: 16))
            if !state.exportMessage.isEmpty { Text(state.exportMessage).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private var distribution: some View {
        let range = report.actual(interval)
        let activity = report.activity(in: range)
        let groups = Dictionary(grouping: activity, by: { $0.task.id }).values.map { rows in
            (name: rows.first?.task.title ?? "专注工作", value: rows.reduce(0.0) { $0 + report.seconds(range, record: $1) })
        }.sorted { $0.value > $1.value }
        let grid = report.timeGrid(interval)
        let peak = max(1, grid.flatMap { $0 }.max() ?? 0)
        return VStack(alignment: .leading, spacing: 9) {
            Label("专注分布", systemImage: "chart.pie").font(.headline)
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("按任务").font(.subheadline.weight(.semibold))
                    if groups.isEmpty { Text("这段时间没有记录").foregroundStyle(.secondary) }
                    ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                        HStack {
                            Text(group.name).lineLimit(1)
                            Spacer()
                            Text("\(Int(group.value / 60)) 分钟").monospacedDigit()
                        }
                        ProgressView(value: group.value, total: max(1, groups.first?.value ?? 1))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("按时段").font(.subheadline.weight(.semibold))
                    HStack(spacing: 4) {
                        Color.clear.frame(width: 30, height: 12)
                        ForEach(Array("日一二三四五六").indices, id: \.self) { i in
                            Text(String(Array("日一二三四五六")[i])).frame(maxWidth: .infinity)
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                    ForEach(grid.indices, id: \.self) { row in
                        HStack(spacing: 4) {
                            Text(["上午", "下午", "晚上", "深夜"][row]).font(.caption).frame(width: 30)
                            ForEach(0..<7, id: \.self) { column in
                                let value = grid[row][column]
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(heat(value, peak: peak))
                                    .frame(height: 22).help("\(Int(value / 60)) 分钟")
                            }
                        }
                    }
                }.frame(maxWidth: .infinity)
            }.padding(16).background(card, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private var history: some View {
        let earliest = report.calendar.date(byAdding: .year, value: -1, to: report.dayInterval(today).end) ?? today
        let start = report.calendar.dateInterval(of: .weekOfYear, for: earliest)?.start ?? earliest
        let dates = report.days(DateInterval(start: start, end: report.dayInterval(today).end))
        let totals = report.dayTotals(dates)
        let range = report.actual(DateInterval(start: earliest, end: report.dayInterval(today).end))
        let total = report.seconds(range)
        let rounds = report.ended(in: range).filter(\.completed).count
        let peak = max(1, totals.values.max() ?? 0)
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("专注日历", systemImage: "calendar").font(.headline)
                Spacer()
                Text("近一年 \(Int(total / 60)) 分钟 · \(rounds) 轮").foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 10) {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 2) {
                        VStack(spacing: 2) {
                            Color.clear.frame(height: 13)
                            ForEach(0..<7, id: \.self) { index in
                                Text([0: "日", 2: "二", 4: "四"][index] ?? "").frame(height: 9)
                            }
                        }.font(.system(size: 8)).frame(width: 12)
                        ForEach(Array(stride(from: 0, to: dates.count, by: 7)), id: \.self) { index in
                            let date = dates[index]
                            let month = report.calendar.component(.month, from: date)
                            let label = index == 0 || report.calendar.component(.month, from: dates[index - 7]) != month
                            VStack(alignment: .leading, spacing: 2) {
                                Color.clear.frame(height: 13)
                                    .overlay(alignment: .leading) {
                                        if label {
                                            Text("\(month)月").font(.system(size: 8)).foregroundStyle(.secondary)
                                                .fixedSize()
                                        }
                                    }
                                ForEach(Array(dates[index..<min(index + 7, dates.count)]), id: \.self) { day in
                                    let value = totals[day] ?? 0
                                    if day >= earliest {
                                        Button { timerState.heatSelection = day } label: {
                                            RoundedRectangle(cornerRadius: 2).fill(heat(value, peak: peak))
                                                .overlay { if timerState.heatSelection == day { RoundedRectangle(cornerRadius: 2).strokeBorder(.primary, lineWidth: 1) } }
                                                .frame(width: 9, height: 9)
                                        }.buttonStyle(.plain)
                                            .accessibilityLabel("\(day.formatted(date: .abbreviated, time: .omitted))，\(Int(value / 60))分钟")
                                            .help("\(day.formatted(date: .abbreviated, time: .omitted)) · \(Int(value / 60)) 分钟")
                                    } else { Color.clear.frame(width: 9, height: 9) }
                                }
                            }.frame(width: 9)
                        }
                    }
                }
                if let selected = timerState.heatSelection { dayDetails(selected) }
                else { Text("点一天查看当天记录").foregroundStyle(.secondary).font(.caption) }
                HStack(spacing: 4) {
                    Spacer()
                    Text("少")
                    ForEach(0...4, id: \.self) { RoundedRectangle(cornerRadius: 2).fill(heat(Double($0), peak: 4)).frame(width: 10, height: 10) }
                    Text("多")
                }.font(.caption).foregroundStyle(.secondary)
            }.padding(16).background(card, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func dayDetails(_ day: Date) -> some View {
        recordDetails(report.dayInterval(day), title: day.formatted(.dateTime.month().day().weekday()))
    }

    private func recordDetails(_ interval: DateInterval, title: String) -> some View {
        let range = report.actual(interval)
        let records = report.activity(in: range)
        return VStack(alignment: .leading, spacing: 5) {
            Divider()
            HStack {
                Text(title).font(.subheadline.weight(.semibold))
                Text(records.isEmpty ? "没有记录" : "\(Int(report.seconds(range) / 60)) 分钟").foregroundStyle(.secondary)
            }
            ForEach(records.prefix(15)) { record in
                HStack {
                    Text(record.task.title)
                    Spacer()
                    Text("\(Int(report.seconds(range, record: record) / 60)) 分钟 · " + (record.completed ? "已完成" : "提前结束"))
                        .foregroundStyle(.secondary)
                }.font(.caption)
            }
            if records.count > 15 {
                Text("还有 \(records.count - 15) 条，完整记录可导出。").font(.caption).foregroundStyle(.secondary)
            }
        }.font(.callout)
    }

    private var card: some ShapeStyle { Color.primary.opacity(0.055) }

    private func heat(_ value: Double, peak: Double) -> Color {
        value > 0 ? .blue.opacity(0.23 + min(1, value / peak) * 0.73) : .secondary.opacity(0.12)
    }

    private func metric(_ name: String, _ value: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).foregroundStyle(.secondary).font(.callout)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func export() {
        let save = NSSavePanel()
        save.allowedContentTypes = [.commaSeparatedText]
        save.nameFieldStringValue = "刘海儿专注记录.csv"
        let data = FocusCSV.encode(focus.records)
        let count = focus.records.count
        save.begin { response in
            guard response == .OK, let url = save.url else { return }
            do { try data.write(to: url, options: .atomic); state.exportMessage = "已导出 \(count) 条记录" }
            catch { state.exportMessage = "导出失败：\(error.localizedDescription)" }
        }
    }
}

final class TimerViewState: ObservableObject {
    @Published var heatSelection: Date?
}

private struct FocusChart: View {
    let report: FocusReport
    let period: FocusPeriod
    let current: DateInterval
    let previous: DateInterval
    let today: Date
    let selected: Date
    let select: (Date) -> Void

    var body: some View {
        let days = report.days(current)
        let earlier = report.days(previous)
        let values = report.dayTotals(days + earlier)
        let groups = group(days)
        let baseline = group(earlier)
        let peak = max(1800, (groups + baseline).map { members in members.reduce(0) { $0 + (values[$1] ?? 0) } }.max() ?? 0)
        return VStack(alignment: .leading, spacing: 6) {
            Label("上周期同期", systemImage: "square.fill").font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .trailing) {
                    Text("\(peak / 3600, format: .number.precision(.fractionLength(0...1)))h")
                    Spacer()
                    Text("0")
                }.font(.caption2).foregroundStyle(.secondary).frame(height: 120).padding(.bottom, 14)
                HStack(alignment: .bottom, spacing: period == .month ? 2 : 6) {
                ForEach(groups.indices, id: \.self) { index in
                    let group = groups[index]
                    let amount = group.reduce(0) { $0 + (values[$1] ?? 0) }
                    let other = index < baseline.count ? baseline[index].reduce(0) { $0 + (values[$1] ?? 0) } : 0
                    let chosen = group.contains(selected)
                    let date = group.first ?? today
                    Button { select(date) } label: {
                        VStack(spacing: 4) {
                            HStack(alignment: .bottom, spacing: 2) {
                                Capsule().fill(.secondary.opacity(0.33)).frame(height: max(1, 118 * other / peak))
                                Capsule().fill(date > today ? Color.clear : .blue.opacity(chosen ? 1 : 0.65))
                                    .frame(height: max(1, 118 * amount / peak))
                            }.frame(height: 120, alignment: .bottom)
                            Text(caption(index, date: date)).lineLimit(1).font(.system(size: 8))
                                .frame(height: 12).foregroundStyle(chosen ? .primary : .secondary)
                        }.frame(maxWidth: .infinity)
                    }.buttonStyle(.plain).accessibilityLabel(date.formatted(date: .abbreviated, time: .omitted))
                        .help("\(date.formatted(date: .abbreviated, time: .omitted)) · \(Int(amount / 60)) 分钟 · 上周期 \(Int(other / 60)) 分钟")
                }
                }
            }
        }
    }

    private func group(_ days: [Date]) -> [[Date]] {
        if period != .year { return days.map { [$0] } }
        let months = Dictionary(grouping: days) { report.calendar.component(.month, from: $0) }
        return (1...12).map { months[$0] ?? [] }
    }

    private func caption(_ index: Int, date: Date) -> String {
        switch period {
        case .week: return String(Array("日一二三四五六")[index % 7])
        case .month: return index == 0 || (index + 1) % 5 == 0 ? "\(index + 1)" : ""
        case .year: return "\(index + 1)月"
        }
    }
}

struct FocusPreferences: View {
    @ObservedObject var focus: FocusStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(spacing: 0) {
                row("流程模式") {
                    Picker("流程模式", selection: $focus.settings.mode) {
                        ForEach(FocusMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 258)
                }
                Divider()
                row("切换方式") {
                    Picker("切换方式", selection: $focus.settings.automatic) {
                        Text("手动开始").tag(false)
                        Text("自动开始").tag(true)
                    }.labelsHidden().disabled(focus.settings.mode == .single)
                }
                Divider()
                minutes("默认专注时长", bind: $focus.settings.work, choices: [5, 10, 15, 20, 25, 30, 40, 45, 50, 60])
                Divider()
                minutes("短休息", bind: $focus.settings.shortBreak, choices: [1, 3, 5, 10, 15]).disabled(focus.settings.mode == .single)
                Divider()
                minutes("长休息", bind: $focus.settings.longBreak, choices: [5, 10, 15, 20, 25, 30]).disabled(focus.settings.mode != .classic)
                Divider()
                row("长休息间隔") {
                    Picker("长休息间隔", selection: $focus.settings.cycle) {
                        ForEach(2...8, id: \.self) { Text("每 \($0) 轮").tag($0) }
                    }.labelsHidden().disabled(focus.settings.mode != .classic)
                }
                Divider()
                minutes("每日目标", bind: $focus.settings.goal, choices: [0, 25, 50, 60, 90, 120, 180, 240])
                Divider()
                row("每天从几点开始", detail: "分界时间之前的专注计入前一天。") {
                    Picker("每天从几点开始", selection: $focus.settings.startHour) {
                        ForEach(0...23, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) }
                    }.labelsHidden()
                }
                Divider()
                row("结束提示音") {
                    Toggle("结束提示音", isOn: $focus.settings.sound).labelsHidden().toggleStyle(.switch)
                }
            }.padding(.horizontal, 13)
                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 13))
        }
    }

    private func row<Control: View>(_ label: String, detail: String? = nil,
                                    @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.callout.weight(.medium))
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            control()
        }.padding(.vertical, 7)
    }

    private func minutes(_ label: String, bind: Binding<Int>, choices: [Int]) -> some View {
        row(label) {
            Picker(label, selection: bind) {
                ForEach(choices, id: \.self) { Text($0 == 0 ? "不设目标" : "\($0) 分钟").tag($0) }
            }.labelsHidden()
        }
    }
}
