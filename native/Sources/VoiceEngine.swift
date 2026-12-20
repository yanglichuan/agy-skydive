import Foundation
import AppKit
import AVFoundation
import Speech
import ApplicationServices
import CoreGraphics

/// Zero-API-key native macOS Voice Input Engine for Agy Skydive:
/// - Uses Apple `AVAudioEngine` + `SFSpeechRecognizer` (`zh-CN`, automatic on-device/system mode)
/// - Session-ID guarded recognitionTask so stale/cancelled tasks can never kill an active session
/// - Live streaming Chinese/English captions in the frosted-glass subtitle bar
/// - Auto-finalizes after configurable silence (`silenceTimeoutSec`, default 1.5s) or manual click / ⌥Space
/// - Dispatches directly into Antigravity when Accessibility is enabled, or copies cleanly to clipboard otherwise
final class VoiceEngine: NSObject {
    private let lock = NSLock()
    private let audioEngine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    private var sessionId: Int = 0
    private var isListening = false
    private var localeId = "zh-CN"
    private var autoSendToAntigravity = true
    private var silenceTimeoutSec: Double = 1.5
    private var silenceTimer: Timer?

    private var currentTranscript: String = ""
    private var lastFinalTranscript: String = ""
    private var lastError: String? = nil
    private var lastSentAtMs: Double = 0
    private var history: [[String: Any]] = []

    var onStateChange: ((_ listening: Bool, _ statusText: String) -> Void)?
    var onPartialTranscript: ((_ text: String) -> Void)?
    var onFinalTranscript: ((_ text: String, _ dispatched: Bool) -> Void)?

