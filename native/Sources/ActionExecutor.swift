import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

/// Skydive High-Speed Batched Action Executor:
/// - Executes multi-step desktop macros natively in ONE call (up to 300+ actions/min in Fastest tier).
/// - Every synthetic CGEvent carries SKYDIVE_MAGIC_USER_DATA so SafetyMonitor distinguishes AI vs physical user input.
/// - Checks "Your Mouse Wins" + Double-Esc preemption before & during every micro-step.
/// - Uses event-driven ScreenCaptureKit frame-settle (`wait_change`) instead of slow hardcoded sleeps!
final class ActionExecutor {
    private let ax: AccessibilityEngine
    private let frames: FrameEngine
    private let safety: SafetyMonitor
    private let overlay: OverlayHUDController

    init(ax: AccessibilityEngine, frames: FrameEngine, safety: SafetyMonitor, overlay: OverlayHUDController) {
        self.ax = ax
        self.frames = frames
        self.safety = safety
        self.overlay = overlay
    }

    struct BatchOutcome {
        var ok: Bool
        var completedSteps: Int
        var totalSteps: Int
        var interruptedByUser: Bool
        var interruptReason: String?
        var needsConfirmation: DestructiveGateInfo?
        var results: [ActionStepResult]
        var totalMs: Double
        var error: String?
    }

