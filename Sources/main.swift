import AppKit
import QuartzCore
import SwiftUI

struct Todo: Codable, Identifiable {
    var id = UUID()
    let title: String
    var done = false
}

enum IslandPage: String, CaseIterable {
    case home = "概览", tasks = "待办", usage = "额度"
    var icon: String {
        switch self {
        case .home: return "square.grid.2x2.fill"
        case .tasks: return "checklist"
        case .usage: return "gauge.with.dots.needle.50percent"
        }
    }
}

@MainActor final class IslandModel: ObservableObject {
    @Published var hover = true { didSet { defaults?.set(hover, forKey: "hover") } }
    @Published var page: IslandPage = .home
    @Published var leadingWidget = CompactWidget.brand {
        didSet { defaults?.set(leadingWidget.rawValue, forKey: "leadingWidget") }
    }
    @Published var trailingWidget = CompactWidget.clock {
        didSet { defaults?.set(trailingWidget.rawValue, forKey: "trailingWidget") }
    }
    @Published var codexEnabled = true { didSet { saveProvider(.codex, enabled: codexEnabled) } }
    @Published var glmEnabled = true { didSet { saveProvider(.glm, enabled: glmEnabled) } }
    @Published var glmCredential = CredentialState.checking
    @Published var savingKey = false
    @Published var codexLoginRunning = false
    @Published var codexLoginMessage = ""
    private var loginProcess: Process?
    private var providerEpoch: [QuotaProvider: Int] = [:]
    @Published var now = Date()
    @Published private(set) var battery = CompactWidget.batteryPercent()
    let focus: FocusStore
    let reminders: ReminderLink
    @Published var useReminders = false { didSet { defaults?.set(useReminders, forKey: "todos.useReminders") } }
    @Published var display = DisplayOptions() {
        didSet { defaults?.set(try? JSONEncoder().encode(display), forKey: "display.options") }
    }
    @Published var draft = ""
    @Published var reminderDraft = ""
    var taskDraft: String {
        get { useReminders ? reminderDraft : draft }
        set { if useReminders { reminderDraft = newValue } else { draft = newValue } }
    }
    @Published var key = ""
    @Published var keyError = ""
    @Published var saturation = 1.0 { didSet { defaults?.set(saturation, forKey: "saturation") } }
    @Published var notes = Array(repeating: "", count: 4) {
        didSet { defaults?.set(notes, forKey: "notes") }
    }
    @Published var noteIndex = 0 {
        didSet { defaults?.set(noteIndex, forKey: "noteIndex") }
    }
    var note: String {
        get { notes[noteIndex] }
        set { notes[noteIndex] = newValue }
    }
    @Published var todos: [Todo] = [] {
        didSet { defaults?.set(try? JSONEncoder().encode(todos), forKey: "todos") }
    }
    @Published var limits: [QuotaProvider: [Limit]] = [:]
    @Published var checked: [QuotaProvider: Date] = [:]
    @Published var errors: [QuotaProvider: String] = [:]
    @Published var loading: Set<QuotaProvider> = []
    private var lastAttempt: [QuotaProvider: Date] = [:]
    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        focus = FocusStore(defaults: defaults)
        reminders = ReminderLink(defaults: defaults)
        useReminders = defaults?.object(forKey: "todos.useReminders") as? Bool ?? false
        if let data = defaults?.data(forKey: "display.options"),
           let decoded = try? JSONDecoder().decode(DisplayOptions.self, from: data) { display = decoded }
        if let saved = defaults?.stringArray(forKey: "notes"), saved.count == 4 {
            notes = saved
        } else {
            notes[0] = defaults?.string(forKey: "note") ?? ""
        }
        noteIndex = min(3, max(0, defaults?.integer(forKey: "noteIndex") ?? 0))
        if let data = defaults?.data(forKey: "todos"),
           let decoded = try? JSONDecoder().decode([Todo].self, from: data) { todos = decoded }
        saturation = min(1.6, max(0, defaults?.object(forKey: "saturation") as? Double ?? 1))
        hover = defaults?.object(forKey: "hover") as? Bool ?? true
        leadingWidget = defaults?.string(forKey: "leadingWidget").flatMap(CompactWidget.init(rawValue:)) ?? .brand
        trailingWidget = defaults?.string(forKey: "trailingWidget").flatMap(CompactWidget.init(rawValue:)) ?? .clock
        codexEnabled = defaults?.object(forKey: "codexEnabled") as? Bool ?? true
        glmEnabled = defaults?.object(forKey: "glmEnabled") as? Bool ?? true
    }

    func tick() {
        let previous = now
        now = .now
        if Int(previous.timeIntervalSince1970 / 30) != Int(now.timeIntervalSince1970 / 30) {
            battery = CompactWidget.batteryPercent()
        }
        focus.completeIfNeeded(at: now)
    }

    func isEnabled(_ provider: QuotaProvider) -> Bool {
        provider == .codex ? codexEnabled : glmEnabled
    }

    private func saveProvider(_ provider: QuotaProvider, enabled: Bool) {
        defaults?.set(enabled, forKey: provider == .codex ? "codexEnabled" : "glmEnabled")
        invalidate(provider)
        if enabled { refresh(provider) }
        else if provider == .codex { cancelCodexLogin() }
    }

    private func invalidate(_ provider: QuotaProvider) {
        providerEpoch[provider, default: 0] += 1
        limits[provider] = nil
        checked[provider] = nil
        errors[provider] = nil
        lastAttempt[provider] = nil
        loading.remove(provider)
    }

    func checkGLMCredential() {
        guard !savingKey else { return }
        let epoch = providerEpoch[.glm, default: 0]
        Task {
            let state = await Task.detached(priority: .utility) { QuotaService.glmCredentialState() }.value
            guard !savingKey, epoch == providerEpoch[.glm, default: 0] else { return }
            glmCredential = state
        }
    }

    func updateKey(remove: Bool = false) {
        guard !savingKey else { return }
        let draft = key
        keyError = ""
        savingKey = true
        Task {
            defer { savingKey = false }
            do {
                try await Task.detached(priority: .utility) {
                    if remove { try QuotaService.removeKey() }
                    else { try QuotaService.saveKey(draft) }
                }.value
                invalidate(.glm)
                glmCredential = remove ? .missing : .saved
                key = ""
                if !remove { refresh(.glm) }
            } catch {
                keyError = error.localizedDescription
            }
        }
    }

    func startCodexLogin() {
        guard codexEnabled, !codexLoginRunning, let executable = QuotaService.codexExecutable() else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["login"]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] process in
            let exitCode = process.terminationStatus
            Task { @MainActor in
                guard let self, self.loginProcess === process else { return }
                self.loginProcess = nil
                self.codexLoginRunning = false
                if exitCode == 0 {
                    self.codexLoginMessage = "登录完成，正在查询额度"
                    self.invalidate(.codex)
                    self.refresh(.codex)
                } else {
                    self.codexLoginMessage = "登录未完成，可在终端运行 codex login 后刷新额度"
                }
            }
        }
        do {
            try process.run()
            loginProcess = process
            codexLoginRunning = true
            codexLoginMessage = "请在浏览器完成 ChatGPT 登录"
        } catch {
            codexLoginMessage = "无法启动登录，可在终端运行 codex login"
        }
    }

    func cancelCodexLogin() {
        if let process = loginProcess, process.isRunning { process.terminate() }
        loginProcess = nil
        codexLoginRunning = false
        codexLoginMessage = ""
    }

    func refresh(_ provider: QuotaProvider, force: Bool = false) {
        guard defaults != nil, isEnabled(provider), !loading.contains(provider), provider != .codex || !codexLoginRunning else { return }
        if let previous = lastAttempt[provider], Date().timeIntervalSince(previous) < (force ? 15 : 300) { return }
        lastAttempt[provider] = .now
        loading.insert(provider)
        let epoch = providerEpoch[provider, default: 0]
        Task {
            do {
                let rows: [Limit]
                if provider == .codex { rows = try await Task.detached(priority: .utility) { try QuotaService.codex() }.value }
                else { rows = try await QuotaService.glm() }
                guard epoch == providerEpoch[provider, default: 0] else { return }
                limits[provider] = rows
                checked[provider] = .now
                errors[provider] = nil
                if provider == .glm { glmCredential = .saved }
                if provider == .codex { codexLoginMessage = "" }
            } catch {
                guard epoch == providerEpoch[provider, default: 0] else { return }
                if provider == .codex {
                    limits[provider] = nil
                    checked[provider] = nil
                }
                errors[provider] = (error as? QuotaError)?.errorDescription ?? "查询失败，请检查网络后重试"
                if provider == .glm, let message = errors[provider],
                   message.contains("HTTP 401") || message.contains("HTTP 403") || message.contains("钥匙串密钥") {
                    limits[provider] = nil
                    checked[provider] = nil
                }
            }
            loading.remove(provider)
        }
    }

}

