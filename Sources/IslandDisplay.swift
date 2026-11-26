import AppKit
import CoreGraphics
import SwiftUI

enum DisplayPolicy: String, Codable, CaseIterable {
    case builtIn = "仅内建屏", main = "仅主屏", all = "所有屏幕"
}

enum IslandBackground: String, Codable, CaseIterable {
    case black = "纯黑色", frost = "毛玻璃", glass = "液态玻璃", simulated = "仿液态"
}

struct DisplayOptions: Codable, Equatable {
    var policy = DisplayPolicy.main
    var movable = false
    var hideIdle = false
    var hideFullscreen = true
    var style = IslandBackground.black
    var width = 0.0
    var height = 0.0
    var offsets: [String: Double] = [:]
}

@MainActor final class IslandPresentation: ObservableObject {
    @Published var expanded = false
    @Published var locked = false
    @Published var page = IslandPage.home
}

struct DisplayPreferences: View {
    @ObservedObject var model: IslandModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("显示", systemImage: "display").font(.headline)
                Spacer()
                Button("重置显示") { model.display = DisplayOptions() }
                    .disabled(model.display == DisplayOptions())
            }
            Text("灵动岛显示策略").font(.subheadline.weight(.semibold))
            Picker("显示策略", selection: $model.display.policy) {
                ForEach(DisplayPolicy.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented)
            Toggle("允许水平拖动", isOn: $model.display.movable)
                .help("拖动展开岛顶栏的横线。位置按屏幕保存。")
            Toggle("空闲时隐藏", isOn: $model.display.hideIdle)
                .help("收起且计时未运行时，10 秒后隐藏。将鼠标移回原位置可恢复。")
            Toggle("全屏时隐藏", isOn: $model.display.hideFullscreen)
                .help("只隐藏被全屏应用占用的屏幕上的岛。")
            Divider()
            Text("背景样式").font(.subheadline.weight(.semibold))
            HStack(spacing: 7) {
                ForEach(IslandBackground.allCases, id: \.self) { style in
                    Button { model.display.style = style } label: {
                        VStack(spacing: 5) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(LinearGradient(colors: [.indigo, .teal, .black], startPoint: .topLeading, endPoint: .bottomTrailing))
                                IslandShape().fill(swatch(style)).frame(width: 68, height: 24)
                                if style == .glass || style == .simulated {
                                    IslandShape().stroke(.white.opacity(style == .glass ? 0.5 : 0.24), lineWidth: 0.6)
                                        .frame(width: 68, height: 24)
                                }
                                Capsule().fill(.white.opacity(0.75)).frame(width: 20, height: 3)
                            }.frame(height: 42)
                                .overlay {
                                    if style == model.display.style {
                                        RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor, lineWidth: 2)
                                    }
                                }
                            Text(style.rawValue).font(.caption).lineLimit(1)
                        }
                    }.buttonStyle(.plain).accessibilityLabel(style.rawValue)
                        .accessibilityAddTraits(style == model.display.style ? .isSelected : [])
                }
            }
            if model.display.style == .glass {
                if #unavailable(macOS 26.0) { Text("当前系统使用仿液态样式。").font(.caption).foregroundStyle(.secondary) }
            }
            adjustment("灵动岛宽度调整", value: $model.display.width, range: -32...160)
            adjustment("灵动岛高度调整", value: $model.display.height, range: -6...100)
        }
    }

    private func swatch(_ style: IslandBackground) -> LinearGradient {
        let colors: [Color]
        switch style {
        case .black: colors = [.black, .black]
        case .frost: colors = [.gray.opacity(0.9), .black.opacity(0.68)]
        case .glass: colors = [.white.opacity(0.48), .black.opacity(0.38)]
        case .simulated: colors = [.white.opacity(0.25), .black.opacity(0.78)]
        }
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private func adjustment(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue)) pt").monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: 1).accessibilityLabel(title)
        }
    }
}

struct IslandBackdrop: View {
    let style: IslandBackground
    var body: some View {
        let shape = IslandShape()
        switch style {
        case .black:
            shape.fill(.black)
        case .frost:
            VisualEffect(material: .hudWindow).clipShape(shape)
                .overlay { shape.fill(.black.opacity(0.38)) }
        case .glass:
            if #available(macOS 26.0, *) {
                shape.fill(.black.opacity(0.30))
                    .glassEffect(.regular.tint(.black.opacity(0.62)), in: shape)
            } else { simulated(shape) }
        case .simulated:
            simulated(shape)
        }
    }

    private func simulated(_ shape: IslandShape) -> some View {
        VisualEffect(material: .popover).clipShape(shape)
            .overlay { shape.fill(.linearGradient(colors: [.black.opacity(0.46), .black.opacity(0.78)],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing)) }
            .overlay(alignment: .top) {
                Capsule().fill(.white.opacity(0.16)).frame(height: 1).padding(.horizontal, 15)
            }
    }
}

