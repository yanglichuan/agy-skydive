import Foundation
import AppKit
import CoreGraphics

/// Skydive's native macOS visual overlay layer:
/// - Click-through full-screen transparent NSWindow (`sharingType = .none` so SCStream ignores it!)
/// - Animated glowing AI cursor with smooth easing & action badge
/// - Expanding cyan click ripple rings
/// - "Teaching / Guide Mode" annotations: highlight boxes, pulsing circles, arrows, callout pills, spotlight dimmer
/// - Compact clickable Top-Center Floating Control Pill with live status + red STOP button
final class OverlayHUDController: NSObject {
    private var canvasWindow: NSWindow?
    private var canvasView: SkydiveCanvasView?
    private var hudWindow: NSPanel?
    private var subtitleWindow: NSPanel?
    private var subtitleLabel: NSTextField?
    private var subtitleHideWorkItem: DispatchWorkItem?
    private var statusLabel: NSTextField?
    private var badgeLabel: NSTextField?
    private var micButton: NSButton?
    private var dotView: NSView?

    private var hudVisible: Bool = true
    private var cursorVisible: Bool = true
    private var onStopClicked: (() -> Void)?
    private var onMicClicked: (() -> Void)?

    func setup(onStop: @escaping () -> Void, onMic: @escaping () -> Void) {
        self.onStopClicked = onStop
        self.onMicClicked = onMic
        DispatchQueue.main.async {
            self.createCanvasWindow()
            self.createControlPill()
            self.createSubtitleBar()
        }
    }