struct IslandShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.height * 0.4, 22)
        let b = min(rect.height * 0.43, 30)
        let w = rect.width, h = rect.height
        var p = Path()
        p.move(to: .zero)
        p.addLine(to: CGPoint(x: w, y: 0))
        p.addQuadCurve(to: CGPoint(x: w - s, y: s), control: CGPoint(x: w - s, y: 0))
        p.addLine(to: CGPoint(x: w - s, y: h - b))
        p.addQuadCurve(to: CGPoint(x: w - s - b, y: h), control: CGPoint(x: w - s, y: h))
        p.addLine(to: CGPoint(x: s + b, y: h))
        p.addQuadCurve(to: CGPoint(x: s, y: h - b), control: CGPoint(x: s, y: h))
        p.addLine(to: CGPoint(x: s, y: s))
        p.addQuadCurve(to: .zero, control: CGPoint(x: s, y: 0))
        p.closeSubpath()
        return p
    }
}

struct IslandView: View {
    @ObservedObject var model: IslandModel
    @ObservedObject var presentation: IslandPresentation
    @ObservedObject var focus: FocusStore
    let expand: () -> Void
    let collapse: () -> Void
    let openSettings: (PreferencesPage) -> Void
    let openFocus: () -> Void
    let drag: (CGFloat, Bool) -> Void
    var physicalNotch = false

