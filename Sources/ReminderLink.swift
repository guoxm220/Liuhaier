import AppKit
import EventKit
import SwiftUI

struct ReminderList: Identifiable {
    let id: String
    let title: String
}

struct ReminderTask: Identifiable {
    let id: String
    let title: String
    let completed: Bool
    let due: Date?
    let importedLocalID: UUID?
    var focusTask: FocusTask {
        if let importedLocalID { return FocusTask(id: "local:\(importedLocalID)", title: title) }
        return FocusTask(id: "reminder:\(id)", title: title)
    }
}

@MainActor final class ReminderLink: ObservableObject {
    @Published private(set) var lists: [ReminderList] = []
    @Published private(set) var items: [ReminderTask] = []
    @Published private(set) var access: EKAuthorizationStatus = .notDetermined
    @Published private(set) var message = ""
    @Published private(set) var busy = false
    @Published private(set) var importResult = ""
    @Published var selectedID: String = "" {
        didSet {
            guard oldValue != selectedID else { return }
            defaults?.set(selectedID, forKey: "reminders.list")
            items = []
            importResult = ""
            refresh()
        }
    }

    private let store = EKEventStore()
    private let defaults: UserDefaults?
    private var change: NSObjectProtocol?
    private var pending: UUID?
    private var request: Any?
    private var refreshingLists = false

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        guard defaults != nil else { return }
        selectedID = defaults?.string(forKey: "reminders.list") ?? ""
        access = EKEventStore.authorizationStatus(for: .reminder)
        change = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        if access == .fullAccess, !selectedID.isEmpty { refresh() }
    }

    deinit {
        if let change { NotificationCenter.default.removeObserver(change) }
    }

    var authorized: Bool { access == .fullAccess }
    var linked: Bool { authorized && lists.contains { $0.id == selectedID } }

    func connect() {
        guard defaults != nil else { return }
        access = EKEventStore.authorizationStatus(for: .reminder)
        if authorized { refresh(); return }
        if access == .denied || access == .restricted {
            message = "请在系统设置的「隐私与安全性 → 提醒事项」允许刘海儿访问。"
            return
        }
        busy = true
        Task {
            defer { if pending == nil { busy = false } }
            do {
                let granted = try await store.requestFullAccessToReminders()
                access = EKEventStore.authorizationStatus(for: .reminder)
                if granted { refresh() }
                else { message = "未获得提醒事项访问权限，本地待办仍可使用。" }
            } catch { message = "无法请求提醒事项权限：\(error.localizedDescription)" }
        }
    }

    func refresh() {
        guard defaults != nil, !refreshingLists else { return }
        if let request { store.cancelFetchRequest(request) }
        request = nil; pending = nil; busy = false
        access = EKEventStore.authorizationStatus(for: .reminder)
        guard authorized else { lists = []; items = []; return }
        refreshingLists = true
        let calendars = store.calendars(for: .reminder).filter(\.allowsContentModifications)
        lists = calendars.map { ReminderList(id: $0.calendarIdentifier, title: $0.title) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        refreshingLists = false
        guard let calendar = calendars.first(where: { $0.calendarIdentifier == selectedID }) else {
            items = []
            message = selectedID.isEmpty ? "" : "找不到原清单，请重新选择。"
            return
        }
        let token = UUID()
        pending = token; busy = true
        request = store.fetchReminders(matching: store.predicateForReminders(in: [calendar])) { [weak self] rows in
            let viewItems = rows?.map { ReminderTask(id: $0.calendarItemIdentifier, title: $0.title ?? "未命名提醒",
                                                    completed: $0.isCompleted, due: $0.dueDateComponents?.date,
                                                    importedLocalID: $0.url?.scheme == "liuhaier" && $0.url?.host == "todo"
                                                        ? $0.url.flatMap { UUID(uuidString: $0.lastPathComponent) } : nil) }
            Task { @MainActor in
                guard let self, self.pending == token else { return }
                self.request = nil; self.pending = nil; self.busy = false
                guard let viewItems else {
                    self.message = "无法载入清单，请刷新后重试。"
                    return
                }
                self.items = viewItems.sorted {
                    if $0.completed != $1.completed { return !$0.completed }
                    if $0.due != $1.due { return ($0.due ?? .distantFuture) < ($1.due ?? .distantFuture) }
                    return $0.title.localizedStandardCompare($1.title) == .orderedAscending
                }
                self.message = ""
            }
        }
    }

    @discardableResult func add(_ title: String) -> Bool {
        guard linked, let calendar = store.calendar(withIdentifier: selectedID) else { return false }
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.calendar = calendar
        return changeStore { try store.save(reminder, commit: true) }
    }

    func importLocal(_ todos: [Todo]) {
        guard linked, !busy, let calendar = store.calendar(withIdentifier: selectedID) else { return }
        let alreadyImported = Set(items.compactMap(\.importedLocalID))
        let candidates = todos.filter { !alreadyImported.contains($0.id) }
        guard !candidates.isEmpty else { importResult = "没有新的本地待办可导入。"; return }
        do {
            for todo in candidates {
                let reminder = EKReminder(eventStore: store)
                reminder.calendar = calendar
                reminder.title = todo.title
                reminder.isCompleted = todo.done
                reminder.url = URL(string: "liuhaier://todo/" + todo.id.uuidString)
                try store.save(reminder, commit: false)
            }
            try store.commit()
            importResult = "已导入 \(candidates.count) 项。"
            refresh()
        } catch {
            store.reset()
            refresh()
            importResult = "未能导入本地待办：\(error.localizedDescription)"
        }
    }

    func setCompleted(_ item: ReminderTask, _ completed: Bool) {
        guard let reminder = reminder(item) else { return }
        reminder.isCompleted = completed
        changeStore { try store.save(reminder, commit: true) }
    }

    func remove(_ item: ReminderTask) {
        guard let reminder = reminder(item) else { return }
        changeStore { try store.remove(reminder, commit: true) }
    }

    private func reminder(_ item: ReminderTask) -> EKReminder? {
        guard linked, let result = store.calendarItem(withIdentifier: item.id) as? EKReminder,
              result.calendar.calendarIdentifier == selectedID else {
            message = "提醒事项已移动或删除，请刷新清单。"
            return nil
        }
        return result
    }

    @discardableResult private func changeStore(_ action: () throws -> Void) -> Bool {
        do { try action(); refresh(); return true }
        catch { message = "未能保存到提醒事项：\(error.localizedDescription)"; return false }
    }
}