    func executeBatch(steps: [ActionStep], speed: String, confirmDestructive: Bool) -> BatchOutcome {
        let batchStart = nowMs()

        // Speed profiles inspired by Skydive tiers:
        // - fastest (~27x): minimal cursor glide (22ms), inter-step 18ms
        // - default (~17x): smooth cursor glide (75ms), inter-step 45ms
        // - careful: deliberate glide (160ms), inter-step 110ms
        let glideMs: Int
        let interStepMs: Int
        let speedTag: String
        switch speed.lowercased() {
        case "fastest", "turbo":
            glideMs = 22
            interStepMs = 18
            speedTag = "27×"
        case "careful", "slow":
            glideMs = 160
            interStepMs = 110
            speedTag = "SAFE"
        default:
            glideMs = 75
            interStepMs = 45
            speedTag = "17×"
        }

        // Pre-flight check: Destructive Action Gate before moving mouse!
        if !confirmDestructive {
            for (idx, step) in steps.enumerated() {
                let resolvedLabel: String?
                if let eid = step.element_id, let node = ax.lookupElement(id: eid) {
                    resolvedLabel = node.title.isEmpty ? node.value : node.title
                } else {
                    resolvedLabel = step.query ?? step.label
                }
                if let gate = safety.inspectDestructive(step: step, index: idx, resolvedLabel: resolvedLabel) {
                    overlay.updateStatus("Needs Confirmation: \(gate.targetLabel)", badge: "GATE", color: .systemOrange, showPill: true)
                    return BatchOutcome(
                        ok: false,
                        completedSteps: 0,
                        totalSteps: steps.count,
                        interruptedByUser: false,
                        interruptReason: nil,
                        needsConfirmation: gate,
                        results: [],
                        totalMs: (nowMs() - batchStart).rounded(),
                        error: "destructive_action_confirmation_required"
                    )
                }
            }
        }

        if let blocked = safety.beginBatch() {
            return BatchOutcome(
                ok: false,
                completedSteps: 0,
                totalSteps: steps.count,
                interruptedByUser: true,
                interruptReason: blocked,
                needsConfirmation: nil,
                results: [],
                totalMs: (nowMs() - batchStart).rounded(),
                error: "safety_locked: \(blocked)"
            )
        }
        defer { safety.endBatch() }

        overlay.updateStatus("Acting (\(steps.count) steps)...", badge: speedTag, color: NSColor(calibratedRed: 0.08, green: 0.88, blue: 1.0, alpha: 1.0), showPill: true)

        var results: [ActionStepResult] = []
        var interrupted = false
        var interruptReason: String? = nil

        for (idx, step) in steps.enumerated() {
            if let reason = safety.checkInterrupted() {
                interrupted = true
                interruptReason = reason
                break
            }

            let stepStart = nowMs()
            let op = step.op.lowercased()
            var stepOk = true
            var targetDesc: String? = step.label ?? step.element_id ?? step.query
            var usedX: Double? = nil
            var usedY: Double? = nil
            var note: String? = nil

            switch op {
            case "click", "double_click", "right_click", "hover", "move":
                guard let pt = resolvePoint(step: step, resolvedDesc: &targetDesc) else {
                    stepOk = false
                    note = "target_not_found"
                    break
                }
                usedX = pt.x
                usedY = pt.y
                let badge = step.label ?? "\(op) \(targetDesc ?? "")"
                if !smoothMoveMouse(to: pt, durationMs: glideMs, badge: badge) {
                    interrupted = true
                    interruptReason = safety.checkInterrupted() ?? "user_takeover"
                    stepOk = false
                    break
                }

                if op == "click" {
                    postMouseClick(at: pt, button: .left, clicks: 1)
                    overlay.showClickRipple(atTopLeftPoint: pt)
                } else if op == "double_click" {
                    postMouseClick(at: pt, button: .left, clicks: 2)
                    overlay.showClickRipple(atTopLeftPoint: pt)
                } else if op == "right_click" {
                    postMouseClick(at: pt, button: .right, clicks: 1)
                    overlay.showClickRipple(atTopLeftPoint: pt)
                }

            case "drag":
                var fromDesc: String? = nil
                guard let p1 = resolvePoint(step: step, resolvedDesc: &fromDesc) else {
                    stepOk = false
                    note = "drag_start_not_found"
                    break
                }
                let p2: CGPoint
                if let eid2 = step.to_element_id, let n2 = ax.lookupElement(id: eid2) {
                    p2 = CGPoint(x: n2.bounds.centerX, y: n2.bounds.centerY)
                } else if let tx = step.to_x, let ty = step.to_y {
                    p2 = CGPoint(x: tx, y: ty)
                } else {
                    stepOk = false
                    note = "drag_end_missing"
                    break
                }
                usedX = p2.x
                usedY = p2.y
                if !performDrag(from: p1, to: p2, durationMs: step.duration_ms ?? max(120, glideMs * 2)) {
                    interrupted = true
                    interruptReason = safety.checkInterrupted() ?? "user_takeover"
                    stepOk = false
                }

            case "scroll":
                if step.x != nil || step.element_id != nil || step.query != nil {
                    if let pt = resolvePoint(step: step, resolvedDesc: &targetDesc) {
                        _ = smoothMoveMouse(to: pt, durationMs: min(glideMs, 40), badge: "scroll")
                        usedX = pt.x
                        usedY = pt.y
                    }
                }
                let dx = Int32(step.dx ?? 0)
                let dy = Int32(step.dy ?? -4)
                postScroll(dx: dx, dy: dy)

            case "type":
                if step.element_id != nil || step.query != nil || (step.x != nil && step.y != nil) {
                    if let pt = resolvePoint(step: step, resolvedDesc: &targetDesc) {
                        if !smoothMoveMouse(to: pt, durationMs: glideMs, badge: "type") {
                            interrupted = true
                            interruptReason = safety.checkInterrupted()
                            stepOk = false
                            break
                        }
                        postMouseClick(at: pt, button: .left, clicks: 1)
                        overlay.showClickRipple(atTopLeftPoint: pt)
                        usleep(35_000)
                    }
                }
                if step.clear_first == true {
                    postHotkey(keys: ["cmd", "a"])
                    usleep(18_000)
                    postHotkey(keys: ["backspace"])
                    usleep(18_000)
                }
                let text = step.text ?? ""
                overlay.updateStatus("Typing \"\(String(text.prefix(24)))\"", badge: speedTag, showPill: true)
                typeText(text, forcePaste: step.paste ?? false)

            case "key", "hotkey":
                let keys = step.keys ?? (step.key.map { [$0] } ?? [])
                if keys.isEmpty {
                    stepOk = false
                    note = "missing_keys"
                } else {
                    targetDesc = keys.joined(separator: "+")
                    overlay.updateStatus("Hotkey \(targetDesc!)", badge: speedTag, showPill: true)
                    stepOk = postHotkey(keys: keys)
                    if !stepOk { note = "unknown_key" }
                }

            case "focus_app":
                let name = step.app ?? step.query ?? ""
                targetDesc = name
                stepOk = focusApplication(named: name)
                if !stepOk { note = "app_not_found" }

            case "open_url":
                let raw = step.url ?? step.text ?? ""
                targetDesc = raw
                if let url = URL(string: raw), url.scheme != nil {
                    stepOk = NSWorkspace.shared.open(url)
                } else if !raw.isEmpty {
                    stepOk = NSWorkspace.shared.open(URL(fileURLWithPath: raw))
                } else {
                    stepOk = false
                }

            case "wait_change":
                let to = step.timeout_ms ?? 1400
                let settle = step.settle_ms ?? 110
                let res = frames.waitForChangeAndSettle(timeoutMs: to, settleMs: settle) {
                    self.safety.checkInterrupted() != nil
                }
                note = res.changed ? "ui_changed_settled_\(Int(res.waitedMs))ms" : "no_visual_change_\(Int(res.waitedMs))ms"
                if let reason = safety.checkInterrupted() {
                    interrupted = true
                    interruptReason = reason
                    stepOk = false
                }

            case "assert_ui":
                let expect = step.expect_text ?? step.query ?? ""
                let absent = step.expect_absent ?? false
                let match = ax.findBestMatch(query: expect, roleFilter: step.role, freshScan: true)
                let matched = (match != nil)
                stepOk = absent ? !matched : matched
                note = stepOk ? "assert_passed" : "assert_failed_aborted_remaining"

            case "pause_ms", "sleep":
                let ms = min(3000, max(10, step.duration_ms ?? step.timeout_ms ?? 100))
                if !interruptibleSleep(ms: ms) {
                    interrupted = true
                    interruptReason = safety.checkInterrupted()
                    stepOk = false
                }

            default:
                stepOk = false
                note = "unsupported_op_\(op)"
            }

            results.append(ActionStepResult(
                index: idx,
                op: op,
                ok: stepOk,
                target: targetDesc,
                x: usedX,
                y: usedY,
                elapsedMs: ((nowMs() - stepStart) * 10).rounded() / 10,
                note: note
            ))

            if interrupted || !stepOk {
                break
            }

            if idx + 1 < steps.count && interStepMs > 0 {
                if !interruptibleSleep(ms: interStepMs) {
                    interrupted = true
                    interruptReason = safety.checkInterrupted()
                    break
                }
            }
        }

        if interrupted {
            overlay.updateStatus("User Took Control", badge: "YIELD", color: .systemOrange, showPill: true)
        } else {
            overlay.updateStatus("AGY Skydive • Ready", badge: "LIVE", color: NSColor(calibratedRed: 0.1, green: 0.92, blue: 0.65, alpha: 1.0), showPill: true)
        }

        let allOk = !interrupted && results.count == steps.count && results.allSatisfy { $0.ok }
        return BatchOutcome(
            ok: allOk,
            completedSteps: results.filter { $0.ok }.count,
            totalSteps: steps.count,
            interruptedByUser: interrupted,
            interruptReason: interruptReason,
            needsConfirmation: nil,
            results: results,
            totalMs: ((nowMs() - batchStart) * 10).rounded() / 10,
            error: interrupted ? "interrupted_by_user: \(interruptReason ?? "takeover")" : (allOk ? nil : results.last?.note)
        )
    }