private struct VisualEffect: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.state = .active
        view.material = material
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) { view.material = material }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

@MainActor final class IslandSurface {
    let panel: IslandPanel
    let presentation = IslandPresentation()
    var screen: NSScreen
    var pointerEntered: Date?
    var pointerLeft: Date?
    var closedAt = Date.now
    var explicit = false
    var waitForExit = false
    var wasExpanded = false
    var page = IslandPage.home
    var targetFrame: NSRect?
    var dragOrigin: Double?
    var usingNotch: Bool
    let morph = IslandMorph()

    init(screen: NSScreen, preview: Bool, hideFullscreen: Bool) {
        self.screen = screen
        usingNotch = !preview && screen.safeAreaInsets.top > 0
        panel = IslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = "刘海儿 · " + screen.localizedName
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.level = .statusBar
        setFullscreenPolicy(hideFullscreen)
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.becomesKeyOnlyIfNeeded = true
    }

    /// Typing in a note or text field keeps the island open while the pointer wanders off.
    var isEditingText: Bool { panel.firstResponder is NSTextView }

    func setFullscreenPolicy(_ hidden: Bool) {
        let behavior: NSWindow.CollectionBehavior = hidden ? [.canJoinAllSpaces, .stationary]
            : [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        if panel.collectionBehavior != behavior { panel.collectionBehavior = behavior }
    }

    func frame(options: DisplayOptions) -> NSRect {
        let notchWidth = screen.auxiliaryTopLeftArea.flatMap { left in
            screen.auxiliaryTopRightArea.map { $0.minX - left.maxX }
        } ?? 186
        return DisplayGeometry.frame(screen: screen.frame, visibleHeight: screen.visibleFrame.height,
                                     notchWidth: usingNotch ? notchWidth : nil,
                                     notchHeight: usingNotch ? screen.safeAreaInsets.top : 0,
                                     expanded: presentation.expanded, page: presentation.page,
                                     displayID: screen.displayID, options: options)
    }
}

enum DisplayGeometry {
    static func frame(screen: CGRect, visibleHeight: CGFloat, notchWidth: CGFloat?, notchHeight: CGFloat,
                      expanded: Bool, page: IslandPage, displayID: CGDirectDisplayID,
                      options: DisplayOptions) -> CGRect {
        let compactBase = notchWidth.map { max(336, $0 + 158) } ?? 238
        let compactWidth = max(notchWidth.map { $0 + 149 } ?? 208, compactBase + options.width * 0.35)
        let pageWidth: CGFloat = page == .home ? 744 : 620
        let expandedWidth = max(pageWidth, (notchWidth ?? 186) + 408) + options.width
        let width = min(max(200, expanded ? expandedWidth : compactWidth), screen.width - 14)
        let height: CGFloat
        if expanded {
            // 149 is the home panel's natural height; a smaller target is pushed back out by the content.
            let base: CGFloat = page == .home ? max(149, 149 + options.height)
                : page == .usage ? 311 + options.height : 269 + options.height
            height = min(visibleHeight, base + (notchWidth != nil ? 18 : 0))
        } else {
            let base = notchWidth != nil ? max(31, notchHeight) : 28
            height = max(notchWidth != nil ? notchHeight : 24, base + min(18, options.height / 5))
        }
        let offset = options.movable ? options.offsets[String(displayID)] ?? 0 : 0
        let left = min(screen.maxX - width, max(screen.minX, screen.midX - width / 2 + offset))
        return CGRect(x: left, y: screen.maxY - height, width: width, height: height)
    }

    static func targetIDs(_ policy: DisplayPolicy, screens: [(id: CGDirectDisplayID, builtIn: Bool)],
                          main: CGDirectDisplayID) -> Set<CGDirectDisplayID> {
        switch policy {
        case .builtIn: return Set(screens.filter(\.builtIn).map(\.id))
        case .main: return Set(screens.filter { $0.id == main }.map(\.id))
        case .all: return Set(screens.map(\.id))
        }
    }

    static func coversScreen(_ frame: CGRect, screen: CGRect) -> Bool {
        abs(frame.minX - screen.minX) <= 2 && abs(frame.minY - screen.minY) <= 2
            && abs(frame.width - screen.width) <= 2 && abs(frame.height - screen.height) <= 2
    }
}

enum FullscreenDisplays {
    static func detect(_ screens: [NSScreen], excludingPID: Int32? = ProcessInfo.processInfo.processIdentifier) -> Set<CGDirectDisplayID> {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return [] }
        let candidates = windows.compactMap { row -> CGRect? in
            guard (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != excludingPID,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any] else { return nil }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)
        }
        return Set(screens.compactMap { screen in
            let reference = CGDisplayBounds(screen.displayID)
            guard candidates.contains(where: { frame in
                DisplayGeometry.coversScreen(frame, screen: reference)
            }) else { return nil }
            return screen.displayID
        })
    }
}
