import Foundation
import AppKit
import ScreenCaptureKit
import CoreMedia
import CoreImage
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Skydive's continuous live desktop video engine:
/// - Runs a persistent ScreenCaptureKit SCStream (10-30 FPS) keeping the latest desktop frame hot in RAM (0ms cold-start!).
/// - Computes a 16x16 tile luminance fingerprint on every incoming CVPixelBuffer (<0.4ms CPU on Apple Silicon)
///   to drive instant event-based frame-change & UI-settle detection (`waitForChangeAndSettle`).
/// - Encodes downscaled JPEG (full or crop) with optional Set-of-Mark (SoM) numbered overlays on demand (<15ms).
/// - Excludes our own overlay window/app so annotations & AI cursor never pollute the frame stream.
final class FrameEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    private let lock = NSLock()
    private let sampleQueue = DispatchQueue(label: "com.antigravity.skydive.frames", qos: .userInteractive)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private var stream: SCStream?
    private var isStreaming = false
    private var captureBackend = "idle"
    private var targetFps: Int = 20

    private var latestPixelBuffer: CVPixelBuffer?
    private var latestFrameTimeMs: Double = 0
    private var frameSeq: UInt64 = 0
    private var fpsWindowStartMs: Double = nowMs()
    private var fpsFrameCount: Int = 0
    private var measuredFps: Double = 0

    // 16x16 tile fingerprint for ultra-fast delta detection
    private let gridCols = 16
    private let gridRows = 16
    private var prevTiles: [Int] = []
    private var lastChangedRatio: Double = 0
    private var lastChangedBBox: RectBox? = nil
    private var lastSignificantChangeMs: Double = 0

    private var logicalScreenWidth: Double = 1440
    private var logicalScreenHeight: Double = 900

    private var changeWaiters: [DispatchSemaphore] = []

    override init() {
        super.init()
        if let main = NSScreen.main {
            logicalScreenWidth = Double(main.frame.width)
            logicalScreenHeight = Double(main.frame.height)
        }
    }

    func hasScreenPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    func startStream(fps: Int = 20, completion: ((Bool, String) -> Void)? = nil) {
        lock.lock()
        targetFps = max(5, min(30, fps))
        if isStreaming {
            lock.unlock()
            completion?(true, "already_streaming")
            return
        }
        lock.unlock()

        guard CGPreflightScreenCaptureAccess() else {
            lock.lock()
            captureBackend = "no_permission"
            lock.unlock()
            completion?(false, "screen_recording_permission_required")
            return
        }

        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            guard let self = self else { return }
            if let error = error {
                self.lock.lock()
                self.captureBackend = "cg_fallback"
                self.lock.unlock()
                completion?(false, "sck_error: \(error.localizedDescription)")
                return
            }
            guard let content = content, let display = content.displays.first else {
                completion?(false, "no_display_found")
                return
            }

            let myPid = ProcessInfo.processInfo.processIdentifier
            let excludedApps = content.applications.filter { $0.processID == myPid }
            let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

            let config = SCStreamConfiguration()
            // Capture at logical 1x resolution (max 1920 wide) for ultra-fast processing & low memory
            let logicalW = Double(display.width)
            let logicalH = Double(display.height)
            let scale = min(1.0, 1920.0 / max(1.0, logicalW))
            config.width = max(640, Int((logicalW * scale).rounded()) & ~1)
            config.height = max(360, Int((logicalH * scale).rounded()) & ~1)
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(self.targetFps))
            config.queueDepth = 3
            config.showsCursor = false
            config.pixelFormat = kCVPixelFormatType_32BGRA

            self.lock.lock()
            self.logicalScreenWidth = logicalW
            self.logicalScreenHeight = logicalH
            self.lock.unlock()

            let scStream = SCStream(filter: filter, configuration: config, delegate: self)
            do {
                try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.sampleQueue)
                scStream.startCapture { err in
                    if let err = err {
                        self.lock.lock()
                        self.isStreaming = false
                        self.captureBackend = "cg_fallback"
                        self.lock.unlock()
                        completion?(false, "start_capture_failed: \(err.localizedDescription)")
                    } else {
                        self.lock.lock()
                        self.stream = scStream
                        self.isStreaming = true
                        self.captureBackend = "ScreenCaptureKit"
                        self.fpsWindowStartMs = nowMs()
                        self.fpsFrameCount = 0
                        self.lock.unlock()
                        completion?(true, "streaming")
                    }
                }
            } catch {
                self.lock.lock()
                self.captureBackend = "cg_fallback"
                self.lock.unlock()
                completion?(false, "add_output_failed: \(error.localizedDescription)")
            }
        }
    }

    func stopStream() {
        lock.lock()
        let active = stream
        stream = nil
        isStreaming = false
        measuredFps = 0
        captureBackend = "idle"
        lock.unlock()

        active?.stopCapture { _ in }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let now = nowMs()
        let tiles = computeTileFingerprint(pixelBuffer: pb)

        var waitersToSignal: [DispatchSemaphore] = []

        lock.lock()
        latestPixelBuffer = pb
        latestFrameTimeMs = now
        frameSeq &+= 1
        fpsFrameCount += 1
        let dt = now - fpsWindowStartMs
        if dt >= 1000.0 {
            measuredFps = (Double(fpsFrameCount) * 1000.0 / dt * 10).rounded() / 10
            fpsFrameCount = 0
            fpsWindowStartMs = now
        }

        if prevTiles.count == tiles.count && !tiles.isEmpty {
            var changedCount = 0
            var minC = gridCols, maxC = -1, minR = gridRows, maxR = -1
            for r in 0..<gridRows {
                for c in 0..<gridCols {
                    let idx = r * gridCols + c
                    if abs(tiles[idx] - prevTiles[idx]) > 6 {
                        changedCount += 1
                        if c < minC { minC = c }
                        if c > maxC { maxC = c }
                        if r < minR { minR = r }
                        if r > maxR { maxR = r }
                    }
                }
            }
            let ratio = Double(changedCount) / Double(gridCols * gridRows)
            lastChangedRatio = (ratio * 1000).rounded() / 1000
            if changedCount > 0 {
                let tileW = logicalScreenWidth / Double(gridCols)
                let tileH = logicalScreenHeight / Double(gridRows)
                lastChangedBBox = RectBox(
                    x: Double(minC) * tileW,
                    y: Double(minR) * tileH,
                    w: Double(maxC - minC + 1) * tileW,
                    h: Double(maxR - minR + 1) * tileH
                )
                lastSignificantChangeMs = now
            }
        }
        prevTiles = tiles
        if !changeWaiters.isEmpty {
            waitersToSignal = changeWaiters
            changeWaiters.removeAll()
        }
        lock.unlock()

        for sem in waitersToSignal {
            sem.signal()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        isStreaming = false
        captureBackend = "stopped_error"
        self.stream = nil
        lock.unlock()
    }

    private func computeTileFingerprint(pixelBuffer: CVPixelBuffer) -> [Int] {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return [] }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width >= gridCols && height >= gridRows else { return [] }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var tiles = [Int](repeating: 0, count: gridCols * gridRows)
        let cellW = width / gridCols
        let cellH = height / gridRows

        // Sample 4 interior points per tile -> 1024 pixel reads total (<0.15ms!)
        for r in 0..<gridRows {
            let y1 = r * cellH + cellH / 3
            let y2 = r * cellH + (cellH * 2) / 3
            let row1 = y1 * bytesPerRow
            let row2 = y2 * bytesPerRow
            for c in 0..<gridCols {
                let x1 = c * cellW + cellW / 3
                let x2 = c * cellW + (cellW * 2) / 3
                let o1 = row1 + x1 * 4
                let o2 = row1 + x2 * 4
                let o3 = row2 + x1 * 4
                let o4 = row2 + x2 * 4
                // Approximate luminance from BGRA: (B + 2*G + R) >> 2
                let l1 = (Int(ptr[o1]) + (Int(ptr[o1 + 1]) << 1) + Int(ptr[o1 + 2])) >> 2
                let l2 = (Int(ptr[o2]) + (Int(ptr[o2 + 1]) << 1) + Int(ptr[o2 + 2])) >> 2
                let l3 = (Int(ptr[o3]) + (Int(ptr[o3 + 1]) << 1) + Int(ptr[o3 + 2])) >> 2
                let l4 = (Int(ptr[o4]) + (Int(ptr[o4 + 1]) << 1) + Int(ptr[o4 + 2])) >> 2
                tiles[r * gridCols + c] = (l1 + l2 + l3 + l4) >> 2
            }
        }
        return tiles
    }

    // MARK: - Event-Driven UI Settle Wait (Replaces Dumb sleep(2000)!)

    func waitForChangeAndSettle(timeoutMs: Int = 1400, settleMs: Int = 110, checkCancel: () -> Bool) -> (changed: Bool, waitedMs: Double) {
        let start = nowMs()
        let deadline = start + Double(max(60, timeoutMs))

        lock.lock()
        let streaming = isStreaming
        let startChangeMs = lastSignificantChangeMs
        lock.unlock()

        if !streaming {
            // Short adaptive pause when stream isn't running
            let pause = min(Double(settleMs), 120.0)
            let end = start + pause
            while nowMs() < end {
                if checkCancel() { return (false, nowMs() - start) }
                usleep(12_000)
            }
            return (false, nowMs() - start)
        }

        var sawChange = false
        var lastChangeSeen = startChangeMs

        while nowMs() < deadline {
            if checkCancel() {
                return (sawChange, nowMs() - start)
            }

            let sem = DispatchSemaphore(value: 0)
            lock.lock()
            changeWaiters.append(sem)
            lock.unlock()

            _ = sem.wait(timeout: .now() + .milliseconds(45))

            let now = nowMs()
            lock.lock()
            let curChange = lastSignificantChangeMs
            lock.unlock()

            if curChange > lastChangeSeen {
                sawChange = true
                lastChangeSeen = curChange
            }

            if sawChange && (now - lastChangeSeen) >= Double(settleMs) {
                return (true, (now - start).rounded())
            }
            // If nothing changed after 350ms on a quick interaction, don't stall needlessly
            if !sawChange && (now - start) >= min(Double(timeoutMs), 420.0) {
                return (false, (now - start).rounded())
            }
        }

        return (sawChange, (nowMs() - start).rounded())
    }

    // MARK: - Delta & Frame Snapshots

    func deltaInfo() -> FrameDeltaInfo {
        lock.lock()
        defer { lock.unlock() }
        let age = latestFrameTimeMs > 0 ? max(0, (nowMs() - latestFrameTimeMs).rounded()) : -1
        return FrameDeltaInfo(
            streamActive: isStreaming,
            captureBackend: captureBackend,
            fps: measuredFps,
            frameSeq: frameSeq,
            frameAgeMs: age,
            changedRatio: lastChangedRatio,
            changedBBox: lastChangedBBox,
            screenWidth: logicalScreenWidth,
            screenHeight: logicalScreenHeight
        )
    }

    func captureJPEG(
        maxWidth: Int = 1280,
        quality: Double = 0.72,
        cropBox: RectBox? = nil,
        somElements: [UIElementNode]? = nil,
        savePath: String? = nil,
        includeBase64: Bool = true
    ) -> CapturedFramePayload? {
        let t0 = nowMs()

        // 1. Pull hot frame from ScreenCaptureKit ring buffer (0ms capture!) or CG fallback
        guard let cgImage = grabCurrentCGImage() else { return nil }

        lock.lock()
        let logW = logicalScreenWidth
        let logH = logicalScreenHeight
        lock.unlock()

        var working = cgImage
        var effectiveCrop: RectBox? = nil

        // 2. Optional logical-coord crop
        if let crop = cropBox, crop.w > 8, crop.h > 8 {
            let sx = Double(cgImage.width) / max(1.0, logW)
            let sy = Double(cgImage.height) / max(1.0, logH)
            let pxRect = CGRect(
                x: max(0, crop.x * sx),
                y: max(0, crop.y * sy),
                width: min(Double(cgImage.width) - max(0, crop.x * sx), crop.w * sx),
                height: min(Double(cgImage.height) - max(0, crop.y * sy), crop.h * sy)
            ).integral
            if let cropped = cgImage.cropping(to: pxRect) {
                working = cropped
                effectiveCrop = crop
            }
        }

        // 3. Downscale to maxWidth + optionally draw crisp Set-of-Mark (SoM) tags
        let srcW = working.width
        let srcH = working.height
        let scale = srcW > maxWidth ? Double(maxWidth) / Double(srcW) : 1.0
        let dstW = max(1, Int((Double(srcW) * scale).rounded()))
        let dstH = max(1, Int((Double(srcH) * scale).rounded()))

        var somCount = 0
        let finalImage: CGImage
        if scale < 0.99 || (somElements != nil && !somElements!.isEmpty) {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            if let ctx = CGContext(
                data: nil,
                width: dstW,
                height: dstH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.draw(working, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))

                if let elements = somElements, !elements.isEmpty {
                    somCount = drawSetOfMark(
                        ctx: ctx,
                        dstW: Double(dstW),
                        dstH: Double(dstH),
                        logicalW: effectiveCrop?.w ?? logW,
                        logicalH: effectiveCrop?.h ?? logH,
                        offsetX: effectiveCrop?.x ?? 0,
                        offsetY: effectiveCrop?.y ?? 0,
                        elements: elements
                    )
                }
                finalImage = ctx.makeImage() ?? working
            } else {
                finalImage = working
            }
        } else {
            finalImage = working
        }

        // 4. Encode JPEG into memory
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: max(0.3, min(0.95, quality))]
        CGImageDestinationAddImage(dest, finalImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }

        let nsData = data as Data
        var saved: String? = nil
        if let sp = savePath, !sp.isEmpty {
            try? nsData.write(to: URL(fileURLWithPath: sp))
            saved = sp
        }

        return CapturedFramePayload(
            jpegBase64: includeBase64 ? nsData.base64EncodedString() : nil,
            savedPath: saved,
            width: finalImage.width,
            height: finalImage.height,
            logicalWidth: effectiveCrop?.w ?? logW,
            logicalHeight: effectiveCrop?.h ?? logH,
            cropBox: effectiveCrop,
            bytes: nsData.count,
            encodeMs: ((nowMs() - t0) * 10).rounded() / 10,
            somCount: somCount
        )
    }

    func runOCR(maxItems: Int = 80) -> [[String: Any]] {
        guard let cgImage = grabCurrentCGImage() else { return [] }
        lock.lock()
        let logW = logicalScreenWidth
        let logH = logicalScreenHeight
        lock.unlock()

        var results: [[String: Any]] = []
        let request = VNRecognizeTextRequest { req, _ in
            guard let observations = req.results as? [VNRecognizedTextObservation] else { return }
            for obs in observations.prefix(maxItems) {
                guard let top = obs.topCandidates(1).first else { continue }
                let bb = obs.boundingBox
                // Vision origin is bottom-left normalized -> convert to top-left logical screen coords
                let x = (Double(bb.origin.x) * logW).rounded()
                let y = ((1.0 - Double(bb.origin.y + bb.size.height)) * logH).rounded()
                let w = (Double(bb.size.width) * logW).rounded()
                let h = (Double(bb.size.height) * logH).rounded()
                results.append([
                    "text": top.string,
                    "confidence": (Double(top.confidence) * 100).rounded() / 100,
                    "bounds": ["x": x, "y": y, "w": w, "h": h]
                ])
            }
        }
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["zh-Hans", "en-US"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([request])
        return results
    }

    private func grabCurrentCGImage() -> CGImage? {
        lock.lock()
        let pb = latestPixelBuffer
        lock.unlock()

        if let pb = pb {
            let ci = CIImage(cvPixelBuffer: pb)
            if let img = ciContext.createCGImage(ci, from: ci.extent) {
                return img
            }
        }

        guard CGPreflightScreenCaptureAccess() else { return nil }
        return CGDisplayCreateImage(CGMainDisplayID())
    }

    private func drawSetOfMark(
        ctx: CGContext,
        dstW: Double,
        dstH: Double,
        logicalW: Double,
        logicalH: Double,
        offsetX: Double,
        offsetY: Double,
        elements: [UIElementNode]
    ) -> Int {
        let sx = dstW / max(1.0, logicalW)
        let sy = dstH / max(1.0, logicalH)
        var drawn = 0

        // Flip into top-left coordinates for clean label drawing
        ctx.saveGState()
        ctx.translateBy(x: 0, y: dstH)
        ctx.scaleBy(x: 1, y: -1)

        let font = CTFontCreateWithName("Menlo-Bold" as CFString, 10.5, nil)

        for el in elements.prefix(65) {
            let rx = (el.bounds.x - offsetX) * sx
            let ry = (el.bounds.y - offsetY) * sy
            let rw = el.bounds.w * sx
            let rh = el.bounds.h * sy
            if rw < 6 || rh < 6 || rx + rw < 0 || ry + rh < 0 || rx > dstW || ry > dstH {
                continue
            }

            let box = CGRect(x: rx, y: ry, width: rw, height: rh)
            ctx.setStrokeColor(CGColor(red: 0.0, green: 0.85, blue: 1.0, alpha: 0.85))
            ctx.setLineWidth(1.5)
            ctx.stroke(box)

            // Tag pill
            let tag = el.id
            let pillW = Double(tag.count) * 7.2 + 8.0
            let pillH = 14.0
            let pillRect = CGRect(x: max(1, rx), y: max(1, ry - pillH), width: pillW, height: pillH)
            ctx.setFillColor(CGColor(red: 0.05, green: 0.12, blue: 0.22, alpha: 0.90))
            ctx.fill(pillRect)

            // Draw text unflipped inside pill
            ctx.saveGState()
            ctx.translateBy(x: pillRect.origin.x + 4, y: pillRect.origin.y + pillH - 3)
            ctx.scaleBy(x: 1, y: -1)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor(red: 0.2, green: 0.95, blue: 1.0, alpha: 1.0)
            ]
            let attrStr = NSAttributedString(string: tag, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            ctx.textPosition = .zero
            CTLineDraw(line, ctx)
            ctx.restoreGState()

            drawn += 1
        }
        ctx.restoreGState()
        return drawn
    }
}