struct TaskBoard: View {
    @ObservedObject var model: IslandModel
    @ObservedObject var reminders: ReminderLink
    let openSettings: () -> Void
    let openFocus: () -> Void
    @StateObject private var state = TaskBoardState()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text("待办").font(.headline)
                Picker("待办来源", selection: $model.useReminders) {
                    Text("本地").tag(false)
                    Text("提醒事项").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 155)
                Spacer()
                Button(action: openSettings) { Image(systemName: "gearshape") }.help("待办设置")
                if model.useReminders {
                    Button { reminders.refresh() } label: { Image(systemName: "arrow.clockwise") }
                        .help("刷新提醒事项")
                }
            }
            if !model.useReminders || reminders.linked {
                HStack {
                    TextField(model.useReminders ? "添加到所选系统清单" : "新增一项本地待办", text: $model.taskDraft)
                        .textFieldStyle(.roundedBorder).onSubmit(add)
                    Button(action: add) { Image(systemName: "plus.circle.fill").font(.title3) }
                        .accessibilityLabel("添加待办")
                }
            }
            if model.useReminders && !reminders.linked {
                VStack(alignment: .leading, spacing: 6) {
                    Text("连接 macOS 提醒事项后选择一个清单。").foregroundStyle(.secondary)
                    Button("打开待办设置", action: openSettings)
                }
            } else {
                ScrollView {
                    VStack(spacing: 5) {
                        if model.useReminders {
                            // Finished reminders stay in the system list; the island lists what is left to do.
                            ForEach(reminders.items.filter { !$0.completed }) { item in
                                row(title: item.title, completed: item.completed, due: item.due,
                                    task: item.focusTask,
                                    toggle: { reminders.setCompleted(item, !item.completed) },
                                    remove: { state.pendingRemoval = item })
                            }
                        } else {
                            ForEach(model.todos) { item in
                                row(title: item.title, completed: item.done, due: nil,
                                    task: FocusTask(id: "local:\(item.id)", title: item.title),
                                    toggle: {
                                        if let index = model.todos.firstIndex(where: { $0.id == item.id }) {
                                            model.todos[index].done.toggle()
                                        }
                                    },
                                    remove: { model.todos.removeAll { $0.id == item.id } })
                            }
                        }
                    }
                }
            }
            if model.useReminders && !reminders.message.isEmpty {
                Text(reminders.message).font(.caption).foregroundStyle(.orange)
            }
        }
        .onAppear { if model.useReminders { reminders.refresh() } }
        .onChange(of: model.useReminders) { _, use in
            if use { reminders.refresh() }
        }
        .alert("从系统提醒事项删除？", isPresented: Binding(
            get: { state.pendingRemoval != nil }, set: { if !$0 { state.pendingRemoval = nil } }
        )) {
            Button("删除", role: .destructive) {
                if let item = state.pendingRemoval { reminders.remove(item) }
                state.pendingRemoval = nil
            }
            Button("取消", role: .cancel) { state.pendingRemoval = nil }
        } message: {
            Text(state.pendingRemoval?.title ?? "")
        }
    }

    private func add() {
        let title = model.taskDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        if model.useReminders {
            if reminders.add(title) { model.taskDraft = "" }
        } else {
            model.todos.append(Todo(title: title)); model.taskDraft = ""
        }
    }

    private func row(title: String, completed: Bool, due: Date?, task: FocusTask,
                     toggle: @escaping () -> Void, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 9) {
            Button(action: toggle) {
                Image(systemName: completed ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(completed ? .mint : .secondary)
            }.accessibilityLabel(completed ? "标记未完成" : "标记完成")
            Text(title).strikethrough(completed).lineLimit(1)
            if let due { Text(due.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary) }
            Spacer()
            if !completed {
                Button {
                    model.focus.selectTask(task)
                    openFocus()
                } label: { Image(systemName: "timer") }
                    .help(model.focus.run.hasStarted ? "打开当前专注" : "为此待办专注")
            }
            Button(action: remove) { Image(systemName: "xmark").foregroundStyle(.secondary) }
                .accessibilityLabel("移除待办")
        }.padding(.vertical, 3)
    }
}