    private var amber: Color { IslandPalette.tint(1, 0.64, 0.28, saturation: model.saturation) }
    private var mint: Color { IslandPalette.tint(0.55, 0.91, 0.77, saturation: model.saturation) }
    private let panel = Color(white: 0.095)

    var body: some View {
        Group {
            if presentation.expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if physicalNotch { Color.clear.frame(height: 5) }
                    toolbar
                    switch presentation.page {
                    case .home: home
                    case .tasks: TaskBoard(model: model, reminders: model.reminders, openSettings: { openSettings(.tasks) }, openFocus: openFocus)
                    case .usage: usage
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 36)
                .padding(.top, 5)
                .padding(.bottom, presentation.page != .home ? 18 : 12)
            } else {
                Button(action: expand) {
                    CompactLayout(model: model, physicalNotch: physicalNotch)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                }.accessibilityLabel("展开刘海儿")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(IslandBackdrop(style: model.display.style))
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .buttonStyle(.plain)
        .onExitCommand(perform: collapse)

    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            Button { navigate(.home) } label: {
                Text("刘海儿").font(.system(size: 13, weight: .bold))
                    .padding(.horizontal, 11).padding(.vertical, 6)
                    .background(presentation.page == .home ? panel : .clear, in: Capsule())
            }.accessibilityLabel("概览")
            ForEach(IslandPage.allCases.filter { $0 != .home }, id: \.self) { page in
                icon(page.icon, title: page.rawValue, selected: presentation.page == page) { navigate(page) }
            }
            Spacer()
            if model.display.movable {
                Capsule().fill(.white.opacity(0.35)).frame(width: 32, height: 4)
                    .frame(width: 48, height: 24).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                        .onChanged { drag($0.translation.width, false) }
                        .onEnded { drag($0.translation.width, true) })
                    .help("拖动刘海")
            }
            icon("timer", title: "专注", action: openFocus)
            icon(presentation.locked ? "pin.fill" : "pin", title: presentation.locked ? "取消固定" : "固定展开", selected: presentation.locked) {
                presentation.locked.toggle()
            }
            icon("gearshape", title: "设置") { openSettings(.general) }
            icon("chevron.up", title: "收起", action: collapse)
        }
    }

    private func navigate(_ page: IslandPage) {
        presentation.page = page
        if page != .tasks { QuotaProvider.allCases.forEach { model.refresh($0) } }
    }

    private func icon(_ name: String, title: String, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 13, weight: .medium))
                .frame(width: 34, height: 28)
                .background(selected ? Color(white: 0.17) : .clear, in: Capsule())
                .contentShape(Rectangle())
        }.help(title).accessibilityLabel(title)
    }

    private var home: some View {
        ScrollView(.horizontal) {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.now.formatted(.dateTime.weekday(.wide)))
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(amber)
                Text(model.now.formatted(.dateTime.hour().minute()))
                    .font(.system(size: 29, weight: .heavy, design: .rounded)).monospacedDigit()
                    .minimumScaleFactor(0.65).lineLimit(1)
                Text(model.now.formatted(.dateTime.month().day()))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }.frame(width: 92, alignment: .leading)
            calendar
            FocusRing(focus: focus, now: model.now, accent: amber).buttonStyle(.plain)
            noteStack
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                homeQuota(.codex)
                homeQuota(.glm)
            }
        }.frame(minWidth: 670, minHeight: 88)
        }.scrollIndicators(.hidden).frame(height: 88)
    }

    private var noteStack: some View {
        HStack(spacing: 5) {
            VStack(alignment: .leading, spacing: 2) {
                Text("便笺").font(.system(size: 10, weight: .semibold)).foregroundStyle(mint)
                ZStack(alignment: .topLeading) {
                    if model.note.isEmpty {
                        Text("随手记一点…").foregroundStyle(.secondary).padding(.leading, 5).padding(.top, 3)
                    }
                    TextEditor(text: $model.note).scrollContentBackground(.hidden)
                        .accessibilityLabel("便笺 \(model.noteIndex + 1)")
                }.font(.system(size: 12))
            }.padding(8).frame(width: 145, height: 84)
                .background(Color(white: 0.055), in: RoundedRectangle(cornerRadius: 11))
                .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(.white.opacity(0.11)) }

            VStack(spacing: 0) {
                ForEach(0..<4) { index in
                    Button { model.noteIndex = index } label: {
                        Circle().fill(index == model.noteIndex ? amber : Color(white: 0.30))
                            .frame(width: index == model.noteIndex ? 7 : 5)
                            .frame(width: 20, height: 19)
                            .background(index == model.noteIndex ? amber.opacity(0.14) : .clear, in: Circle())
                            .contentShape(Rectangle())
                    }.accessibilityLabel("切换到便笺 \(index + 1)")
                        .accessibilityAddTraits(index == model.noteIndex ? .isSelected : [])
                }
            }.padding(.vertical, 4).background(panel, in: Capsule())
        }
    }

    private var calendar: some View {
        let cal = Calendar.current
        let start = cal.dateInterval(of: .month, for: model.now)?.start ?? model.now
        let offset = cal.component(.weekday, from: start) - 1
        let count = cal.range(of: .day, in: .month, for: model.now)?.count ?? 31
        let today = cal.component(.day, from: model.now)
        let column = cal.component(.weekday, from: model.now) - 1
        let weekdays = ["S", "M", "T", "W", "T", "F", "S"]
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 3) {
                ForEach(weekdays.indices, id: \.self) { index in
                    Text(weekdays[index]).font(.system(size: 7, weight: .bold, design: .rounded))
                        .foregroundStyle(index == column ? amber : Color(white: 0.48))
                        .frame(width: 9)
                }
            }
            VStack(spacing: 3) {
                ForEach(0..<((count + offset + 6) / 7), id: \.self) { week in
                    HStack(spacing: 3) {
                        ForEach(0..<7, id: \.self) { index in
                            let day = week * 7 + index - offset + 1
                            let isInMonth = (1...count).contains(day)
                            let hasElapsed = isInMonth && day <= today
                            RoundedRectangle(cornerRadius: 2)
                                .fill(hasElapsed ? mint : isInMonth ? Color(white: 0.21) : .clear)
                                .overlay {
                                    if day == today {
                                        RoundedRectangle(cornerRadius: 1).fill(Color.black.opacity(0.73))
                                            .frame(width: 4, height: 4)
                                    }
                                }
                                .frame(width: 9, height: 9)
                        }
                    }
                }
            }
        }.frame(width: 81, height: 80, alignment: .topLeading).padding(.top, 8)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("日历，今天 \(model.now.formatted(date: .abbreviated, time: .omitted))")
    }

    private func homeQuota(_ provider: QuotaProvider) -> some View {
        let window = model.limits[provider]?.fiveHourLimit
        let stale = window != nil && model.errors[provider] != nil
        let status = !model.isEnabled(provider) ? "已暂停" : stale ? "上次数据" : model.loading.contains(provider) && window == nil ? "查询中" : provider.rawValue
        return Button { navigate(.usage) } label: {
            VStack(spacing: 4) {
                LiquidQuotaTile(provider: provider, remaining: window?.remaining, saturation: model.saturation)
                Text(status).font(.system(size: 10, weight: .medium))
                    .foregroundStyle(stale ? amber : .secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityLabel("\(provider.rawValue) 5 小时余额，\(window.map { "\($0.remaining)%" } ?? "暂无数据")\(stale ? "，上次数据" : "")")
        .help(model.errors[provider] ?? (window == nil ? "账户暂未返回 5 小时周期" : "查看各周期余额"))
    }

    private var usage: some View {
        HStack(alignment: .top, spacing: 9) {
            quotaCard(.codex, accent: mint)
            quotaCard(.glm, accent: amber)
        }
    }

    private func quotaCard(_ provider: QuotaProvider, accent: Color) -> some View {
        let rows = model.limits[provider] ?? []
        let error = model.isEnabled(provider) ? model.errors[provider] : "已暂停，可在 Agent 设置中启用"
        let minimum = rows.map(\.remaining).min()
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                AgentIcon(provider: provider, size: 22, saturation: model.saturation)
                Text(provider.rawValue).font(.system(size: 13, weight: .semibold)).foregroundStyle(accent)
                Spacer()
                if model.loading.contains(provider) { ProgressView().controlSize(.mini) }
                else { icon("arrow.clockwise", title: "刷新 \(provider.rawValue)") { model.refresh(provider, force: true) } }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(minimum.map { "\($0)%" } ?? "—")
                    .font(.system(size: 29, weight: .heavy, design: .rounded)).monospacedDigit()
                Text(minimum == nil ? "暂无额度" : "最低剩余")
                    .font(.caption).foregroundStyle(.secondary)
            }.accessibilityElement(children: .combine)
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack { Text(row.name).lineLimit(1); Spacer(); Text("剩余 \(row.remaining)%").monospacedDigit() }
                            GeometryReader { proxy in
                                Capsule().fill(.white.opacity(0.10))
                                    .overlay(alignment: .leading) {
                                        Capsule().fill(accent)
                                            .frame(width: proxy.size.width * (100 - row.used) / 100)
                                    }
                            }.frame(height: 4).accessibilityHidden(true)
                            if let reset = row.reset { Text("\(reset.formatted(date: .abbreviated, time: .shortened)) 重置").foregroundStyle(.secondary) }
                        }.font(.system(size: 10))
                    }
                    if let error { Text(error).font(.caption).foregroundStyle(amber) }
                    if rows.isEmpty && error == nil { Text(model.loading.contains(provider) ? "正在查询" : "等待查询").font(.caption).foregroundStyle(.secondary) }
                }.padding(.trailing, 3)
            }
            if let date = model.checked[provider] {
                Text("\(error == nil ? "更新于" : "上次成功") \(date.formatted(date: .omitted, time: .shortened))").font(.caption2).foregroundStyle(.secondary)
            } else if provider == .glm {
                Button("配置 Coding Plan 密钥") { openSettings(.agents) }.font(.caption).foregroundStyle(accent)
            }
        }.padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(panel, in: RoundedRectangle(cornerRadius: 14))
    }

}

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor final class IslandDelegate: NSObject, NSApplicationDelegate {
    private let model: IslandModel
    private let preview: Bool
    private var surfaces: [CGDirectDisplayID: IslandSurface] = [:]
    private var monitor: Timer?
    private var status: NSStatusItem?
    private var preferencesWindow: NSWindow?
    private let preferencesState = PreferencesState()
    private var focusWindow: NSWindow?
    private let focusState = FocusViewState()
    private var outsideMonitor: Any?
    private var fullscreen: Set<CGDirectDisplayID> = []

    init(preview: Bool) {
        self.preview = preview
        model = IslandModel(defaults: preview ? nil : .standard)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if preview {
            model.note = "检查今天的迭代进度，整理待办。"
            if args.contains("--gray-preview") { model.saturation = 0 }
            model.limits = [.codex: [Limit(name: "5 小时", used: 28, reset: Date().addingTimeInterval(3200)),
                                     Limit(name: "每周", used: 43, reset: nil)],
                            .glm: [Limit(name: "5 小时", used: 46, reset: nil)]]
            model.checked = [.codex: .now, .glm: .now]
            if args.contains("--focus-records") { model.focus.previewRecords(now: model.now) }
            if let style = IslandBackground.allCases.first(where: { args.contains("--style-" + $0.rawValue) }) {
                model.display.style = style
            }
            if args.contains("--interactive-preview") { installMenu() }
        } else {
            installMenu()
            outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor in self?.outsideClick() }
            }
        }
        reconcileSurfaces()
        if args.contains("--check-native-display") {
            runNativeDisplayCheck()
            return
        }
        if preview, let surface = preferredSurface {
            surface.presentation.expanded = !args.contains("--compact-preview")
            surface.presentation.locked = true
            if args.contains("--usage-preview") { surface.presentation.page = .usage }
            if args.contains("--tasks-preview") { surface.presentation.page = .tasks }
            resize(surface, animated: false)
            if args.contains("--settings-preview") {
                let page: PreferencesPage = args.contains("--home-settings") ? .home
                    : args.contains("--agent-settings") ? .agents : args.contains("--focus-settings") ? .focus
                    : args.contains("--tasks-settings") ? .tasks : .general
                presentPreferences(page)
            }
            if args.contains("--focus-preview") { openFocus() }
        }

        if preview && !args.contains("--interactive-preview") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.renderPreview() }
        } else {
            let timer = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
            RunLoop.main.add(timer, forMode: .common)
            monitor = timer
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor?.invalidate()
        model.cancelCodexLogin()
        if let outsideMonitor { NSEvent.removeMonitor(outsideMonitor) }
    }

    private var preferredSurface: IslandSurface? {
        let pointer = NSEvent.mouseLocation
        return surfaces.values.first { $0.screen.frame.contains(pointer) }
            ?? NSScreen.main.flatMap { surfaces[$0.displayID] } ?? surfaces.values.first
    }

    private func desiredScreens() -> [NSScreen] {
        let screens = NSScreen.screens
        if preview && !CommandLine.arguments.contains("--check-native-display") { return Array(screens.prefix(1)) }
        let IDs = DisplayGeometry.targetIDs(model.display.policy, screens: screens.map {
            (id: $0.displayID, builtIn: CGDisplayIsBuiltin($0.displayID) != 0)
        }, main: CGMainDisplayID())
        return screens.filter { IDs.contains($0.displayID) }
    }

    private func reconcileSurfaces() {
        let targets = desiredScreens()
        let wanted = Set(targets.map(\.displayID))
        for id in Array(surfaces.keys) where !wanted.contains(id) {
            surfaces.removeValue(forKey: id)?.panel.orderOut(nil)
        }
        for screen in targets {
            if let existing = surfaces[screen.displayID] {
                existing.screen = screen
                continue
            }
            let surface = IslandSurface(screen: screen, preview: preview, hideFullscreen: model.display.hideFullscreen)
            let content = IslandView(model: model, presentation: surface.presentation, focus: model.focus,
                expand: { [weak self, weak surface] in if let surface { self?.show(surface, explicit: true) } },
                collapse: { [weak self, weak surface] in if let surface { self?.hide(surface) } },
                openSettings: { [weak self] in self?.presentPreferences($0) },
                openFocus: { [weak self] in self?.openFocus() },
                drag: { [weak self, weak surface] offset, done in
                    if let surface { self?.drag(surface, offset: offset, done: done) }
                }, physicalNotch: surface.usingNotch)
            surface.panel.contentView = NSHostingView(rootView: content)
            surfaces[screen.displayID] = surface
            resize(surface, animated: false)
            if !fullscreen.contains(screen.displayID) { surface.panel.orderFrontRegardless() }
        }
    }

    private var auxWindowVisible: Bool {
        preferencesWindow?.isVisible == true || focusWindow?.isVisible == true
    }

    private func outsideClick() {
        let pointer = NSEvent.mouseLocation
        for surface in surfaces.values where surface.presentation.expanded && !surface.presentation.locked
            && !auxWindowVisible && surface.panel.attachedSheet == nil && !surface.panel.frame.contains(pointer) {
            hide(surface)
        }
    }

    private func installMenu() {
        let main = NSMenu()
        let appEntry = NSMenuItem()
        main.addItem(appEntry)
        let appMenu = NSMenu(title: "刘海儿")
        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(NSMenuItem(title: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        let quitItem = NSMenuItem(title: "退出刘海儿", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appEntry.submenu = appMenu

        let editEntry = NSMenuItem()
        main.addItem(editEntry)
        let edit = NSMenu(title: "编辑")
        for (title, action, key) in [("剪切", "cut:", "x"), ("复制", "copy:", "c"),
                                     ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            edit.addItem(NSMenuItem(title: title, action: NSSelectorFromString(action), keyEquivalent: key))
        }
        editEntry.submenu = edit
        NSApp.mainMenu = main

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "rectangle.topthird.inset.filled", accessibilityDescription: "刘海儿")
        let menu = NSMenu()
        for (title, selector) in [("展开刘海儿", #selector(openHome)),
                                  ("专注统计", #selector(openFocus)), ("查看额度", #selector(openQuota)), ("设置", #selector(openSettings)),
                                  ("退出刘海儿", #selector(quit))] {
            let entry = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            entry.target = self
            menu.addItem(entry)
        }
        item.menu = menu
        status = item
    }

    @objc private func openHome() {
        guard let surface = preferredSurface else { presentPreferences(.general); return }
        surface.presentation.page = .home
        show(surface, explicit: true)
    }
    @objc private func openQuota() {
        guard let surface = preferredSurface else { presentPreferences(.agents); return }
        surface.presentation.page = .usage
        show(surface, explicit: true)
    }
    @objc private func openSettings() { presentPreferences(.general) }

    @objc private func openFocus() {
        if focusWindow == nil {
            let dashboard = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 795, height: 714),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                     backing: .buffered, defer: false)
            dashboard.title = "刘海儿专注"
            dashboard.isReleasedWhenClosed = false
            dashboard.contentMinSize = NSSize(width: 710, height: 500)
            dashboard.contentView = NSHostingView(rootView: FocusDashboard(model: model, focus: model.focus,
                                                                         reminders: model.reminders, state: focusState))
            dashboard.center()
            focusWindow = dashboard
        }
        NSApp.activate(ignoringOtherApps: true)
        focusWindow?.makeKeyAndOrderFront(nil)
    }

    private func presentPreferences(_ page: PreferencesPage) {
        preferencesState.page = page
        if preferencesWindow == nil {
            let settings = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 512),
                                    styleMask: [.titled, .closable], backing: .buffered, defer: false)
            settings.title = "刘海儿设置"
            settings.isReleasedWhenClosed = false
            settings.contentView = NSHostingView(rootView: PreferencesView(model: model, state: preferencesState))
            settings.center()
            preferencesWindow = settings
        }
        if !preview { model.checkGLMCredential() }
        NSApp.activate(ignoringOtherApps: true)
        preferencesWindow?.makeKeyAndOrderFront(nil)
    }
    @objc private func quit() { NSApp.terminate(nil) }

    private func show(_ surface: IslandSurface, explicit: Bool) {
        guard !model.display.hideFullscreen || !fullscreen.contains(surface.screen.displayID) else { return }
        surface.explicit = surface.explicit || explicit
        surface.pointerLeft = nil
        surface.presentation.expanded = true
        resize(surface)
        surface.panel.orderFrontRegardless()
        if surface.presentation.page != .tasks { QuotaProvider.allCases.forEach { model.refresh($0) } }
    }

    private func hide(_ surface: IslandSurface) {
        surface.presentation.expanded = false
        surface.explicit = false
        surface.closedAt = .now
        surface.pointerEntered = nil
        surface.pointerLeft = nil
        surface.waitForExit = true
        resize(surface)
    }

    private func resize(_ surface: IslandSurface, animated: Bool = true) {
        let frame = surface.frame(options: model.display)
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = surface.presentation.expanded ? 0.28 : 0.22
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.18, 0.82, 0.26, 1)
                surface.panel.animator().setFrame(frame, display: true)
            }
        } else { surface.panel.setFrame(frame, display: true) }
        surface.page = surface.presentation.page
        surface.wasExpanded = surface.presentation.expanded
        surface.targetFrame = frame
    }

    private func drag(_ surface: IslandSurface, offset: CGFloat, done: Bool) {
        guard model.display.movable else { return }
        let key = String(surface.screen.displayID)
        if surface.dragOrigin == nil { surface.dragOrigin = model.display.offsets[key] ?? 0 }
        let maxOffset = max(0, (surface.screen.frame.width - surface.panel.frame.width) / 2)
        var options = model.display
        options.offsets[key] = min(maxOffset, max(-maxOffset, (surface.dragOrigin ?? 0) + offset))
        let target = surface.frame(options: options)
        surface.targetFrame = target
        surface.panel.setFrameOrigin(target.origin)
        if done {
            model.display = options
            surface.dragOrigin = nil
        }
    }

    private func update() {
        let now = Date()
        if Int(now.timeIntervalSince1970) != Int(model.now.timeIntervalSince1970) {
            model.tick()
            if !preview {
                fullscreen = model.display.hideFullscreen ? FullscreenDisplays.detect(NSScreen.screens) : []
                reconcileSurfaces()
            }
            if surfaces.values.contains(where: { $0.presentation.expanded && $0.presentation.page != .tasks }) {
                QuotaProvider.allCases.forEach { model.refresh($0) }
            } else if surfaces.values.contains(where: { !$0.presentation.expanded }) {
                Set([model.leadingWidget, model.trailingWidget].compactMap(\.provider)).forEach { model.refresh($0) }
            }
        }
        for surface in surfaces.values { updateSurface(surface, now: now) }
    }

    private func updateSurface(_ surface: IslandSurface, now: Date, pointer: NSPoint = NSEvent.mouseLocation) {
        surface.setFullscreenPolicy(model.display.hideFullscreen)
        let notch = !preview && surface.screen.safeAreaInsets.top > 0
        if notch != surface.usingNotch {
            surface.usingNotch = notch
            (surface.panel.contentView as? NSHostingView<IslandView>)?.rootView.physicalNotch = notch
        }
        if surface.dragOrigin == nil {
            if surface.page != surface.presentation.page || surface.wasExpanded != surface.presentation.expanded {
                resize(surface)
            } else if surface.frame(options: model.display) != surface.targetFrame {
                resize(surface, animated: false)
            }
        }

        if model.display.hideFullscreen && fullscreen.contains(surface.screen.displayID) {
            if surface.panel.isVisible { surface.panel.orderOut(nil) }
            return
        }
        let inside = (surface.targetFrame ?? surface.panel.frame).contains(pointer) || surface.panel.frame.contains(pointer)
        let idleHidden = model.display.hideIdle && !surface.presentation.expanded && model.focus.run.deadline == nil
            && now.timeIntervalSince(surface.closedAt) >= 10 && !inside
        if idleHidden {
            if surface.panel.isVisible { surface.panel.orderOut(nil) }
        } else if !surface.panel.isVisible {
            surface.panel.orderFrontRegardless()
        }
        if !inside { surface.waitForExit = false }
        if !surface.presentation.expanded {
            if inside && model.hover && !surface.waitForExit && !auxWindowVisible {
                if surface.pointerEntered == nil { surface.pointerEntered = now }
                if let entered = surface.pointerEntered, now.timeIntervalSince(entered) > 0.22 { show(surface, explicit: false) }
            } else { surface.pointerEntered = nil }
        } else if inside {
            surface.pointerLeft = nil
        } else if !surface.presentation.locked && !surface.explicit && !auxWindowVisible
                    && !surface.panel.isKeyWindow && surface.dragOrigin == nil && surface.panel.attachedSheet == nil {
            if surface.pointerLeft == nil { surface.pointerLeft = now }
            if let left = surface.pointerLeft, now.timeIntervalSince(left) > 0.55 { hide(surface) }
        }
    }

    // Exercise AppKit window operations with an isolated model and a controlled pointer.
    private func runNativeDisplayCheck() {
        let screens = NSScreen.screens
        let builtIn = Set(screens.filter { CGDisplayIsBuiltin($0.displayID) != 0 }.map(\.displayID))
        for (policy, expected) in [(DisplayPolicy.builtIn, builtIn), (.main, Set([CGMainDisplayID()])),
                                   (.all, Set(screens.map(\.displayID)))] {
            model.display.policy = policy
            reconcileSurfaces()
            precondition(Set(surfaces.keys) == expected, "native windows must follow the selected screen policy")
            for candidate in surfaces.values {
                precondition(candidate.panel.isVisible)
                precondition(candidate.panel.frame.maxY == candidate.screen.frame.maxY)
                precondition(candidate.screen.frame.contains(candidate.panel.frame))
            }
        }
        guard let surface = surfaces[CGMainDisplayID()] else {
            FileHandle.standardError.write(Data("Native window check requires a logged-in display session.\n".utf8))
            exit(2)
        }
        let panel = surface.panel
        model.hover = false
        let away = NSPoint(x: surface.screen.frame.midX, y: surface.screen.frame.midY)
        let now = Date.now
        let original = panel.frame
        model.display.width = 40
        model.display.height = 20
        updateSurface(surface, now: now, pointer: away)
        let resized = panel.frame
        precondition(resized.width == original.width + 14 && resized.height == original.height + 4)
        precondition(resized.maxY == original.maxY)

        model.display.movable = true
        drag(surface, offset: 60, done: true)
        precondition(panel.frame.midX == resized.midX + 60)
        precondition(model.display.offsets[String(surface.screen.displayID)] == 60)
        let inside = NSPoint(x: panel.frame.midX, y: panel.frame.midY)

        model.display.hideIdle = true
        surface.closedAt = now
        updateSurface(surface, now: now.addingTimeInterval(9), pointer: away)
        precondition(panel.isVisible)
        updateSurface(surface, now: now.addingTimeInterval(11), pointer: away)
        precondition(!panel.isVisible)
        updateSurface(surface, now: now.addingTimeInterval(12), pointer: inside)
        precondition(panel.isVisible)
        model.focus.toggle(at: now)
        updateSurface(surface, now: now.addingTimeInterval(13), pointer: away)
        precondition(panel.isVisible, "active focus keeps the collapsed island visible")
        model.focus.reset(at: now.addingTimeInterval(13))

        // A nearly transparent test window exercises the system window-list path
        // without activating an app or switching the user's current Space.
        let target = screens.first { $0.displayID != surface.screen.displayID } ?? surface.screen
        let covering = NSWindow(contentRect: target.frame, styleMask: [.borderless],
                                backing: .buffered, defer: false)
        covering.backgroundColor = .black
        covering.level = .normal
        covering.alphaValue = 0.02
        covering.ignoresMouseEvents = true
        covering.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [self, covering] in
            let detected = FullscreenDisplays.detect(screens, excludingPID: nil)
            covering.orderOut(nil)
            precondition(detected.contains(target.displayID), "read the covering window from macOS")
            fullscreen = [target.displayID]
            model.display.hideIdle = false
            model.display.hideFullscreen = true
            for candidate in surfaces.values {
                updateSurface(candidate, now: now.addingTimeInterval(14), pointer: away)
                precondition(candidate.panel.isVisible == (candidate.screen.displayID != target.displayID))
                precondition(!candidate.panel.collectionBehavior.contains(.fullScreenAuxiliary))
            }
            model.display.hideFullscreen = false
            for candidate in surfaces.values {
                updateSurface(candidate, now: now.addingTimeInterval(15), pointer: away)
                precondition(candidate.panel.isVisible && candidate.panel.collectionBehavior.contains(.fullScreenAuxiliary))
                candidate.panel.orderOut(nil)
            }
            print("Native window PASS: \(screens.count) screen(s), built-in/main/all, resize/drag, idle and focus visibility")
            print("WindowServer PASS: covering window detected, only the target screen hidden and restored")
            NSApp.terminate(nil)
        }
    }

    private func renderPreview() {
        let args = CommandLine.arguments
        let panel: NSWindow? = args.contains("--settings-preview") ? preferencesWindow
            : args.contains("--focus-preview") ? focusWindow : preferredSurface?.panel
        guard let view = panel?.contentView,
              let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { NSApp.terminate(nil); return }
        view.layoutSubtreeIfNeeded()
        view.cacheDisplay(in: view.bounds, to: image)
        let output = ProcessInfo.processInfo.environment["LIUHAIER_PREVIEW_PATH"] ?? "/tmp/liuhaier-preview.png"
        try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: output))
        NSApp.terminate(nil)
    }
}

