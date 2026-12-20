import Foundation
import AppKit
import Darwin

/// Entry point & Unix Domain Socket NDJSON IPC server for `skydive-daemon`.
/// Runs NSApplication with `.accessory` policy (no Dock icon) so ScreenCaptureKit,
/// Accessibility, CGEventTap, and transparent Overlay HUD all run natively with <1ms IPC.
final class SkydiveDaemonController {
    let frames = FrameEngine()
    let ax = AccessibilityEngine()
    let safety = SafetyMonitor()
    let overlay = OverlayHUDController()
    let voice = VoiceEngine()
    lazy var executor = ActionExecutor(ax: ax, frames: frames, safety: safety, overlay: overlay)

    private let stateLock = NSLock()
    private var config = DaemonConfig()
    private var metrics = SessionMetrics()
    private var socketPath: String = ""
    private var listenFD: Int32 = -1
    private var running = true

    func boot(socketPath: String) {
        self.socketPath = socketPath

        overlay.setup(
            onStop: { [weak self] in
                self?.voice.cancelListening()
                self?.safety.triggerStopFromHUD()
            },
            onMic: { [weak self] in
                self?.voice.toggle()
            }
        )

        voice.onStateChange = { [weak self] listening, statusText in
            self?.overlay.setVoiceListening(listening)
            let badge = listening ? "MIC" : "LIVE"
            let color = listening ? NSColor.systemRed : NSColor(calibratedRed: 0.1, green: 0.92, blue: 0.65, alpha: 1.0)
            self?.overlay.updateStatus(statusText, badge: badge, color: color, showPill: true)
        }
        voice.onPartialTranscript = { [weak self] text in
            if text.isEmpty {
                self?.overlay.showSubtitle("")
            } else {
                self?.overlay.showSubtitle("🎤 \(text)", accent: NSColor(calibratedRed: 0.12, green: 0.88, blue: 1.0, alpha: 1.0))
            }
        }
        voice.onFinalTranscript = { [weak self] text, dispatched in
            let prefix = dispatched ? "✓ 已发送给 Antigravity：" : "📋 已识别："
            self?.overlay.showSubtitle("\(prefix)\(text)", accent: NSColor.systemGreen, autoHideSec: 2.6)
        }

        safety.onUserTakeover = { [weak self] reason in
            self?.overlay.updateStatus("Your Mouse Wins (\(reason))", badge: "YIELD", color: .systemOrange, showPill: true)
        }
        safety.onEmergencyStop = { [weak self] in
            self?.voice.cancelListening()
            self?.overlay.updateStatus("Emergency Stop (2×Esc)", badge: "HALT", color: .systemRed, showPill: true)
        }
        safety.onVoiceHotkey = { [weak self] in
            self?.voice.toggle()
        }
        safety.onSingleEsc = { [weak self] in
            if self?.voice.isCurrentlyListening() == true {
                self?.voice.cancelListening()
            }
        }
        safety.start()

        // Auto-start continuous ScreenCaptureKit stream if Screen Recording is already granted
        if frames.hasScreenPermission() {
            frames.startStream(fps: config.fps, completion: nil)
        }

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.runUnixSocketServer()
        }
    }

    func shutdown() {
        running = false
        frames.stopStream()
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
        if !socketPath.isEmpty {
            unlink(socketPath)
        }
    }

    // MARK: - Unix Domain Socket NDJSON Server

    private func runUnixSocketServer() {
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            fputs("skydive-daemon: socket() failed\n", stderr)
            exit(1)
        }
        listenFD = fd

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen + 1) { dst in
                for i in 0..<min(pathBytes.count, maxLen) {
                    dst[i] = pathBytes[i]
                }
                dst[min(pathBytes.count, maxLen)] = 0
            }
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            fputs("skydive-daemon: bind(\(socketPath)) failed: \(errno)\n", stderr)
            exit(1)
        }

        chmod(socketPath, 0o600)
        guard listen(fd, 16) == 0 else {
            fputs("skydive-daemon: listen() failed\n", stderr)
            exit(1)
        }

        // Write ready marker to stdout for parent process detection
        let ready = "{\"ready\":true,\"socket\":\"\(socketPath)\",\"pid\":\(ProcessInfo.processInfo.processIdentifier)}\n"
        fputs(ready, stdout)
        fflush(stdout)

        while running {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(fd, sa, &clientLen)
                }
            }
            if clientFD < 0 {
                if !running { break }
                continue
            }

            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)

        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(chunk, count: n)

            while let nlIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<nlIndex)
                buffer.removeSubrange(buffer.startIndex...nlIndex)
                guard !lineData.isEmpty else { continue }

                let response = processRequestData(lineData)
                if var out = try? JSONEncoder().encode(response) {
                    out.append(0x0A)
                    out.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var sent = 0
                        while sent < out.count {
                            let w = write(fd, base.advanced(by: sent), out.count - sent)
                            if w <= 0 { break }
                            sent += w
                        }
                    }
                }
            }
        }
    }

    // MARK: - RPC Dispatcher

    private func processRequestData(_ data: Data) -> IPCResponse {
        let t0 = nowMs()
        guard let req = try? JSONDecoder().decode(IPCRequest.self, from: data) else {
            return IPCResponse(id: nil, ok: false, result: nil, error: "invalid_json_request", elapsedMs: nowMs() - t0)
        }

        let params = req.params ?? [:]
        switch req.method {
        case "ping":
            return okResp(req.id, ["pong": true, "version": SKYDIVE_VERSION, "pid": Int(ProcessInfo.processInfo.processIdentifier)], t0)

        case "status":
            let action = params["action"]?.stringValue ?? "check"
            return handleStatus(id: req.id, action: action, t0: t0)

        case "observe":
            return handleObserve(id: req.id, params: params, t0: t0)

        case "act":
            return handleAct(id: req.id, params: params, t0: t0)

        case "annotate":
            return handleAnnotate(id: req.id, params: params, t0: t0)

        case "config":
            return handleConfig(id: req.id, params: params, t0: t0)

        case "voice":
            return handleVoice(id: req.id, params: params, t0: t0)

        case "shutdown":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                self.shutdown()
                NSApp.terminate(nil)
            }
            return okResp(req.id, ["shutting_down": true], t0)

        default:
            return IPCResponse(id: req.id, ok: false, result: nil, error: "unknown_method: \(req.method)", elapsedMs: (nowMs() - t0).rounded())
        }
    }

    private func handleStatus(id: String?, action: String, t0: Double) -> IPCResponse {
        var actionNote: String? = nil
        switch action {
        case "start_stream":
            let sem = DispatchSemaphore(value: 0)
            frames.startStream(fps: config.fps) { ok, msg in
                actionNote = ok ? "stream_started" : msg
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + .seconds(3))
        case "stop_stream":
            frames.stopStream()
            overlay.hidePill()
            actionNote = "stream_stopped"
        case "resume":
            safety.resumeControl()
            overlay.updateStatus("AGY Skydive • Ready", badge: "LIVE", color: NSColor(calibratedRed: 0.1, green: 0.92, blue: 0.65, alpha: 1.0), showPill: true)
            actionNote = "control_resumed"
        case "show_hud":
            overlay.updateStatus("AGY Skydive • Ready", badge: "LIVE", color: NSColor(calibratedRed: 0.1, green: 0.92, blue: 0.65, alpha: 1.0), showPill: true)
            actionNote = "hud_shown"
        case "hide_hud":
            overlay.hidePill()
            actionNote = "hud_hidden"
        case "open_permissions":
            overlay.updateStatus("Waiting for macOS Permissions", badge: "PERM", color: .systemOrange, showPill: true)
            _ = CGRequestScreenCaptureAccess()
            let axOpts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(axOpts)
            if let u1 = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(u1)
            }
            actionNote = "requested_macos_permissions"
        case "reset_metrics":
            stateLock.lock()
            metrics = SessionMetrics()
            stateLock.unlock()
            actionNote = "metrics_reset"
        default:
            if frames.hasScreenPermission() && !frames.deltaInfo().streamActive {
                frames.startStream(fps: config.fps, completion: nil)
            }
        }

        let front = NSWorkspace.shared.frontmostApplication
        let delta = frames.deltaInfo()

        stateLock.lock()
        let m = metrics
        let cfg = config
        stateLock.unlock()

        let payload: [String: Any] = [
            "version": SKYDIVE_VERSION,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "socket": socketPath,
            "action_note": actionNote as Any,
            "permissions": [
                "screen_recording": frames.hasScreenPermission(),
                "accessibility": ax.isTrusted()
            ],
            "stream": encodableToDict(delta),
            "safety": safety.stateSummary(),
            "voice": voice.statusSummary(),
            "frontmost_app": [
                "name": front?.localizedName ?? "Unknown",
                "bundle_id": front?.bundleIdentifier ?? ""
            ],
            "config": encodableToDict(cfg),
            "metrics": [
                "total_actions": m.totalActions,
                "total_batches": m.totalBatches,
                "total_observations": m.totalObservations,
                "total_skydive_ms": (m.totalSkydiveMs * 10).rounded() / 10,
                "legacy_baseline_ms": (m.legacyBaselineMs * 10).rounded() / 10,
                "avg_action_ms": (m.avgActionMs * 10).rounded() / 10,
                "effective_speedup_x": (m.effectiveSpeedupX * 10).rounded() / 10
            ] as [String: Any]
        ]
        return okResp(id, payload, t0)
    }

    private func handleObserve(id: String?, params: [String: AnyCodable], t0: Double) -> IPCResponse {
        let mode = (params["mode"]?.stringValue ?? "delta").lowercased()
        let appFilter = params["app_filter"]?.stringValue
        let maxElements = params["max_elements"]?.intValue ?? 180
        let som = params["som"]?.boolValue ?? false
        let ocr = params["ocr"]?.boolValue ?? false
        let savePath = params["save_path"]?.stringValue
        let includeBase64 = params["include_base64"]?.boolValue ?? true

        stateLock.lock()
        let cfg = config
        stateLock.unlock()

        let maxWidth = params["max_width"]?.intValue ?? cfg.maxWidth
        let quality = params["jpeg_quality"]?.doubleValue ?? cfg.jpegQuality

        // Ensure hot SCStream is active if permitted
        if frames.hasScreenPermission() && !frames.deltaInfo().streamActive {
            let sem = DispatchSemaphore(value: 0)
            frames.startStream(fps: cfg.fps) { _, _ in sem.signal() }
            _ = sem.wait(timeout: .now() + .milliseconds(800))
        }

        let isFullUI = (mode == "full_ui" || mode == "vision")
        let uiDelta = ax.scan(appFilter: appFilter, full: isFullUI, maxElements: maxElements, budgetMs: 38.0)
        let frameDelta = frames.deltaInfo()

        var framePayload: CapturedFramePayload? = nil
        if mode == "vision" || mode == "crop" {
            var cropBox: RectBox? = nil
            if mode == "crop" {
                if let eid = params["element_id"]?.stringValue, let node = ax.lookupElement(id: eid) {
                    cropBox = RectBox(x: max(0, node.bounds.x - 40), y: max(0, node.bounds.y - 40), w: node.bounds.w + 80, h: node.bounds.h + 80)
                } else if let cropArr = params["crop"]?.value as? [Any], cropArr.count == 4 {
                    let nums = cropArr.compactMap { ($0 as? Double) ?? (($0 as? Int).map(Double.init)) }
                    if nums.count == 4 {
                        cropBox = RectBox(x: nums[0], y: nums[1], w: nums[2], h: nums[3])
                    }
                }
            }
            let somList = som ? ax.allCurrentElements() : nil
            framePayload = frames.captureJPEG(
                maxWidth: maxWidth,
                quality: quality,
                cropBox: cropBox,
                somElements: somList,
                savePath: savePath,
                includeBase64: includeBase64
            )
        }

        let ocrItems = ocr ? frames.runOCR(maxItems: 80) : nil

        let elapsed = nowMs() - t0
        stateLock.lock()
        metrics.totalObservations += 1
        metrics.totalSkydiveMs += elapsed
        // Legacy screenshot+full-PNG+cold-capture observation baseline ~1200ms
        metrics.legacyBaselineMs += 1200.0
        stateLock.unlock()

        var result: [String: Any] = [
            "mode": mode,
            "permissions": [
                "screen_recording": frames.hasScreenPermission(),
                "accessibility": ax.isTrusted()
            ],
            "ui": encodableToDict(uiDelta),
            "frame_delta": encodableToDict(frameDelta)
        ]
        if let fp = framePayload {
            result["frame"] = encodableToDict(fp)
        }
        if let ocrItems = ocrItems {
            result["ocr"] = ocrItems
        }
        return okResp(id, result, t0)
    }

    private func handleAct(id: String?, params: [String: AnyCodable], t0: Double) -> IPCResponse {
        let speed = params["speed"]?.stringValue ?? "fastest"
        let confirmDestructive = params["confirm_destructive"]?.boolValue ?? false
        let returnObserve = (params["return_observe"]?.stringValue ?? "delta").lowercased()

        // Decode steps array from params
        guard let rawSteps = params["steps"]?.value,
              let stepsData = try? JSONSerialization.data(withJSONObject: rawSteps),
              let steps = try? JSONDecoder().decode([ActionStep].self, from: stepsData),
              !steps.isEmpty else {
            return IPCResponse(id: id, ok: false, result: nil, error: "steps array is required and must be non-empty", elapsedMs: (nowMs() - t0).rounded())
        }

        let outcome = executor.executeBatch(steps: steps, speed: speed, confirmDestructive: confirmDestructive)

        // Post-batch adaptive settle & UI delta in the SAME tool call!
        var postUI: UIDelta? = nil
        var postFrame: CapturedFramePayload? = nil
        if outcome.completedSteps > 0 && returnObserve != "none" && !outcome.interruptedByUser {
            _ = frames.waitForChangeAndSettle(timeoutMs: 420, settleMs: 95) {
                self.safety.checkInterrupted() != nil
            }
            postUI = ax.scan(appFilter: nil, full: false, maxElements: 180, budgetMs: 32.0)
            if returnObserve == "vision" {
                stateLock.lock()
                let cfg = config
                stateLock.unlock()
                postFrame = frames.captureJPEG(maxWidth: cfg.maxWidth, quality: cfg.jpegQuality, cropBox: nil, somElements: nil, savePath: nil, includeBase64: true)
            }
        }

        let elapsed = nowMs() - t0
        // Legacy turn-by-turn CUA baseline: ~5.5s per single step (screenshot + upload + LLM roundtrip + blind sleep)
        let legacyEstMs = Double(max(1, outcome.completedSteps)) * 5500.0
        let batchSpeedup = elapsed > 1.0 ? min(99.9, (legacyEstMs / elapsed * 10).rounded() / 10) : 0

        if outcome.completedSteps > 0 {
            stateLock.lock()
            metrics.totalActions += outcome.completedSteps
            metrics.totalBatches += 1
            metrics.totalSkydiveMs += elapsed
            metrics.legacyBaselineMs += legacyEstMs
            stateLock.unlock()
        }

        var result: [String: Any] = [
            "ok": outcome.ok,
            "completed_steps": outcome.completedSteps,
            "total_steps": outcome.totalSteps,
            "interrupted_by_user": outcome.interruptedByUser,
            "interrupt_reason": outcome.interruptReason as Any,
            "steps": encodableToDict(outcome.results),
            "frame_delta": encodableToDict(frames.deltaInfo()),
            "telemetry": [
                "batch_ms": (elapsed * 10).rounded() / 10,
                "legacy_est_ms": legacyEstMs,
                "batch_speedup_x": batchSpeedup,
                "actions_per_min": elapsed > 1 ? Int((Double(max(1, outcome.completedSteps)) * 60000.0 / elapsed).rounded()) : 0
            ] as [String: Any]
        ]
        if let gate = outcome.needsConfirmation {
            result["needs_confirmation"] = encodableToDict(gate)
        }
        if let ui = postUI {
            result["post_ui_delta"] = encodableToDict(ui)
        }
        if let pf = postFrame {
            result["post_frame"] = encodableToDict(pf)
        }
        if let err = outcome.error {
            result["error"] = err
        }

        return okResp(id, result, t0)
    }

    private func handleAnnotate(id: String?, params: [String: AnyCodable], t0: Double) -> IPCResponse {
        let clear = params["clear"]?.boolValue ?? false
        if clear && params["annotations"] == nil {
            overlay.clearAnnotations()
            overlay.hidePill()
            return okResp(id, ["cleared": true, "count": 0], t0)
        }

        var resolved: [ResolvedAnnotation] = []
        if let rawAnns = params["annotations"]?.value,
           let data = try? JSONSerialization.data(withJSONObject: rawAnns),
           let items = try? JSONDecoder().decode([OverlayAnnotation].self, from: data) {
            let now = nowMs()
            for (idx, item) in items.enumerated() {
                var rect = CGRect(x: item.x ?? 0, y: item.y ?? 0, width: item.w ?? 120, height: item.h ?? 40)
                if let eid = item.element_id, let node = ax.lookupElement(id: eid) {
                    rect = node.bounds.cgRect
                }
                let fromPt: CGPoint? = (item.from_x != nil && item.from_y != nil) ? CGPoint(x: item.from_x!, y: item.from_y!) : nil
                let toPt: CGPoint?
                if let tx = item.to_x, let ty = item.to_y {
                    toPt = CGPoint(x: tx, y: ty)
                } else if let eid = item.element_id, let node = ax.lookupElement(id: eid) {
                    toPt = CGPoint(x: node.bounds.centerX, y: node.bounds.centerY)
                } else {
                    toPt = nil
                }

                let exp: Double? = (item.ttl_ms ?? 0) > 0 ? (now + Double(item.ttl_ms!)) : nil
                resolved.append(ResolvedAnnotation(
                    id: item.id ?? "ann_\(idx)",
                    kind: item.kind.lowercased(),
                    rect: rect,
                    fromPoint: fromPt,
                    toPoint: toPt,
                    text: item.text,
                    color: parseHexColor(item.color),
                    stepNumber: item.step_number,
                    expiresAtMs: exp
                ))
            }
        }

        overlay.setAnnotations(resolved, clearExisting: clear)
        if !resolved.isEmpty {
            overlay.updateStatus("Guide Mode (\(resolved.count) overlays)", badge: "TEACH", color: NSColor(calibratedRed: 0.68, green: 0.42, blue: 1.0, alpha: 1.0), showPill: true)
        }
        return okResp(id, ["rendered": resolved.count, "cleared_previous": clear], t0)
    }

    private func handleConfig(id: String?, params: [String: AnyCodable], t0: Double) -> IPCResponse {
        stateLock.lock()
        var restartStream = false
        if let fps = params["fps"]?.intValue {
            let clamped = max(5, min(30, fps))
            if clamped != config.fps { restartStream = true }
            config.fps = clamped
        }
        if let mw = params["max_width"]?.intValue { config.maxWidth = max(640, min(1920, mw)) }
        if let jq = params["jpeg_quality"]?.doubleValue { config.jpegQuality = max(0.3, min(0.95, jq)) }
        if let hv = params["hud_visible"]?.boolValue { config.hudVisible = hv }
        if let cv = params["cursor_visible"]?.boolValue { config.cursorVisible = cv }
        if let px = params["mouse_takeover_px"]?.doubleValue {
            config.mouseTakeoverPx = max(6.0, min(80.0, px))
            safety.mouseTakeoverPx = config.mouseTakeoverPx
        }
        if let esc = params["double_esc_ms"]?.intValue {
            config.doubleEscMs = max(300, min(2000, esc))
            safety.doubleEscMs = config.doubleEscMs
        }
        let cfg = config
        stateLock.unlock()

        overlay.setConfig(hudVisible: cfg.hudVisible, cursorVisible: cfg.cursorVisible)
        if restartStream && frames.deltaInfo().streamActive {
            frames.stopStream()
            frames.startStream(fps: cfg.fps, completion: nil)
        }

        return okResp(id, ["config": encodableToDict(cfg)], t0)
    }

    private func handleVoice(id: String?, params: [String: AnyCodable], t0: Double) -> IPCResponse {
        let action = (params["action"]?.stringValue ?? "status").lowercased()
        if let loc = params["locale"]?.stringValue { voice.configure(locale: loc) }
        if let auto = params["auto_send"]?.boolValue { voice.configure(autoSend: auto) }
        if let sil = params["silence_sec"]?.doubleValue { voice.configure(silenceSec: sil) }

        var note = "ok"
        switch action {
        case "start":
            let sem = DispatchSemaphore(value: 0)
            voice.startListening { _, msg in
                note = msg
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + .seconds(5))
        case "stop":
            voice.stopAndCommit()
            note = "stopped_and_committed"
        case "cancel":
            voice.cancelListening()
            note = "cancelled"
        case "toggle":
            voice.toggle()
            note = "toggled"
        case "request_permissions":
            let sem = DispatchSemaphore(value: 0)
            voice.requestPermissions { _, msg in
                note = msg
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + .seconds(8))
        case "history":
            return okResp(id, ["history": voice.recentHistory(limit: 15), "voice": voice.statusSummary()], t0)
        default:
            note = "status"
        }

        return okResp(id, [
            "action_note": note,
            "voice": voice.statusSummary()
        ], t0)
    }

    private func okResp(_ id: String?, _ dict: [String: Any], _ t0: Double) -> IPCResponse {
        IPCResponse(id: id, ok: true, result: AnyCodable(dict), error: nil, elapsedMs: ((nowMs() - t0) * 10).rounded() / 10)
    }
}

// MARK: - Main Entry

let defaultSocketPath = "/tmp/agy-skydive-\(getuid()).sock"
var chosenSocket = defaultSocketPath
let args = CommandLine.arguments
if let idx = args.firstIndex(of: "--socket"), idx + 1 < args.count {
    chosenSocket = args[idx + 1]
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory) // Native Cocoa event loop & overlays without Dock clutter

let controller = SkydiveDaemonController()
signal(SIGPIPE, SIG_IGN)
signal(SIGINT) { _ in
    controller.shutdown()
    exit(0)
}
signal(SIGTERM) { _ in
    controller.shutdown()
    exit(0)
}

controller.boot(socketPath: chosenSocket)
app.run()