    private func createCanvasWindow() {
        guard let screen = NSScreen.main else { return }
        let win = NSWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.level = .screenSaver
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        win.sharingType = .none

        let view = SkydiveCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size))
        win.contentView = view
        win.orderFrontRegardless()

        canvasWindow = win
        canvasView = view
    }

    private func createControlPill() {
        guard let screen = NSScreen.main else { return }
        let pillW: CGFloat = 356
        let pillH: CGFloat = 36
        let x = screen.frame.midX - pillW / 2
        let y = screen.visibleFrame.maxY - pillH - 8

        let panel = NSPanel(
            contentRect: NSRect(x: x, y: y, width: pillW, height: pillH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.sharingType = .none
        panel.isMovableByWindowBackground = true

        let container = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: pillW, height: pillH))
        container.material = .hudWindow
        container.blendingMode = .behindWindow
        container.state = .active
        container.wantsLayer = true
        container.layer?.cornerRadius = pillH / 2
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor(calibratedRed: 0.15, green: 0.85, blue: 1.0, alpha: 0.45).cgColor

        let dot = NSView(frame: NSRect(x: 13, y: 13, width: 10, height: 10))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.layer?.backgroundColor = NSColor(calibratedRed: 0.1, green: 0.92, blue: 0.65, alpha: 1.0).cgColor
        container.addSubview(dot)
        dotView = dot

        let status = NSTextField(labelWithString: "AGY Skydive • Ready")
        status.frame = NSRect(x: 29, y: 9, width: 148, height: 18)
        status.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        status.textColor = .white
        status.lineBreakMode = .byTruncatingTail
        container.addSubview(status)
        statusLabel = status

        let badge = NSTextField(labelWithString: "LIVE")
        badge.frame = NSRect(x: 180, y: 10, width: 42, height: 16)
        badge.alignment = .center
        badge.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .bold)
        badge.textColor = NSColor(calibratedRed: 0.2, green: 0.95, blue: 1.0, alpha: 1.0)
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor(calibratedRed: 0.0, green: 0.55, blue: 0.75, alpha: 0.28).cgColor
        badge.layer?.cornerRadius = 6
        container.addSubview(badge)
        badgeLabel = badge

        // Native Speech Mic Toggle Button (click or press Option+Space)
        let micBtn = NSButton(frame: NSRect(x: 228, y: 7, width: 70, height: 22))
        micBtn.bezelStyle = .rounded
        micBtn.isBordered = false
        micBtn.wantsLayer = true
        micBtn.layer?.backgroundColor = NSColor(calibratedRed: 0.06, green: 0.56, blue: 0.88, alpha: 0.92).cgColor
        micBtn.layer?.cornerRadius = 11
        micBtn.attributedTitle = NSAttributedString(
            string: "🎤 ⌥␣",
            attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 10.5, weight: .bold)]
        )
        micBtn.target = self
        micBtn.action = #selector(micButtonPressed)
        container.addSubview(micBtn)
        micButton = micBtn

        let stopBtn = NSButton(frame: NSRect(x: pillW - 52, y: 7, width: 44, height: 22))
        stopBtn.title = "Stop"
        stopBtn.bezelStyle = .rounded
        stopBtn.isBordered = false
        stopBtn.wantsLayer = true
        stopBtn.layer?.backgroundColor = NSColor(calibratedRed: 0.92, green: 0.22, blue: 0.28, alpha: 0.92).cgColor
        stopBtn.layer?.cornerRadius = 11
        stopBtn.attributedTitle = NSAttributedString(
            string: "Stop",
            attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 10.5, weight: .bold)]
        )
        stopBtn.target = self
        stopBtn.action = #selector(stopButtonPressed)
        container.addSubview(stopBtn)

        panel.contentView = container
        // Show floating pill so user can click Mic (or press Option+Space) anytime
        if hudVisible {
            panel.orderFrontRegardless()
        }
        hudWindow = panel
    }

    private func createSubtitleBar() {
        guard let screen = NSScreen.main else { return }
        let barW: CGFloat = 560
        let barH: CGFloat = 40
        let x = screen.frame.midX - barW / 2
        let y = screen.visibleFrame.maxY - 36 - 8 - barH - 8

        let panel = NSPanel(
            contentRect: NSRect(x: x, y: y, width: barW, height: barH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.sharingType = .none

        let container = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: barW, height: barH))
        container.material = .hudWindow
        container.blendingMode = .behindWindow
        container.state = .active
        container.wantsLayer = true
        container.layer?.cornerRadius = 12
        container.layer?.borderWidth = 1.2
        container.layer?.borderColor = NSColor(calibratedRed: 0.22, green: 0.85, blue: 1.0, alpha: 0.55).cgColor

        let lbl = NSTextField(labelWithString: "")
        lbl.frame = NSRect(x: 16, y: 10, width: barW - 32, height: 20)
        lbl.alignment = .center
        lbl.font = NSFont.systemFont(ofSize: 13.5, weight: .medium)
        lbl.textColor = .white
        lbl.lineBreakMode = .byTruncatingHead
        container.addSubview(lbl)

        panel.contentView = container
        panel.orderOut(nil)
        subtitleWindow = panel
        subtitleLabel = lbl
    }

    @objc private func micButtonPressed() {
        onMicClicked?()
    }

    @objc private func stopButtonPressed() {
        onStopClicked?()
        updateStatus("Stopped by User", badge: "STOP", color: NSColor.systemRed, showPill: true)
    }

    func setVoiceListening(_ listening: Bool) {
        DispatchQueue.main.async {
            guard let btn = self.micButton else { return }
            if listening {
                btn.layer?.backgroundColor = NSColor(calibratedRed: 0.95, green: 0.25, blue: 0.35, alpha: 0.98).cgColor
                btn.attributedTitle = NSAttributedString(
                    string: "● 聆听中",
                    attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 10.5, weight: .bold)]
                )
            } else {
                btn.layer?.backgroundColor = NSColor(calibratedRed: 0.06, green: 0.56, blue: 0.88, alpha: 0.92).cgColor
                btn.attributedTitle = NSAttributedString(
                    string: "🎤 ⌥␣",
                    attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 10.5, weight: .bold)]
                )
            }
            if self.hudVisible {
                self.hudWindow?.orderFrontRegardless()
            }
        }
    }

    func showSubtitle(_ text: String, accent: NSColor? = nil, autoHideSec: Double = 0) {
        DispatchQueue.main.async {
            self.subtitleHideWorkItem?.cancel()
            self.subtitleHideWorkItem = nil

            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                self.subtitleWindow?.orderOut(nil)
                return
            }

            self.subtitleLabel?.stringValue = trimmed
            if let acc = accent {
                self.subtitleWindow?.contentView?.layer?.borderColor = acc.withAlphaComponent(0.75).cgColor
            }
            self.subtitleWindow?.orderFrontRegardless()

            if autoHideSec > 0 {
                let work = DispatchWorkItem { [weak self] in
                    self?.subtitleWindow?.orderOut(nil)
                }
                self.subtitleHideWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + autoHideSec, execute: work)
            }
        }
    }

    func setConfig(hudVisible: Bool, cursorVisible: Bool) {
        DispatchQueue.main.async {
            self.hudVisible = hudVisible
            self.cursorVisible = cursorVisible
            if !hudVisible {
                self.hudWindow?.orderOut(nil)
            }
            if !cursorVisible {
                self.canvasView?.hideCursor()
            }
        }
    }

    func updateStatus(_ text: String, badge: String? = nil, color: NSColor? = nil, showPill: Bool = true) {
        DispatchQueue.main.async {
            self.statusLabel?.stringValue = text
            if let b = badge { self.badgeLabel?.stringValue = b }
            if let c = color { self.dotView?.layer?.backgroundColor = c.cgColor }
            if showPill && self.hudVisible {
                self.hudWindow?.orderFrontRegardless()
            }
        }
    }

    func hidePill() {
        DispatchQueue.main.async {
            self.hudWindow?.orderOut(nil)
        }
    }

    func moveCursor(toTopLeftPoint pt: CGPoint, label: String? = nil) {
        DispatchQueue.main.async {
            guard self.cursorVisible else { return }
            self.canvasView?.setCursor(topLeftPoint: pt, badge: label)
        }
    }

    func showClickRipple(atTopLeftPoint pt: CGPoint) {
        DispatchQueue.main.async {
            guard self.cursorVisible else { return }
            self.canvasView?.addRipple(topLeftPoint: pt)
        }
    }

    func hideCursor() {
        DispatchQueue.main.async {
            self.canvasView?.hideCursor()
        }
    }

    func setAnnotations(_ items: [ResolvedAnnotation], clearExisting: Bool) {
        DispatchQueue.main.async {
            self.canvasView?.applyAnnotations(items, clearExisting: clearExisting)
            if !items.isEmpty && self.hudVisible {
                self.hudWindow?.orderFrontRegardless()
            }
        }
    }

    func clearAnnotations() {
        DispatchQueue.main.async {
            self.canvasView?.clearAnnotations()
        }
    }
}

