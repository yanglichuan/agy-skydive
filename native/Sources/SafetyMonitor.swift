import Foundation
import ApplicationServices
import CoreGraphics

/// Implements Skydive's safety invariants:
/// 1. "Your Mouse Wins" — physical user mouse/keyboard input instantly preempts any running AI batch.
/// 2. Double-Esc Emergency Kill Switch — pressing Escape twice within `doubleEscMs` halts and locks actions.
/// 3. Destructive Action Gate — flags high-risk UI targets or hotkeys before execution.
final class SafetyMonitor {
    private let lock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapThread: Thread?

    private(set) var tapActive: Bool = false
    private var isExecutingBatch: Bool = false
    private var interruptedByUser: Bool = false
    private var interruptReason: String? = nil
    private var emergencyStopped: Bool = false

    private var lastEscTimeMs: Double = 0
    private var batchStartMousePos: CGPoint = .zero
    private var lastSyntheticMousePos: CGPoint = .zero
    private var lastSyntheticTimeMs: Double = 0

    var mouseTakeoverPx: Double = 14.0
    var doubleEscMs: Int = 900

    var onUserTakeover: ((String) -> Void)?
    var onEmergencyStop: (() -> Void)?
    var onVoiceHotkey: (() -> Void)?
    var onSingleEsc: (() -> Void)?

    // High-risk keywords for Skydive destructive action confirmation gate
    private let destructiveKeywords: [String] = [
        "delete", "remove permanently", "erase", "empty trash", "format",
        "destroy", "reset all", "factory reset", "wipe", "uninstall",
        "purchase", "buy now", "pay now", "place order", "checkout", "confirm payment",
        "send email", "send message", "publish", "submit payment", "transfer",
        "删除", "永久删除", "清空废纸篓", "格式化", "抹掉", "确认支付", "立即支付", "付款", "提交订单", "转账"
    ]

    func start() {
        guard !tapActive else { return }
        let thread = Thread { [weak self] in
            self?.runTapLoop()
        }
        thread.name = "com.antigravity.skydive.eventtap"
        thread.qualityOfService = .userInteractive
        tapThread = thread
        thread.start()
    }

    private func runTapLoop() {
        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue)