if CommandLine.arguments.contains("--check-codex") {
    do { print("Codex live: \(try QuotaService.codex().count) quota windows") }
    catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
} else if CommandLine.arguments.contains("--check-glm") {
    Task {
        do { print("GLM live: \(try await QuotaService.glm().count) quota windows"); exit(0) }
        catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
    }
    dispatchMain()
} else if CommandLine.arguments.contains("--check-fixtures") {
    let valid = Data(#"{"success":true,"code":200,"data":{"limits":[{"unit":3,"number":5,"percentage":0,"nextResetTime":1770000000000},{"unit":6,"number":1,"percentage":null}]}}"#.utf8)
    let rows = try QuotaService.parseGLM(valid)
    precondition(rows.count == 1 && rows[0].remaining == 100 && rows[0].reset?.timeIntervalSince1970 == 1770000000)
    let bad = Data(#"{"success":false,"data":{"limits":[{"percentage":0}]}}"#.utf8)
    precondition((try? QuotaService.parseGLM(bad)) == nil)
    let codex = try QuotaService.parseCodex(["rateLimitsByLimitId": ["codex": ["primary": ["usedPercent": 42, "windowDurationMins": 10080]]]])
    precondition(codex.count == 1 && codex[0].name == "每周" && codex[0].remaining == 58)
    precondition(codex.fiveHourLimit == nil && rows.fiveHourLimit?.remaining == 100)
    print("Quota fixtures passed")
    MainActor.assumeIsolated { checkFocusAndDisplayFixtures() }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let args = CommandLine.arguments
        let delegate = IslandDelegate(preview: args.contains("--preview") || args.contains("--check-native-display"))
        app.delegate = delegate
        app.run()
    }
}