struct ResolvedAnnotation {
    let id: String
    let kind: String
    let rect: CGRect
    let fromPoint: CGPoint?
    let toPoint: CGPoint?
    let text: String?
    let color: NSColor
    let stepNumber: Int?
    let expiresAtMs: Double?
}

struct ClickRipple {
    let point: CGPoint
    let createdAtMs: Double
}

final class SkydiveCanvasView: NSView {
    private var cursorActive = false
    private var cursorPos: CGPoint = .zero
    private var cursorBadge: String? = nil
    private var cursorLastMovedMs: Double = 0

    private var ripples: [ClickRipple] = []
    private var annotations: [ResolvedAnnotation] = []
    private var timer: Timer?

    override var isFlipped: Bool { true } // Top-left logical coordinates matching CGEvent & AXUIElement!

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func ensureAnimationTimer() {
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                self?.tick()
            }
        }
    }

    private func tick() {
        let now = nowMs()
        ripples.removeAll { now - $0.createdAtMs > 550 }
        annotations.removeAll { ann in
            if let exp = ann.expiresAtMs, now > exp { return true }
            return false
        }
        if cursorActive && (now - cursorLastMovedMs > 4500) {
            cursorActive = false
        }

        needsDisplay = true

        if !cursorActive && ripples.isEmpty && annotations.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    func setCursor(topLeftPoint: CGPoint, badge: String?) {
        cursorPos = topLeftPoint
        cursorBadge = badge
        cursorActive = true
        cursorLastMovedMs = nowMs()
        ensureAnimationTimer()
        needsDisplay = true
    }

    func hideCursor() {
        cursorActive = false
        needsDisplay = true
    }

    func addRipple(topLeftPoint: CGPoint) {
        ripples.append(ClickRipple(point: topLeftPoint, createdAtMs: nowMs()))
        ensureAnimationTimer()
        needsDisplay = true
    }

    func applyAnnotations(_ items: [ResolvedAnnotation], clearExisting: Bool) {
        if clearExisting { annotations.removeAll() }
        annotations.append(contentsOf: items)
        ensureAnimationTimer()
        needsDisplay = true
    }

    func clearAnnotations() {
        annotations.removeAll()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let now = nowMs()
        let pulse = 0.5 + 0.5 * sin(now / 260.0)

        // 1. Spotlight dimmer (if any spotlight annotation exists)
        let spotlights = annotations.filter { $0.kind == "spotlight" }
        if !spotlights.isEmpty {
            ctx.saveGState()
            let path = CGMutablePath()
            path.addRect(bounds)
            for sp in spotlights {
                let hole = sp.rect.insetBy(dx: -8, dy: -8)
                path.addRoundedRect(in: hole, cornerWidth: 12, cornerHeight: 12)
            }
            ctx.addPath(path)
            ctx.setFillColor(NSColor(calibratedWhite: 0.0, alpha: 0.42).cgColor)
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()
        }

        // 2. Teaching / Guide Annotations
        for ann in annotations {
            ctx.saveGState()
            let strokeColor = ann.color

            switch ann.kind {
            case "box", "highlight", "spotlight":
                let r = ann.rect.insetBy(dx: -4, dy: -4)
                let rounded = NSBezierPath(roundedRect: r, xRadius: 9, yRadius: 9)
                strokeColor.withAlphaComponent(0.14 + 0.08 * pulse).setFill()
                rounded.fill()
                strokeColor.withAlphaComponent(0.95).setStroke()
                rounded.lineWidth = 2.6
                rounded.stroke()

            case "circle":
                let radius = max(ann.rect.width, ann.rect.height) * 0.55 + CGFloat(pulse * 5.0)
                let center = CGPoint(x: ann.rect.midX, y: ann.rect.midY)
                let circleRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                let oval = NSBezierPath(ovalIn: circleRect)
                strokeColor.withAlphaComponent(0.92).setStroke()
                oval.lineWidth = 3.0
                oval.stroke()

            case "arrow":
                if let p1 = ann.fromPoint, let p2 = ann.toPoint {
                    let line = NSBezierPath()
                    line.move(to: p1)
                    line.line(to: p2)
                    strokeColor.setStroke()
                    line.lineWidth = 3.2
                    line.lineCapStyle = .round
                    line.stroke()

                    // Arrowhead
                    let angle = atan2(p2.y - p1.y, p2.x - p1.x)
                    let headLen: CGFloat = 14
                    let head = NSBezierPath()
                    head.move(to: p2)
                    head.line(to: CGPoint(x: p2.x - headLen * cos(angle - .pi / 6), y: p2.y - headLen * sin(angle - .pi / 6)))
                    head.line(to: CGPoint(x: p2.x - headLen * cos(angle + .pi / 6), y: p2.y - headLen * sin(angle + .pi / 6)))
                    head.close()
                    strokeColor.setFill()
                    head.fill()
                }
            default:
                break
            }

            // Callout label pill
            if let text = ann.text, !text.isEmpty {
                let prefix = ann.stepNumber != nil ? "[\(ann.stepNumber!)] " : ""
                let fullText = prefix + text
                let anchor = ann.kind == "arrow" ? (ann.fromPoint ?? ann.rect.origin) : CGPoint(x: ann.rect.minX, y: max(36, ann.rect.minY - 30))
                drawPillText(fullText, at: anchor, accent: strokeColor)
            }
            ctx.restoreGState()
        }

        // 3. Expanding Click Ripples
        for rip in ripples {
            let progress = CGFloat((now - rip.createdAtMs) / 550.0)
            guard progress >= 0 && progress <= 1 else { continue }
            let radius = 8.0 + progress * 36.0
            let alpha = (1.0 - progress) * 0.9
            let r = CGRect(x: rip.point.x - radius, y: rip.point.y - radius, width: radius * 2, height: radius * 2)
            let ring = NSBezierPath(ovalIn: r)
            NSColor(calibratedRed: 0.1, green: 0.9, blue: 1.0, alpha: alpha).setStroke()
            ring.lineWidth = 2.8 * (1.0 - progress * 0.5)
            ring.stroke()
        }

        // 4. Dedicated Glowing Skydive AI Cursor
        if cursorActive {
            ctx.saveGState()
            let p = cursorPos
            // Soft outer halo
            let haloRect = CGRect(x: p.x - 16, y: p.y - 16, width: 32, height: 32)
            NSColor(calibratedRed: 0.08, green: 0.85, blue: 1.0, alpha: 0.24).setFill()
            NSBezierPath(ovalIn: haloRect).fill()

            // Crisp pointer triangle
            let pointer = NSBezierPath()
            pointer.move(to: p)
            pointer.line(to: CGPoint(x: p.x + 15, y: p.y + 11))
            pointer.line(to: CGPoint(x: p.x + 7, y: p.y + 12))
            pointer.line(to: CGPoint(x: p.x + 4, y: p.y + 20))
            pointer.close()

            NSColor(calibratedRed: 0.05, green: 0.88, blue: 1.0, alpha: 0.98).setFill()
            pointer.fill()
            NSColor.white.setStroke()
            pointer.lineWidth = 1.6
            pointer.stroke()

            if let badge = cursorBadge, !badge.isEmpty {
                drawPillText(badge, at: CGPoint(x: p.x + 18, y: p.y + 18), accent: NSColor(calibratedRed: 0.08, green: 0.85, blue: 1.0, alpha: 1.0))
            }
            ctx.restoreGState()
        }
    }

    private func drawPillText(_ text: String, at origin: CGPoint, accent: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let sz = str.size()
        let padX: CGFloat = 10
        let padY: CGFloat = 5
        let w = min(380, sz.width + padX * 2)
        let h = sz.height + padY * 2

        let clampedX = max(10, min(bounds.width - w - 10, origin.x))
        let clampedY = max(40, min(bounds.height - h - 10, origin.y))
        let rect = CGRect(x: clampedX, y: clampedY, width: w, height: h)

        let bg = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.90).setFill()
        bg.fill()
        accent.withAlphaComponent(0.85).setStroke()
        bg.lineWidth = 1.5
        bg.stroke()

        str.draw(in: CGRect(x: rect.minX + padX, y: rect.minY + padY, width: w - padX * 2, height: h - padY * 2))
    }
}

func parseHexColor(_ name: String?) -> NSColor {
    switch (name ?? "cyan").lowercased() {
    case "red", "danger": return NSColor(calibratedRed: 0.98, green: 0.28, blue: 0.34, alpha: 1.0)
    case "green", "success": return NSColor(calibratedRed: 0.16, green: 0.90, blue: 0.56, alpha: 1.0)
    case "amber", "yellow", "orange": return NSColor(calibratedRed: 1.0, green: 0.76, blue: 0.18, alpha: 1.0)
    case "purple", "violet": return NSColor(calibratedRed: 0.68, green: 0.42, blue: 1.0, alpha: 1.0)
    default: return NSColor(calibratedRed: 0.08, green: 0.88, blue: 1.0, alpha: 1.0)
    }
}