final class TaskBoardState: ObservableObject {
    @Published var pendingRemoval: ReminderTask?
}

struct ReminderPreferences: View {
    @ObservedObject var reminders: ReminderLink
    @ObservedObject var model: IslandModel
    @StateObject private var importState = ImportState()
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("选定的系统清单就是同步的数据来源。在刘海儿新增、勾选或删除，系统也会更新。")
                .foregroundStyle(.secondary)
            if reminders.authorized {
                Picker("同步清单", selection: $reminders.selectedID) {
                    Text("不连接清单").tag("")
                    if !reminders.selectedID.isEmpty && !reminders.lists.contains(where: { $0.id == reminders.selectedID }) {
                        Text("原清单不可用").tag(reminders.selectedID)
                    }
                    ForEach(reminders.lists) { Text($0.title).tag($0.id) }
                }
                Toggle("默认打开系统提醒事项", isOn: $model.useReminders).disabled(!reminders.linked)
                if reminders.linked {
                    Button("导入现有本地待办…") { importState.confirm = true }
                        .disabled(model.todos.isEmpty || reminders.busy)
                    if !reminders.importResult.isEmpty { Text(reminders.importResult).font(.caption).foregroundStyle(.secondary) }
                }
                HStack {
                    Button("刷新清单") { reminders.refresh() }
                    Button("打开提醒事项") {
                        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.reminders") {
                            NSWorkspace.shared.open(app)
                        }
                    }
                }
            } else {
                Button(reminders.busy ? "等待系统授权…" : "连接提醒事项") { reminders.connect() }
                    .disabled(reminders.busy)
                if reminders.access == .denied || reminders.access == .restricted {
                    Button("打开隐私设置") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
            if !reminders.message.isEmpty { Text(reminders.message).font(.caption).foregroundStyle(.orange) }
            Text("原有本地待办会保留在「本地」来源中。").font(.caption).foregroundStyle(.secondary)
        }.onAppear { reminders.refresh() }
            .alert("导入到所选清单？", isPresented: $importState.confirm) {
                Button("导入") { reminders.importLocal(model.todos) }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会复制尚未导入的本地待办，保留其完成状态和本地副本。")
            }
    }
}

final class ImportState: ObservableObject {
    @Published var confirm = false
}