    // MARK: - Target Resolution

    private func resolvePoint(step: ActionStep, resolvedDesc: inout String?) -> CGPoint? {
        if let eid = step.element_id, let node = ax.lookupElement(id: eid) {
            resolvedDesc = "\(eid):\(node.title.isEmpty ? node.role : node.title)"
            return CGPoint(x: node.bounds.centerX, y: node.bounds.centerY)
        }
        if let q = step.query, !q.isEmpty {
            if let node = ax.findBestMatch(query: q, roleFilter: step.role, freshScan: false) ??
                          ax.findBestMatch(query: q, roleFilter: step.role, freshScan: true) {
                resolvedDesc = "\(node.id):\(node.title)"
                return CGPoint(x: node.bounds.centerX, y: node.bounds.centerY)
            }
        }
        if let x = step.x, let y = step.y {
            resolvedDesc = "(\(Int(x)),\(Int(y)))"
            return CGPoint(x: x, y: y)
        }
        return nil
    }

    // MARK: - Native CGEvent Primitives (Tagged with SKYDIVE_MAGIC_USER_DATA)

    private func smoothMoveMouse(to target: CGPoint, durationMs: Int, badge: String?) -> Bool {
        let start = CGEvent(source: nil)?.location ?? target
        let steps = max(2, min(14, durationMs / 10))
        for i in 1...steps {
            if safety.checkInterrupted() != nil { return false }
            let t = Double(i) / Double(steps)
            // Ease-out cubic
            let ease = 1.0 - pow(1.0 - t, 3.0)
            let pt = CGPoint(
                x: start.x + (target.x - start.x) * ease,
                y: start.y + (target.y - start.y) * ease
            )
            safety.noteSyntheticMouseMove(to: pt)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                ev.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
                ev.post(tap: .cghidEventTap)
            }
            overlay.moveCursor(toTopLeftPoint: pt, label: badge)
            if steps > 1 && i < steps {
                usleep(useconds_t(max(2000, (durationMs * 1000) / steps)))
            }
        }
        return true
    }

    private func postMouseClick(at pt: CGPoint, button: CGMouseButton, clicks: Int) {
        let downType: CGEventType = (button == .right) ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = (button == .right) ? .rightMouseUp : .leftMouseUp

        for c in 1...clicks {
            safety.noteSyntheticMouseMove(to: pt)
            if let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: pt, mouseButton: button) {
                down.setIntegerValueField(.mouseEventClickState, value: Int64(c))
                down.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
                down.post(tap: .cghidEventTap)
            }
            usleep(12_000)
            if let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: pt, mouseButton: button) {
                up.setIntegerValueField(.mouseEventClickState, value: Int64(c))
                up.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
                up.post(tap: .cghidEventTap)
            }
            if c < clicks { usleep(25_000) }
        }
    }

    private func performDrag(from p1: CGPoint, to p2: CGPoint, durationMs: Int) -> Bool {
        guard smoothMoveMouse(to: p1, durationMs: 40, badge: "drag") else { return false }
        safety.noteSyntheticMouseMove(to: p1)
        if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p1, mouseButton: .left) {
            down.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
            down.post(tap: .cghidEventTap)
        }
        usleep(20_000)
        let steps = max(4, min(20, durationMs / 15))
        for i in 1...steps {
            if safety.checkInterrupted() != nil {
                if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p1, mouseButton: .left) {
                    up.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
                    up.post(tap: .cghidEventTap)
                }
                return false
            }
            let t = Double(i) / Double(steps)
            let pt = CGPoint(x: p1.x + (p2.x - p1.x) * t, y: p1.y + (p2.y - p1.y) * t)
            safety.noteSyntheticMouseMove(to: pt)
            if let drag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
                drag.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
                drag.post(tap: .cghidEventTap)
            }
            overlay.moveCursor(toTopLeftPoint: pt, label: "drag")
            usleep(useconds_t(max(4000, (durationMs * 1000) / steps)))
        }
        safety.noteSyntheticMouseMove(to: p2)
        if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p2, mouseButton: .left) {
            up.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
            up.post(tap: .cghidEventTap)
        }
        return true
    }

    private func postScroll(dx: Int32, dy: Int32) {
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
            ev.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
            ev.post(tap: .cghidEventTap)
        }
    }

    private func typeText(_ text: String, forcePaste: Bool) {
        guard !text.isEmpty else { return }
        let hasNonASCII = text.unicodeScalars.contains { $0.value > 127 }
        let usePaste = forcePaste || hasNonASCII || text.count > 48 || text.contains("\n")

        if usePaste {
            // Clipboard-preserving instant paste (ideal for CJK & long strings)
            var saved: String? = nil
            DispatchQueue.main.sync {
                let pb = NSPasteboard.general
                saved = pb.string(forType: .string)
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
            _ = postHotkey(keys: ["cmd", "v"])
            usleep(55_000)
            if let prev = saved {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(prev, forType: .string)
                }
            }
            return
        }

        // Fast Unicode CGEvent stream
        let utf16 = Array(text.utf16)
        for chunkStart in stride(from: 0, to: utf16.count, by: 16) {
            if safety.checkInterrupted() != nil { return }
            let end = min(utf16.count, chunkStart + 16)
            var slice = Array(utf16[chunkStart..<end])
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) {
                down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                down.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                up.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
                up.post(tap: .cghidEventTap)
            }
            usleep(6_000)
        }
    }

    @discardableResult
    private func postHotkey(keys: [String]) -> Bool {
        var flags: CGEventFlags = []
        var primaryCode: CGKeyCode? = nil

        for raw in keys {
            let k = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch k {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "opt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default:
                if let code = virtualKeyCode(for: k) {
                    primaryCode = code
                }
            }
        }

        guard let code = primaryCode else { return false }
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
            down.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
            down.post(tap: .cghidEventTap)
        }
        usleep(14_000)
        if let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
            up.flags = flags
            up.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
            up.post(tap: .cghidEventTap)
        }
        return true
    }

    private func focusApplication(named name: String) -> Bool {
        let q = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return false }
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            ($0.localizedName?.lowercased() == q) || ($0.bundleIdentifier?.lowercased() == q)
        }) ?? NSWorkspace.shared.runningApplications.first(where: {
            ($0.localizedName?.lowercased().contains(q) ?? false) || ($0.bundleIdentifier?.lowercased().contains(q) ?? false)
        }) {
            return running.activate(options: [.activateIgnoringOtherApps])
        }
        // Try launching app by name
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-a", name]
        try? task.run()
        task.waitUntilExit()
        return task.terminationStatus == 0
    }

    private func interruptibleSleep(ms: Int) -> Bool {
        let end = nowMs() + Double(ms)
        while nowMs() < end {
            if safety.checkInterrupted() != nil { return false }
            usleep(8_000)
        }
        return true
    }

    private func virtualKeyCode(for key: String) -> CGKeyCode? {
        let map: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
            "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
            "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "enter": 36,
            "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
            "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "backspace": 51, "delete": 51,
            "escape": 53, "esc": 53, "forwarddelete": 117,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
            "f9": 101, "f10": 109, "f11": 103, "f12": 111,
            "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
            "left": 123, "right": 124, "down": 125, "up": 126
        ]
        return map[key]
    }
}
