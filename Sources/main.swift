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
    private var failures: [QuotaProvider: Int] = [:]
    /// Set only after a failure that may heal on its own; manual refresh waits too.
    @Published var retryAt: [QuotaProvider: Date] = [:]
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

    func isCooling(_ provider: QuotaProvider) -> Bool {
        (retryAt[provider] ?? .distantPast) > .now
    }

    private func saveProvider(_ provider: QuotaProvider, enabled: Bool) {
        defaults?.set(enabled, forKey: provider.defaultsKey)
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
        failures[provider] = nil
        retryAt[provider] = nil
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
        guard codexEnabled, !codexLoginRunning,
              let process = QuotaService.codexProcess(arguments: ["login"]) else { return }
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
        guard defaults != nil, isEnabled(provider), !loading.contains(provider), !isCooling(provider),
              provider != .codex || !codexLoginRunning else { return }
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
                failures[provider] = nil
                retryAt[provider] = nil
                if provider == .glm { glmCredential = .saved }
                if provider == .codex { codexLoginMessage = "" }
            } catch {
                guard epoch == providerEpoch[provider, default: 0] else { return }
                let failure = (error as? QuotaError)?.failure ?? .transient
                errors[provider] = (error as? QuotaError)?.errorDescription ?? "查询失败，请检查网络后重试"
                if failure == .auth || failure == .invalid {
                    // The account itself cannot answer, so older numbers would mislead.
                    limits[provider] = nil
                    checked[provider] = nil
                    failures[provider] = nil
                    retryAt[provider] = nil
                } else {
                    // Keep showing the last successful quota, marked as old, and back off.
                    failures[provider, default: 0] += 1
                    let serverDelay = (error as? QuotaError)?.retryAfter
                    let delay = QuotaBackoff.delay(failure, failures: failures[provider] ?? 1, retryAfter: serverDelay)
                    retryAt[provider] = .now.addingTimeInterval(delay)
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
        ZStack {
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
                // The island opens first; the panel content fades in once it has room.
                .transition(.opacity.animation(.easeOut(duration: 0.22).delay(0.10)))
            } else {
                CompactLayout(model: model, physicalNotch: physicalNotch)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("刘海儿")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction(named: "展开刘海儿", expand)
                .transition(.opacity.animation(.easeOut(duration: 0.08)))
            }
        }
        .animation(.easeOut(duration: 0.2), value: presentation.expanded)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(IslandBackdrop(style: model.display.style))
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .buttonStyle(.plain)
        .onExitCommand(perform: collapse)

    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            ForEach(IslandPage.allCases, id: \.self) { page in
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
            noteCard.frame(maxWidth: .infinity)
            homeQuota(.codex)
            homeQuota(.glm)
        }.frame(height: 88)
    }

    private var noteCard: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("便签").font(.system(size: 10, weight: .semibold)).foregroundStyle(mint)
            ZStack(alignment: .topLeading) {
                if model.note.isEmpty {
                    Text("随手记一点…").foregroundStyle(.secondary).padding(.leading, 5).padding(.top, 3)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $model.note).scrollContentBackground(.hidden)
                    .accessibilityLabel("便签")
            }.font(.system(size: 12))
        }.padding(8).frame(minWidth: 150, maxHeight: .infinity)
            .background(Color(white: 0.055), in: RoundedRectangle(cornerRadius: 11))
            .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(.white.opacity(0.11)) }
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
                    if let error {
                        Text(error).font(.caption).foregroundStyle(amber)
                        if !rows.isEmpty { Text("以上为上次成功的额度").font(.caption).foregroundStyle(.secondary) }
                    }
                    if let retry = model.retryAt[provider] {
                        Text("\(retry.formatted(date: .omitted, time: .shortened)) 后可重试")
                            .font(.caption).foregroundStyle(amber)
                    }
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