    override init() {
        super.init()
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId))
    }

    func permissionsSummary() -> [String: Any] {
        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        return [
            "speech": speechStatusString(speechStatus),
            "microphone": micStatusString(micStatus),
            "on_device_supported": recognizer?.supportsOnDeviceRecognition ?? false,
            "locale": localeId
        ]
    }

    func statusSummary() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "listening": isListening,
            "locale": localeId,
            "auto_send_to_antigravity": autoSendToAntigravity,
            "silence_timeout_sec": silenceTimeoutSec,
            "current_transcript": currentTranscript,
            "last_transcript": lastFinalTranscript,
            "last_error": lastError as Any,
            "last_sent_at_ms": lastSentAtMs,
            "history_count": history.count,
            "permissions": permissionsSummary()
        ]
    }

    func recentHistory(limit: Int = 10) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return Array(history.suffix(limit))
    }

    func configure(locale: String? = nil, autoSend: Bool? = nil, silenceSec: Double? = nil) {
        lock.lock()
        if let loc = locale, !loc.isEmpty {
            localeId = loc
            recognizer = SFSpeechRecognizer(locale: Locale(identifier: loc))
        }
        if let a = autoSend { autoSendToAntigravity = a }
        if let s = silenceSec { silenceTimeoutSec = max(0.6, min(4.0, s)) }
        lock.unlock()
    }

    func isCurrentlyListening() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isListening
    }

    func toggle() {
        if isCurrentlyListening() {
            stopAndCommit()
        } else {
            startListening()
        }
    }

    func cancelListening() {
        DispatchQueue.main.async {
            self.silenceTimer?.invalidate()
            self.silenceTimer = nil
            self.lock.lock()
            self.sessionId += 1
            self.isListening = false
            self.currentTranscript = ""
            self.lock.unlock()
            self.teardownAudio()
            self.onPartialTranscript?("")
            self.onStateChange?(false, "AGY Skydive • Ready")
        }
    }

    func requestPermissions(completion: @escaping (Bool, String) -> Void) {
        let curSpeech = SFSpeechRecognizer.authorizationStatus()
        let curMic = AVCaptureDevice.authorizationStatus(for: .audio)
        if curSpeech == .authorized && curMic == .authorized {
            completion(true, "authorized")
            return
        }
        SFSpeechRecognizer.requestAuthorization { speechAuth in
            guard speechAuth == .authorized else {
                completion(false, "speech_permission_\(self.speechStatusString(speechAuth))")
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { micGranted in
                if micGranted {
                    completion(true, "authorized")
                } else {
                    completion(false, "microphone_permission_denied")
                }
            }
        }
    }

    func startListening(completion: ((Bool, String) -> Void)? = nil) {
        if isCurrentlyListening() {
            completion?(true, "already_listening")
            return
        }

        requestPermissions { [weak self] granted, reason in
            guard let self = self else { return }
            guard granted else {
                self.lock.lock()
                self.lastError = reason
                self.lock.unlock()
                DispatchQueue.main.async {
                    self.onStateChange?(false, "Mic/Speech Permission Needed")
                    self.onPartialTranscript?("需要麦克风与语音识别权限：\(reason)")
                }
                completion?(false, reason)
                return
            }
            DispatchQueue.main.async {
                let res = self.beginAudioSession()
                completion?(res.0, res.1)
            }
        }
    }

    private func beginAudioSession() -> (Bool, String) {
        teardownAudio()

        guard let rec = recognizer, rec.isAvailable else {
            lock.lock()
            lastError = "speech_recognizer_unavailable"
            lock.unlock()
            onStateChange?(false, "Speech Unavailable")
            return (false, "speech_recognizer_unavailable")
        }

        lock.lock()
        sessionId += 1
        let mySessionId = sessionId
        isListening = true
        currentTranscript = ""
        lastError = nil
        lock.unlock()

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        // Let macOS automatically select on-device or system recognition so missing offline packs never fail
        req.requiresOnDeviceRecognition = false
        if #available(macOS 13.0, *) {
            req.addsPunctuation = true
        }
        recognitionRequest = req

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 && format.channelCount > 0 else {
            lock.lock()
            isListening = false
            lastError = "no_audio_input_device"
            lock.unlock()
            onStateChange?(false, "No Microphone Input")
            return (false, "no_audio_input_device")
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
        } catch {
            teardownAudio()
            lock.lock()
            isListening = false
            lastError = "audio_engine_error: \(error.localizedDescription)"
            lock.unlock()
            onStateChange?(false, "Audio Start Failed")
            return (false, "audio_engine_error: \(error.localizedDescription)")
        }

        onStateChange?(true, "Listening (\(localeId))...")
        onPartialTranscript?("正在聆听，请直接说话… (说完停顿 1.5s 自动发送 / Esc 取消)")

        recognitionTask = rec.recognitionTask(with: req) { [weak self] result, error in
            guard let self = self else { return }

            self.lock.lock()
            let validSession = (self.sessionId == mySessionId && self.isListening)
            let silenceSec = self.silenceTimeoutSec
            self.lock.unlock()
            guard validSession else { return }

            if let res = result {
                let text = res.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    self.lock.lock()
                    self.currentTranscript = text
                    self.lock.unlock()

                    DispatchQueue.main.async {
                        self.onPartialTranscript?(text)
                        self.resetSilenceTimer(seconds: silenceSec)
                    }
                }
                if res.isFinal {
                    DispatchQueue.main.async {
                        self.stopAndCommit()
                    }
                }
            } else if let err = error {
                let nsErr = err as NSError
                let errMsg = "\(nsErr.domain)(\(nsErr.code)): \(nsErr.localizedDescription)"
                self.lock.lock()
                let hasText = !self.currentTranscript.isEmpty
                self.lastError = errMsg
                self.lock.unlock()

                DispatchQueue.main.async {
                    if hasText {
                        self.stopAndCommit()
                    } else {
                        // Cleanly close and surface the exact reason on the subtitle bar
                        self.silenceTimer?.invalidate()
                        self.silenceTimer = nil
                        self.lock.lock()
                        if self.sessionId == mySessionId {
                            self.isListening = false
                        }
                        self.lock.unlock()
                        self.teardownAudio()
                        self.onStateChange?(false, "Voice Error")
                        self.onPartialTranscript?("语音识别提示：\(nsErr.localizedDescription) (code \(nsErr.code))")
                    }
                }
            }
        }

        return (true, "listening")
    }

    private func resetSilenceTimer(seconds: Double) {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.stopAndCommit()
        }
    }

    func stopAndCommit() {
        DispatchQueue.main.async {
            self.silenceTimer?.invalidate()
            self.silenceTimer = nil

            self.lock.lock()
            guard self.isListening else {
                self.lock.unlock()
                return
            }
            self.sessionId += 1
            self.isListening = false
            let finalText = self.currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            let shouldSend = self.autoSendToAntigravity
            self.currentTranscript = ""
            self.lock.unlock()

            self.teardownAudio()

            guard !finalText.isEmpty else {
                self.onPartialTranscript?("")
                self.onStateChange?(false, "AGY Skydive • Ready")
                return
            }

            self.lock.lock()
            self.lastFinalTranscript = finalText
            self.lastSentAtMs = nowMs()
            self.history.append([
                "text": finalText,
                "timestamp_ms": self.lastSentAtMs,
                "auto_sent": shouldSend
            ])
            if self.history.count > 30 {
                self.history.removeFirst(self.history.count - 30)
            }
            self.lock.unlock()

            if shouldSend {
                self.onStateChange?(false, "Sending to Antigravity...")
                DispatchQueue.global(qos: .userInteractive).async {
                    let ok = self.dispatchToAntigravity(text: finalText)
                    DispatchQueue.main.async {
                        self.onFinalTranscript?(finalText, ok)
                        self.onStateChange?(false, ok ? "Sent to Antigravity" : "Copied (⌘V to Paste)")
                    }
                }
            } else {
                self.copyToClipboard(finalText)
                self.onFinalTranscript?(finalText, false)
                self.onStateChange?(false, "AGY Skydive • Ready")
            }
        }
    }

    private func teardownAudio() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    // MARK: - Dispatch Voice Command Directly into Antigravity Chat Input

    private func dispatchToAntigravity(text: String) -> Bool {
        // Always copy to clipboard first so text is never lost
        let hasAX = AXIsProcessTrusted()
        guard hasAX else {
            copyToClipboard(text)
            if let agy = findAntigravityApp() {
                agy.activate(options: [.activateIgnoringOtherApps])
            }
            return false
        }

        guard let agy = findAntigravityApp() else {
            copyToClipboard(text)
            return false
        }

        agy.activate(options: [.activateIgnoringOtherApps])
        usleep(120_000)

        let axApp = AXUIElementCreateApplication(agy.processIdentifier)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        if let inputCenter = locateChatInputPoint(axApp: axApp) {
            postTaggedClick(at: inputCenter)
            usleep(60_000)
        } else if let winRect = mainWindowRect(axApp: axApp) {
            let fallbackPt = CGPoint(x: winRect.midX, y: winRect.maxY - 68)
            postTaggedClick(at: fallbackPt)
            usleep(60_000)
        }

        var previousClip: String? = nil
        DispatchQueue.main.sync {
            let pb = NSPasteboard.general
            previousClip = pb.string(forType: .string)
            pb.clearContents()
            pb.setString(text, forType: .string)
        }

        postTaggedKey(code: 9, flags: .maskCommand) // Cmd+V
        usleep(75_000)
        postTaggedKey(code: 36, flags: []) // Return

        if let prev = previousClip {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(prev, forType: .string)
            }
        }
        return true
    }

    private func findAntigravityApp() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first {
            ($0.bundleIdentifier?.lowercased().contains("antigravity") ?? false) ||
            ($0.localizedName?.lowercased() == "antigravity")
        }
    }

    private func copyToClipboard(_ text: String) {
        DispatchQueue.main.async {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
    }

    private func mainWindowRect(axApp: AXUIElement) -> CGRect? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &ref) == .success ||
              AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &ref) == .success,
              let win = ref else { return nil }
        return axRect(win as! AXUIElement)
    }

    private func locateChatInputPoint(axApp: AXUIElement) -> CGPoint? {
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winRef) == .success ||
              AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &winRef) == .success,
              let root = winRef else { return nil }

        let deadline = nowMs() + 90.0
        var queue: [(AXUIElement, Int)] = [(root as! AXUIElement, 0)]
        var idx = 0
        var bestRect: CGRect? = nil

        while idx < queue.count && idx < 450 {
            if (idx & 0x0F) == 0 && nowMs() > deadline { break }
            let (el, depth) = queue[idx]
            idx += 1

            var roleRef: CFTypeRef?
            let role = (AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success ? (roleRef as? String) : nil) ?? ""

            if role == "AXTextArea" || role == "AXTextField" {
                if let r = axRect(el), r.width >= 180, r.height >= 20 {
                    if bestRect == nil || r.midY > bestRect!.midY {
                        bestRect = r
                    }
                }
            }

            if depth < 14 {
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement] {
                    for c in children.prefix(60) {
                        queue.append((c, depth + 1))
                    }
                }
            }
        }

        if let r = bestRect {
            return CGPoint(x: r.midX, y: r.midY)
        }
        return nil
    }

    private func axRect(_ el: AXUIElement) -> CGRect? {
        var pRef: CFTypeRef?
        var sRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sRef) == .success,
              let pVal = pRef, let sVal = sRef else { return nil }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        AXValueGetValue(pVal as! AXValue, .cgPoint, &pt)
        AXValueGetValue(sVal as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    private func postTaggedClick(at pt: CGPoint) {
        if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left) {
            down.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
            down.post(tap: .cghidEventTap)
        }
        usleep(12_000)
        if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
            up.setIntegerValueField(.eventSourceUserData, value: SKYDIVE_MAGIC_USER_DATA)
            up.post(tap: .cghidEventTap)
        }
    }

    private func postTaggedKey(code: CGKeyCode, flags: CGEventFlags) {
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
    }

    private func speechStatusString(_ s: SFSpeechRecognizerAuthorizationStatus) -> String {
        switch s {
        case .authorized: return "OK"
        case .denied: return "DENIED"
        case .restricted: return "RESTRICTED"
        case .notDetermined: return "NOT_DETERMINED"
        @unknown default: return "UNKNOWN"
        }
    }

    private func micStatusString(_ s: AVAuthorizationStatus) -> String {
        switch s {
        case .authorized: return "OK"
        case .denied: return "DENIED"
        case .restricted: return "RESTRICTED"
        case .notDetermined: return "NOT_DETERMINED"
        @unknown default: return "UNKNOWN"
        }
    }
}