        let unmanaged = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo = userInfo else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<SafetyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                monitor.handleEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: unmanaged
        ) else {
            lock.lock()
            tapActive = false
            lock.unlock()
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        lock.lock()
        eventTap = tap
        runLoopSource = source
        tapActive = true
        lock.unlock()

        CFRunLoopRun()
    }

    private func handleEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        // Ignore our own synthetic AI events
        if event.getIntegerValueField(.eventSourceUserData) == SKYDIVE_MAGIC_USER_DATA {
            return
        }

        let t = nowMs()

        // Check Global Option+Space Voice Hotkey & Double-Esc Kill Switch
        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags

            // Option+Space (keyCode 49) toggles native voice input globally
            if keyCode == 49 && flags.contains(.maskAlternate) && !flags.contains(.maskCommand) && !flags.contains(.maskControl) {
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if !isRepeat {
                    onVoiceHotkey?()
                }
                return
            }

            if keyCode == 53 { // Escape
                var triggered = false
                lock.lock()
                if t - lastEscTimeMs <= Double(doubleEscMs) {
                    emergencyStopped = true
                    interruptedByUser = true
                    interruptReason = "double_esc_emergency_stop"
                    lastEscTimeMs = 0
                    triggered = true
                } else {
                    lastEscTimeMs = t
                }
                lock.unlock()

                if triggered {
                    onEmergencyStop?()
                    return
                } else {
                    onSingleEsc?()
                }
            }
        }

        // Check "Your Mouse Wins" physical takeover during active batch
        lock.lock()
        let active = isExecutingBatch
        let alreadyInterrupted = interruptedByUser
        let threshold = mouseTakeoverPx
        let synthTime = lastSyntheticTimeMs
        let synthPos = lastSyntheticMousePos
        let startPos = batchStartMousePos
        lock.unlock()

        guard active && !alreadyInterrupted else { return }

        var takeoverReason: String? = nil
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            takeoverReason = "physical_mouse_click"
        case .keyDown:
            takeoverReason = "physical_keyboard_input"
        case .scrollWheel:
            takeoverReason = "physical_scroll_input"
        case .mouseMoved:
            // Ignore tiny OS cursor jitter right after our synthetic warp
            if t - synthTime < 35.0 {
                let loc = event.location
                let dSynth = hypot(Double(loc.x - synthPos.x), Double(loc.y - synthPos.y))
                if dSynth < threshold { return }
            }
            let loc = event.location
            let refPos = synthTime > 0 ? synthPos : startPos
            let dist = hypot(Double(loc.x - refPos.x), Double(loc.y - refPos.y))
            if dist >= threshold {
                takeoverReason = "physical_mouse_move"
            }
        default:
            break
        }

        if let reason = takeoverReason {
            lock.lock()
            interruptedByUser = true
            interruptReason = reason
            lock.unlock()
            onUserTakeover?(reason)
        }
    }

    // MARK: - Batch Lifecycle Hooks

    func beginBatch() -> String? {
        lock.lock()
        defer { lock.unlock() }
        if emergencyStopped {
            return "emergency_stopped_double_esc"
        }
        isExecutingBatch = true
        interruptedByUser = false
        interruptReason = nil
        let loc = CGEvent(source: nil)?.location ?? .zero
        batchStartMousePos = loc
        lastSyntheticMousePos = loc
        lastSyntheticTimeMs = 0
        return nil
    }

    func endBatch() {
        lock.lock()
        isExecutingBatch = false
        lock.unlock()
    }

    func noteSyntheticMouseMove(to point: CGPoint) {
        lock.lock()
        lastSyntheticMousePos = point
        lastSyntheticTimeMs = nowMs()
        lock.unlock()
    }

    func triggerStopFromHUD() {
        lock.lock()
        emergencyStopped = true
        interruptedByUser = true
        interruptReason = "hud_stop_button"
        lock.unlock()
        onEmergencyStop?()
    }

    func resumeControl() {
        lock.lock()
        emergencyStopped = false
        interruptedByUser = false
        interruptReason = nil
        lock.unlock()
    }

    func checkInterrupted() -> String? {
        lock.lock()
        defer { lock.unlock() }
        if emergencyStopped { return interruptReason ?? "emergency_stopped" }
        if interruptedByUser { return interruptReason ?? "user_takeover" }
        return nil
    }

    func stateSummary() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "event_tap_active": tapActive,
            "is_executing": isExecutingBatch,
            "emergency_stopped": emergencyStopped,
            "interrupted_by_user": interruptedByUser,
            "interrupt_reason": interruptReason as Any,
            "mouse_takeover_px": mouseTakeoverPx,
            "double_esc_ms": doubleEscMs
        ]
    }

    // MARK: - Destructive Action Gate

    func inspectDestructive(step: ActionStep, index: Int, resolvedLabel: String?) -> DestructiveGateInfo? {
        let op = step.op.lowercased()
        let label = (resolvedLabel ?? step.query ?? step.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerLabel = label.lowercased()

        if op == "click" || op == "double_click" {
            for kw in destructiveKeywords {
                if lowerLabel == kw || lowerLabel.contains(kw) {
                    return DestructiveGateInfo(
                        stepIndex: index,
                        op: op,
                        reason: "Target UI control matches high-risk action keyword '\(kw)'",
                        targetLabel: label
                    )
                }
            }
        }

        if op == "hotkey" || op == "key" {
            let combo = (step.keys ?? (step.key.map { [$0] } ?? [])).map { $0.lowercased() }
            if combo.contains("cmd") && (combo.contains("backspace") || combo.contains("delete")) && combo.contains("shift") {
                return DestructiveGateInfo(
                    stepIndex: index,
                    op: op,
                    reason: "Hotkey triggers destructive empty-trash / permanent delete shortcut",
                    targetLabel: combo.joined(separator: "+")
                )
            }
        }

        if op == "type", let txt = step.text?.lowercased() {
            if txt.contains("rm -rf") || txt.contains("sudo rm") || txt.contains("mkfs") || txt.contains("dd if=") {
                return DestructiveGateInfo(
                    stepIndex: index,
                    op: op,
                    reason: "Typed text contains destructive shell command",
                    targetLabel: String(txt.prefix(64))
                )
            }
        }

        return nil
    }
}
