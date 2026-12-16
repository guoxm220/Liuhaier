import AppKit
import SwiftUI
import IOKit.ps

enum PreferencesPage: String, CaseIterable {
    case general = "通用", home = "主页", focus = "专注", tasks = "待办", agents = "Agent"
    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .home: return "rectangle.topthird.inset.filled"
        case .focus: return "timer"
        case .tasks: return "checklist"
        case .agents: return "chevron.left.forwardslash.chevron.right"
        }
    }
}

@MainActor final class PreferencesState: ObservableObject {
    @Published var page = PreferencesPage.general { didSet { onPageChange?(page) } }
    @Published var leadingSlot = true
    /// 0 shows the focus statistics, 1 the timer settings.
    @Published var focusPanel = 0 { didSet { onPageChange?(page) } }
    var onPageChange: ((PreferencesPage) -> Void)?
}

enum CompactWidget: String, CaseIterable, Identifiable {
    case empty, brand, clock, date, weekday, lunar, day, week, month, quarter, year, battery, timer, codex, glm
    var id: Self { self }

    static let groups: [(String, [Self])] = [
        ("时间日期", [.clock, .date, .weekday, .lunar, .day, .week, .month, .quarter, .year]),
        ("系统与工具", [.battery, .timer, .brand, .empty]),
        ("Agent", [.codex, .glm])
    ]

    var label: String {
        switch self {
        case .empty: return "留空"
        case .brand: return "应用标记"
        case .clock: return "时钟"
        case .date: return "日期"
        case .weekday: return "星期"
        case .lunar: return "农历"
        case .day: return "日进度"
        case .week: return "周进度"
        case .month: return "月进度"
        case .quarter: return "季度进度"
        case .year: return "年进度"
        case .battery: return "电量"
        case .timer: return "番茄钟"
        case .codex: return "Codex 5 小时"
        case .glm: return "智谱 GLM 5 小时"
        }
    }

    var provider: QuotaProvider? {
        switch self {
        case .codex: return .codex
        case .glm: return .glm
        default: return nil
        }
    }

    func accent(saturation: Double) -> Color {
        switch self {
        case .codex: return QuotaProvider.codex.accent(saturation: saturation)
        case .glm: return QuotaProvider.glm.accent(saturation: saturation)
        case .month: return IslandPalette.tint(0.34, 0.69, 1, saturation: saturation)
        case .year: return IslandPalette.tint(0.73, 0.54, 1, saturation: saturation)
        case .week, .battery: return IslandPalette.tint(0.49, 0.91, 0.65, saturation: saturation)
        default: return IslandPalette.tint(1, 0.65, 0.30, saturation: saturation)
        }
    }

    func progress(at date: Date, calendar: Calendar = .current) -> Double? {
        let component: Calendar.Component
        switch self {
        case .day: component = .day
        case .week: component = .weekOfYear
        case .month: component = .month
        case .quarter:
            let month = calendar.component(.month, from: date)
            var parts = calendar.dateComponents([.year, .month], from: date)
            parts.month = (month - 1) / 3 * 3 + 1
            guard let start = calendar.date(from: parts),
                  let end = calendar.date(byAdding: .month, value: 3, to: start) else { return nil }
            return min(1, max(0, date.timeIntervalSince(start) / end.timeIntervalSince(start)))
        case .year: component = .year
        default: return nil
        }
        guard let period = calendar.dateInterval(of: component, for: date), period.duration > 0 else { return nil }
        return min(1, max(0, date.timeIntervalSince(period.start) / period.duration))
    }

    static func batteryPercent() -> Int? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [AnyObject] else { return nil }
        for source in sources {
            guard let row = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  row[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = row[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = row[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            return min(100, max(0, Int((100 * Double(current) / Double(maximum)).rounded())))
        }
        return nil
    }
}

struct CompactContent: View {
    let widget: CompactWidget
    @ObservedObject var model: IslandModel
    @ObservedObject var focus: FocusStore

    var body: some View {
        Group {
            if let progress = widget.progress(at: model.now) {
                VStack(spacing: 2) {
                    Text("\(Int(progress * 100))%")
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.23))
                        Capsule().fill(widget.accent(saturation: model.saturation)).frame(width: 32 * progress)
                    }.frame(width: 32, height: 3)
                }
            } else {
                switch widget {
                case .empty: Color.clear.frame(width: 1, height: 1)
                case .brand: Image(systemName: "circle.lefthalf.filled").resizable().scaledToFit().frame(width: 12, height: 12).foregroundStyle(widget.accent(saturation: model.saturation))
                case .clock: Text(model.now.formatted(.dateTime.hour().minute()))
                case .date: Text(model.now.formatted(.dateTime.month(.twoDigits).day(.twoDigits)))
                case .weekday: Text(model.now.formatted(.dateTime.weekday(.abbreviated)))
                case .lunar:
                    let calendar = Calendar(identifier: .chinese)
                    let month = calendar.component(.month, from: model.now)
                    let day = calendar.component(.day, from: model.now)
                    Text("\(month)/\(day)")
                case .battery:
                    Label(model.battery.map { "\($0)%" } ?? "—", systemImage: "battery.75percent")
                        .foregroundStyle(widget.accent(saturation: model.saturation))
                case .timer: Text(focus.timerText(at: model.now)).foregroundStyle(widget.accent(saturation: model.saturation))
                case .codex, .glm:
                    if let provider = widget.provider {
                        let value = model.limits[provider]?.fiveHourLimit?.remaining
                        HStack(spacing: 3) {
                            AgentIcon(provider: provider, size: 15, saturation: model.saturation)
                            Text(value.map { "\($0)%" } ?? "—")
                        }.foregroundStyle(widget.accent(saturation: model.saturation))
                            .accessibilityLabel("\(widget.label)剩余\(value.map { "\($0)%" } ?? "暂无")")
                    }
                default: EmptyView()
                }
            }
        }
        .font(.system(size: 11, weight: .semibold, design: .rounded))
        .monospacedDigit().lineLimit(1)
    }
}

