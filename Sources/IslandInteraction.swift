import AppKit
import Carbon.HIToolbox

/// Moves a panel between two sizes with a spring on height and an ease-out on width,
/// keeping the top edge and centre fixed so the island appears to grow out of the notch.
@MainActor final class IslandMorph {
    private var timer: Timer?
    private var origin = NSRect.zero
    private var target = NSRect.zero
    private var began = Date.now

    func run(from: NSRect, to: NSRect, in panel: NSPanel) {
        cancel()
        origin = from
        target = to
        began = .now
        guard from != to else { panel.setFrame(to, display: true); return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self, weak panel] _ in
            MainActor.assumeIsolated { self?.step(panel) }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
    }

    private func step(_ panel: NSPanel?) {
        guard let panel else { return cancel() }
        let elapsed = Date().timeIntervalSince(began)
        let growing = target.height >= origin.height
        let width = origin.width + (target.width - origin.width) * Self.ease(min(1, elapsed / 0.32))
        let height = origin.height + (target.height - origin.height) * Self.curve(min(1, elapsed / 0.48), bouncing: growing)
        panel.setFrame(NSRect(x: target.midX - width / 2, y: target.maxY - height, width: width, height: height), display: true)
        if elapsed >= 0.48 {
            panel.setFrame(target, display: true)
            cancel()
        }
    }

    static func ease(_ t: Double) -> Double { 1 - pow(1 - t, 3) }

    /// Opening overshoots by about a sixth and settles; closing never dips under the notch.
    /// Responses follow CodeIsland's NotchAnimationMetrics (open 0.42 s, close 0.38 s).
    static func curve(_ t: Double, bouncing: Bool) -> Double {
        bouncing ? 1 - exp(-6 * t) * cos(9 * t) : 1 - exp(-8 * t) * (1 + 8 * t)
    }
}

/// A system-wide shortcut registered with Carbon, which needs no accessibility permission.
@MainActor final class IslandHotKey {
    private static var nextID: UInt32 = 1
    private static var actions: [UInt32: () -> Void] = [:]
    private static var handler: EventHandlerRef?
    private static let signature = OSType(0x4C48_4152) // "LHAR"

    init?(key: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        guard Self.installHandler() else { return nil }
        let id = Self.nextID
        Self.nextID += 1
        Self.actions[id] = action
        var reference: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        guard RegisterEventHotKey(key, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &reference) == noErr else {
            Self.actions[id] = nil
            return nil
        }
    }

    /// Control-Option-L.
    convenience init?(toggle action: @escaping () -> Void) {
        self.init(key: UInt32(kVK_ANSI_L), modifiers: UInt32(controlKey | optionKey), action: action)
    }

    private static func installHandler() -> Bool {
        if handler != nil { return true }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        // Carbon delivers hot key events on the main thread.
        let callback: EventHandlerUPP = { _, event, _ in
            var pressed = EventHotKeyID()
            guard let event,
                  GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(0x686B_6964), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &pressed) == noErr else { return noErr } // typeEventHotKeyID
            MainActor.assumeIsolated { IslandHotKey.actions[pressed.id]?() }
            return noErr
        }
        return InstallEventHandler(GetApplicationEventTarget(), callback, 1, &type, nil, &handler) == noErr
    }
}

/// Notices clicks that begin and end away from the island by sampling the mouse buttons.
/// `NSEvent.pressedMouseButtons` needs no permission, unlike global event monitors.
struct ClickWatch {
    private var wasPressed = false
    private var pressPoint: NSPoint?

    /// Returns where a click started when one that began outside the island has just ended.
    mutating func release(pressed: Bool, pointer: NSPoint, inside: (NSPoint) -> Bool) -> NSPoint? {
        defer { wasPressed = pressed }
        if pressed {
            if !wasPressed { pressPoint = pointer }
            return nil
        }
        guard wasPressed, let start = pressPoint else { return nil }
        pressPoint = nil
        return inside(start) ? nil : start
    }
}

/// Collects self-check lines from a background thread while the main thread runs the island.
final class InteractionReport: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ text: String) { lock.lock(); lines.append(text); lock.unlock() }

    var failed: Bool { lock.lock(); defer { lock.unlock() }; return lines.contains { $0.hasPrefix("FAIL") } }
    var text: String { lock.lock(); defer { lock.unlock() }; return lines.joined(separator: "\n") }
}