/// The island is rarely the key window; without this its first click only wakes it up.
final class IslandHostingView<Content: View>: NSHostingView<Content> {
    /// SwiftUI's own context menu swallows left clicks on the island's button, so use AppKit's.
    var buildMenu: (() -> NSMenu)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func menu(for event: NSEvent) -> NSMenu? { buildMenu?() }
    /// A press on the collapsed island opens it here rather than through a SwiftUI button,
    /// which does not receive the click once the island has a menu.
    var press: (() -> Bool)?
    override func mouseDown(with event: NSEvent) {
        if press?() == true { return }
        super.mouseDown(with: event)
    }
}

private final class IslandMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, key: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run(_:)), keyEquivalent: key)
        target = self
        keyEquivalentModifierMask = key.isEmpty ? [] : [.control, .option]
    }

    required init(coder: NSCoder) { fatalError("Island menu items are created in code") }

    @objc private func run(_ sender: NSMenuItem) { handler() }
}

final class IslandPanel: NSPanel {
    /// macOS spends the first click on a non-key island on focusing it, and delivers it
    /// unreliably, so the press that opens a collapsed island is handled here instead.
    var opensOnPress: (() -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if !isKeyWindow, event.type == .leftMouseDown, opensOnPress?() == true { return }
        super.sendEvent(event)
    }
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
    private var outsideMonitor: Any?
    private var hotKey: IslandHotKey?
    private var clickWatch = ClickWatch()
    private var clickTimer: Timer?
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
            preferencesState.onPageChange = { [weak self] page in self?.fitPreferences(page) }
            // Control-Option-L opens or closes the island from any app.
            hotKey = IslandHotKey { [weak self] in self?.toggleIsland() }
            // The global monitor only fires when macOS trusts the app; the button
            // sampling in update() covers the island otherwise.
            outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor in self?.outsideClick() }
            }
        }
        reconcileSurfaces()
        if args.contains("--check-native-display") {
            runNativeDisplayCheck()
            return
        }
        if args.contains("--check-island-interaction") {
            runInteractionCheck()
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
            if args.contains("--focus-preview") {
                preferencesState.focusPanel = args.contains("--focus-rules") ? 1 : 0
                presentPreferences(.focus)
            }
        }

        if preview && !args.contains("--interactive-preview") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.renderPreview() }
        } else {
            scheduleTick()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor?.invalidate()
        model.cancelCodexLogin()
        monitor?.invalidate()
        clickTimer?.invalidate()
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
            let hosting = IslandHostingView(rootView: content)
            hosting.buildMenu = { [weak self, weak surface] in self?.islandMenu(for: surface) ?? NSMenu() }
            hosting.press = { [weak self, weak surface] in
                guard let surface, !surface.presentation.expanded else { return false }
                self?.show(surface, explicit: true)
                return true
            }
            surface.panel.opensOnPress = hosting.press
            surface.panel.contentView = hosting
            surfaces[screen.displayID] = surface
            resize(surface, animated: false)
            if !fullscreen.contains(screen.displayID) { surface.panel.orderFrontRegardless() }
        }
    }

    private var auxWindowVisible: Bool {
        preferencesWindow?.isVisible == true
    }

    private func outsideClick() { outsideClick(at: NSEvent.mouseLocation) }

    private func outsideClick(at point: NSPoint) {
        for surface in surfaces.values where surface.presentation.expanded && !surface.presentation.locked
            && !auxWindowVisible && surface.panel.attachedSheet == nil
            && !(surface.targetFrame ?? surface.panel.frame).contains(point) {
            hide(surface)
        }
    }

    private func islandMenu(for surface: IslandSurface?) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, key: String = "", _ handler: @escaping () -> Void) {
            menu.addItem(IslandMenuItem(title: title, key: key, handler: handler))
        }
        guard let surface else { return menu }
        let open = surface.presentation.expanded
        add(open ? "收起刘海儿" : "展开刘海儿", key: "l") { [weak self] in
            if open { self?.hide(surface) } else { self?.show(surface, explicit: true) }
        }
        if !open { add("展开并保持展开") { [weak self] in
            surface.presentation.locked = true
            self?.show(surface, explicit: true)
        } }
        add(surface.presentation.locked ? "取消保持展开" : "保持展开") { surface.presentation.locked.toggle() }
        menu.addItem(.separator())
        add("查看额度") { [weak self] in
            surface.presentation.page = .usage
            self?.show(surface, explicit: true)
        }
        add("专注统计") { [weak self] in self?.openFocus() }
        add("设置…") { [weak self] in self?.presentPreferences(.general) }
        menu.addItem(.separator())
        add("退出刘海儿") { NSApp.terminate(nil) }
        return menu
    }

    private func toggleIsland() {
        guard let surface = preferredSurface else { return }
        // Clicking into one of the island's text fields makes it key; treat that as an explicit open.
        if surface.presentation.expanded && !surface.panel.isKeyWindow { hide(surface) }
        else { show(surface, explicit: true) }
    }

    /// Wakes often enough to follow the pointer and clicks while open, less often while idle.
    private func scheduleTick() {
        monitor?.invalidate()
        let open = surfaces.values.contains { $0.presentation.expanded || $0.dragOrigin != nil }
        let timer = Timer(timeInterval: open ? 0.10 : 0.25, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.update()
                self?.scheduleTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        monitor = timer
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
        preferencesState.focusPanel = 0
        presentPreferences(.focus)
    }

    private func presentPreferences(_ page: PreferencesPage) {
        preferencesState.page = page
        if preferencesWindow == nil {
            let settings = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 724, height: 700),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                    backing: .buffered, defer: false)
            settings.title = "刘海儿设置"
            settings.isReleasedWhenClosed = false
            settings.contentMinSize = NSSize(width: 674, height: 530)
            settings.contentView = NSHostingView(rootView: PreferencesView(model: model, state: preferencesState))
            settings.center()
            preferencesWindow = settings
        }
        fitPreferences(page)
        if !preview { model.checkGLMCredential() }
        NSApp.activate(ignoringOtherApps: true)
        preferencesWindow?.makeKeyAndOrderFront(nil)
    }
    /// The focus statistics need a taller window than the other pages; keep the top-left corner.
    private func fitPreferences(_ page: PreferencesPage) {
        guard let window = preferencesWindow, page == .focus, preferencesState.focusPanel == 0 else { return }
        let size = NSSize(width: max(window.frame.width, 900), height: max(window.frame.height, 840))
        window.setFrame(NSRect(x: window.frame.minX, y: window.frame.maxY - size.height,
                               width: size.width, height: size.height), display: true, animate: true)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func show(_ surface: IslandSurface, explicit: Bool) {
        guard !model.display.hideFullscreen || !fullscreen.contains(surface.screen.displayID) else { return }
        surface.explicit = surface.explicit || explicit
        surface.pointerLeft = nil
        surface.presentation.expanded = true
        resize(surface)
        surface.panel.orderFrontRegardless()
        scheduleTick()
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
        scheduleTick()
    }

    private func resize(_ surface: IslandSurface, animated: Bool = true) {
        let frame = surface.frame(options: model.display)
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            surface.morph.run(from: surface.panel.frame, to: frame, in: surface.panel)
        } else {
            surface.morph.cancel()
            surface.panel.setFrame(frame, display: true)
        }
        surface.page = surface.presentation.page
        surface.wasExpanded = surface.presentation.expanded
        surface.targetFrame = frame
    }

    private func drag(_ surface: IslandSurface, offset: CGFloat, done: Bool) {
        guard model.display.movable else { return }
        surface.morph.cancel()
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
        syncClickSampler()
    }

    /// A quick click lasts a few dozen milliseconds, far less than one idle tick, so sample the
    /// mouse buttons at 60 Hz only while an un-pinned island is open.
    private func syncClickSampler() {
        let needed = surfaces.values.contains { $0.presentation.expanded && !$0.presentation.locked }
        if needed == (clickTimer != nil) { return }
        clickTimer?.invalidate()
        clickTimer = nil
        guard needed else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sampleClick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        clickTimer = timer
    }

    private func sampleClick() {
        if let started = clickWatch.release(pressed: NSEvent.pressedMouseButtons != 0,
                                            pointer: NSEvent.mouseLocation, inside: covers) {
            outsideClick(at: started)
        }
    }

    /// True for points over the island or one of its windows, where a click is not an outside click.
    private func covers(_ point: NSPoint) -> Bool {
        if let preferencesWindow, preferencesWindow.isVisible, preferencesWindow.frame.contains(point) {
            return true
        }
        return surfaces.values.contains { surface in
            guard surface.panel.isVisible else { return false }
            return (surface.targetFrame ?? surface.panel.frame).contains(point) || surface.panel.frame.contains(point)
        }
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
                    && !surface.isEditingText && surface.dragOrigin == nil && surface.panel.attachedSheet == nil {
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
            let menu = islandMenu(for: surface)
            guard let itemIndex = menu.items.firstIndex(where: { $0.title == "查看额度" }) else {
                preconditionFailure("quota menu item is missing")
            }
            precondition(menu.items[itemIndex].target != nil)
            menu.performActionForItem(at: itemIndex)
            precondition(surface.presentation.expanded && surface.presentation.page == .usage)
            surface.morph.cancel()
            panel.orderOut(nil)

            let pointInSettings = NSPoint(x: target.frame.midX, y: target.frame.midY)
            preferencesWindow = covering
            covering.orderFrontRegardless()
            precondition(covers(pointInSettings), "visible settings must count as inside")
            covering.orderOut(nil)
            precondition(!covers(pointInSettings), "closed settings must not consume an outside click")
            preferencesWindow = nil
            print("Native controls PASS: right-click menu action and closed-settings hit testing")
            print("Native window PASS: \(screens.count) screen(s), built-in/main/all, resize/drag, idle and focus visibility")
            print("WindowServer PASS: covering window detected, only the target screen hidden and restored")
            NSApp.terminate(nil)
        }
    }

    // Drives the real island with synthetic mouse and key events in a logged-in desktop session.
    // The model is isolated, so nothing is saved; clicks away from the island land on empty desktop.
    private func runInteractionCheck() {
        guard let surface = preferredSurface else { exit(2) }
        let panel = surface.panel
        var samples: [CGFloat] = []
        let sampler = Timer(timeInterval: 1.0 / 120, repeats: true) { _ in
            MainActor.assumeIsolated { samples.append(panel.frame.height) }
        }
        RunLoop.main.add(sampler, forMode: .common)
        scheduleTick()
        let pid = ProcessInfo.processInfo.processIdentifier
        let report = InteractionReport()
        DispatchQueue.global(qos: .utility).async { [self] in
            func main<T>(_ body: @escaping @MainActor () -> T) -> T { DispatchQueue.main.sync { MainActor.assumeIsolated { body() } } }
            func pause(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
            func post(_ type: CGEventType, _ point: NSPoint) {
                let height = CGDisplayBounds(CGMainDisplayID()).height
                let button: CGMouseButton = [.rightMouseDown, .rightMouseUp].contains(type) ? .right : .left
                CGEvent(mouseEventSource: nil, mouseType: type,
                        mouseCursorPosition: CGPoint(x: point.x, y: height - point.y), mouseButton: button)?.post(tap: .cghidEventTap)
            }
            func click(_ point: NSPoint, right: Bool = false) {
                post(right ? .rightMouseDown : .leftMouseDown, point)
                pause(0.05)
                post(right ? .rightMouseUp : .leftMouseUp, point)
            }
            func move(_ point: NSPoint) { post(.mouseMoved, point) }
            func isOpen() -> Bool { main { surface.presentation.expanded } }
            func menuShown() -> Bool {
                let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
                return windows.contains {
                    ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
                        && ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 101
                }
            }
            // A scratch window of our own is the click target away from the island, so the
            // synthetic clicks never reach another app.
            let scratch = main {
                let screen = surface.screen.frame
                let window = NSWindow(contentRect: NSRect(x: screen.midX - 80, y: screen.midY - 50, width: 160, height: 100),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.level = .floating
                window.backgroundColor = .windowBackgroundColor
                window.orderFrontRegardless()
                return window
            }
            let away = main { NSPoint(x: scratch.frame.midX, y: scratch.frame.midY) }
            defer { main { scratch.orderOut(nil) } }

            let center = NSPoint(x: panel.frame.midX, y: panel.frame.maxY - panel.frame.height / 2)
            pause(1.0)
            var failed = false
            func note(_ text: String) { report.add(text) }
            func expect(_ ok: Bool, _ text: String) { note((ok ? "PASS " : "FAIL ") + text); if !ok { failed = true } }

            move(away)
            pause(1.4)
            expect(!isOpen(), "starts collapsed")
            let began = Date()
            move(center)
            var opened: TimeInterval?
            while Date().timeIntervalSince(began) < 2.5 {
                if isOpen() { opened = Date().timeIntervalSince(began); break }
                pause(0.02)
            }
            note("hover opened after \(opened.map { String(format: "%.2f", $0) } ?? "never") s")
            expect(opened != nil, "hovering the island opens it")
            pause(0.5)
            move(away)
            pause(1.4)
            expect(!isOpen(), "leaving an un-pinned island closes it")
            // Hovering opens, a click on plain content must not pin it, and leaving must still close it.
            move(center)
            while !isOpen() { pause(0.05) }
            pause(0.6)
            let body = main { NSPoint(x: panel.frame.minX + 80, y: panel.frame.midY) }
            click(body)
            pause(0.6)
            expect(isOpen() && main { !surface.panel.isKeyWindow }, "a click on the opened island does not keep keyboard focus")
            move(away)
            pause(1.4)
            expect(!isOpen(), "a hovered island still closes after a click inside it")

            do {
                main { samples.removeAll() }
                click(center)
                pause(0.9)
                let heights = main { samples }
                let settled = main { panel.frame.height }
                expect(isOpen(), "clicking the island opens it")
                expect((heights.max() ?? 0) > settled + 3 && abs(settled - (main { surface.targetFrame?.height ?? 0 })) < 1,
                       "opening overshoots then settles (peak \(Int(heights.max() ?? 0)) pt, final \(Int(settled)) pt")
                move(away)
                pause(0.9)
                expect(isOpen(), "a clicked-open island stays open when the pointer leaves")
                click(away)
                pause(1.0)
                expect(!isOpen(), "a click away from the island closes it")
            }

            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_L), keyDown: down)
                event?.flags = CGEventFlags.maskControl.union(.maskAlternate)
                event?.post(tap: .cghidEventTap)
            }
            pause(0.9)
            note(isOpen() ? "PASS Control-Option-L opens the island" : "UNVERIFIED Control-Option-L (key events need Accessibility to post)")
            if isOpen() { main { self.hide(surface) } }

            click(center, right: true)
            pause(1.0)
            let shown = menuShown()
            click(away)
            pause(0.8)
            expect(shown, "right-clicking the island shows its menu")
            expect(!menuShown(), "clicking elsewhere dismisses the menu")

            note(report.failed ? "Island interaction FAILED" : "Island interaction finished")
            FileHandle.standardOutput.write(Data((report.text + "\n").utf8))
            exit(failed ? 1 : 0)
        }
    }

    private func renderPreview() {
        let args = CommandLine.arguments
        let panel: NSWindow? = args.contains("--settings-preview") || args.contains("--focus-preview")
            ? preferencesWindow : preferredSurface?.panel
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
        let delegate = IslandDelegate(preview: args.contains("--preview") || args.contains("--check-native-display")
                                      || args.contains("--check-island-interaction"))
        app.delegate = delegate
        app.run()
    }
}