struct CompactLayout: View {
    @ObservedObject var model: IslandModel
    var physicalNotch: Bool

    var body: some View {
        HStack {
            CompactContent(widget: model.leadingWidget, model: model, focus: model.focus).frame(width: 64)
            Spacer(minLength: 0)
            CompactContent(widget: model.trailingWidget, model: model, focus: model.focus).frame(width: 64)
        }
        .padding(.horizontal, physicalNotch ? 11 : 23)
    }
}

struct PreferencesView: View {
    @ObservedObject var model: IslandModel
    @ObservedObject var state: PreferencesState
    @StateObject private var focusState = FocusViewState()

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 5)

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(PreferencesPage.allCases, id: \.self) { page in
                    Button { state.page = page } label: {
                        HStack(spacing: 7) {
                            Image(systemName: page.icon)
                                .resizable().scaledToFit().frame(width: 15, height: 15)
                                .frame(width: 20, height: 20)
                                .foregroundStyle(state.page == page ? Color.accentColor : .secondary)
                            Text(page.rawValue).lineLimit(1).fixedSize()
                        }
                            .font(.system(size: 13, weight: state.page == page ? .semibold : .medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(state.page == page ? Color.accentColor.opacity(0.15) : .clear,
                                        in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityAddTraits(state.page == page ? .isSelected : [])
                }
                Spacer()
            }
            .padding(12).frame(width: 144)
            .background(Color(nsColor: .controlBackgroundColor))
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Text(state.page.rawValue).font(.system(size: 22, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                ScrollView {
                    VStack(alignment: .leading, spacing: 15) {
                        switch state.page {
                        case .general: general
                        case .home: home
                        case .focus:
                            Picker("专注页面", selection: $state.focusPanel) {
                                Text("统计").tag(0)
                                Text("节奏与提醒").tag(1)
                            }.labelsHidden().pickerStyle(.segmented).frame(width: 218)
                            if state.focusPanel == 0 {
                                FocusDashboard(model: model, focus: model.focus,
                                               reminders: model.reminders, state: focusState)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            } else {
                                FocusPreferences(focus: model.focus)
                            }
                        case .tasks: ReminderPreferences(reminders: model.reminders, model: model)
                        case .agents: agents
                        }
                    }
                    .padding(.horizontal, 4).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }.padding(20)
        }.frame(minWidth: state.page == .focus && state.focusPanel == 0 ? 884 : 674,
                minHeight: state.page == .focus && state.focusPanel == 0 ? 640 : 530)
            .background(Color(nsColor: .windowBackgroundColor))
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 10) {
            DisplayPreferences(model: model)
            Divider()
            Toggle("鼠标悬停时展开", isOn: $model.hover)
            LabeledContent("饱和度") {
                HStack(spacing: 10) {
                    Slider(value: $model.saturation, in: 0...1.6, step: 0.05)
                        .accessibilityLabel("饱和度").frame(maxWidth: 225)
                    Text("\(Int((model.saturation * 100).rounded()))%")
                        .monospacedDigit().frame(width: 40, alignment: .trailing)
                    Button("恢复默认") { model.saturation = 1 }
                }
            }
            HStack(spacing: 12) {
                LiquidQuotaTile(provider: .codex, remaining: 72, saturation: model.saturation, side: 56)
                LiquidQuotaTile(provider: .glm, remaining: 54, saturation: model.saturation, side: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text("外观预览").font(.subheadline.weight(.semibold))
                    Text("调整岛体内容的颜色浓淡").font(.caption).foregroundStyle(.secondary)
                }.padding(.leading, 4)
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.black, in: RoundedRectangle(cornerRadius: 14))
                .foregroundStyle(.white)
                .accessibilityHidden(true)
        }
    }

    private var selectedWidget: CompactWidget {
        state.leadingSlot ? model.leadingWidget : model.trailingWidget
    }

    private var home: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("选择刘海收起时左右两侧显示的内容。").foregroundStyle(.secondary)
            Picker("编辑位置", selection: $state.leadingSlot) {
                Text("左侧").tag(true)
                Text("右侧").tag(false)
            }.pickerStyle(.segmented).frame(width: 218)
            HStack(spacing: 20) {
                CompactContent(widget: model.leadingWidget, model: model, focus: model.focus).frame(width: 65)
                Capsule().fill(.white.opacity(0.15)).frame(width: 48, height: 5)
                CompactContent(widget: model.trailingWidget, model: model, focus: model.focus).frame(width: 65)
            }.frame(height: 36).padding(.horizontal, 12)
                .foregroundStyle(.white).background(.black, in: Capsule())
                
                .accessibilityLabel("收起状态预览")
            ForEach(CompactWidget.groups.indices, id: \.self) { index in
                let group = CompactWidget.groups[index]
                VStack(alignment: .leading, spacing: 6) {
                    Text(group.0).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    LazyVGrid(columns: columns, spacing: 7) {
                        ForEach(group.1) { widget in
                            Button {
                                if state.leadingSlot { model.leadingWidget = widget }
                                else { model.trailingWidget = widget }
                                if let provider = widget.provider { model.refresh(provider) }
                            } label: {
                                VStack(spacing: 5) {
                                    CompactContent(widget: widget, model: model, focus: model.focus)
                                        .frame(maxWidth: .infinity).frame(height: 32)
                                        .foregroundStyle(.white)
                                        .background(.black, in: Capsule())
                                        .overlay {
                                            if selectedWidget == widget {
                                                Capsule().strokeBorder(Color.accentColor, lineWidth: 2)
                                            }
                                        }
                                        
                                    Text(widget.label).font(.system(size: 11)).lineLimit(1)
                                        .foregroundStyle(selectedWidget == widget ? Color.accentColor : .secondary)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel(widget.label)
                                .accessibilityAddTraits(selectedWidget == widget ? .isSelected : [])
                        }
                    }
                }
            }
        }
    }

    private var agents: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("启用 Codex 额度查询", isOn: $model.codexEnabled)
                    Text(codexStatus).font(.callout).foregroundStyle(.secondary)
                    HStack {
                        if model.codexLoginRunning {
                            Button("取消登录", action: model.cancelCodexLogin)
                        } else {
                            Button(model.checked[.codex] == nil ? "用 ChatGPT 登录" : "切换登录账户") { model.startCodexLogin() }
                                .disabled(!model.codexEnabled || QuotaService.codexExecutable() == nil)
                        }
                        refresh(.codex)
                    }
                }.padding(5).frame(maxWidth: .infinity, alignment: .leading)
            } label: { agentLabel(.codex) }
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("启用智谱 GLM 额度查询", isOn: $model.glmEnabled)
                    Text(model.glmCredential.rawValue).font(.callout).foregroundStyle(.secondary)
                    SecureField("个人 Coding Plan API Key", text: $model.key)
                        .textFieldStyle(.roundedBorder).disabled(model.savingKey)
                    if !model.key.isEmpty {
                        Text("未保存的输入会在本次运行中保留。").font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button(model.savingKey ? "正在处理…" : "保存密钥") { model.updateKey() }
                            .disabled(model.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.savingKey)
                        Button("清除输入") { model.key = "" }.disabled(model.key.isEmpty || model.savingKey)
                        Button("移除已保存密钥") { model.updateKey(remove: true) }
                            .disabled(model.glmCredential != .saved || model.savingKey)
                    }
                    refresh(.glm)
                    if !model.keyError.isEmpty { Text(model.keyError).font(.caption).foregroundStyle(.orange) }
                }.padding(5).frame(maxWidth: .infinity, alignment: .leading)
            } label: { agentLabel(.glm) }
        }
        .onAppear {
            if model.checked[.codex] == nil { model.refresh(.codex) }
        }
    }

    private func agentLabel(_ provider: QuotaProvider) -> some View {
        HStack(spacing: 6) {
            AgentIcon(provider: provider, size: 20, saturation: model.saturation)
            Text(provider.rawValue)
        }
    }

    private var codexStatus: String {
        if QuotaService.codexExecutable() == nil { return "未找到 Codex CLI" }
        if !model.codexLoginMessage.isEmpty { return model.codexLoginMessage }
        return model.checked[.codex] == nil ? "使用本机 Codex CLI 的 ChatGPT 登录" : "当前登录可读取额度"
    }

    private func refresh(_ provider: QuotaProvider) -> some View {
        HStack {
            Button(model.loading.contains(provider) ? "查询中…" : "刷新额度") { model.refresh(provider, force: true) }
                .disabled(!model.isEnabled(provider) || model.loading.contains(provider)
                          || model.isCooling(provider) || (provider == .codex && model.codexLoginRunning))
            if let error = model.errors[provider] {
                Text(error).font(.caption).foregroundStyle(.orange)
            } else if let checked = model.checked[provider] {
                Text("更新于 \(checked.formatted(date: .omitted, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let retry = model.retryAt[provider] {
                Text("\(retry.formatted(date: .omitted, time: .shortened)) 后可重试")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
