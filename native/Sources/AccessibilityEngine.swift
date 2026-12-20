import Foundation
import AppKit
import ApplicationServices

/// Ultra-fast macOS Accessibility (AXUIElement) tree extractor with semantic diffing
/// and stable short element IDs (e1..eN) for low-token, high-accuracy UI grounding.
final class AccessibilityEngine {
    private let lock = NSLock()
    private var elementRegistry: [String: UIElementNode] = [:]
    private var lastSnapshotBySig: [String: UIElementNode] = [:]
    private var lastIdByKey: [String: String] = [:]
    private var nextIdCounter: Int = 1

    private let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXSecureTextField",
        "AXComboBox", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXMenuItem", "AXLink", "AXTab", "AXSlider", "AXIncrementor", "AXSwitch",
        "AXOutlineRow", "AXRow", "AXCell", "AXDisclosureTriangle", "AXToolbar"
    ]

    private let informativeRoles: Set<String> = [
        "AXStaticText", "AXHeading", "AXImage", "AXWindow", "AXWebArea", "AXSheet", "AXDialog"
    ]

    func isTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    func lookupElement(id: String) -> UIElementNode? {
        lock.lock()
        defer { lock.unlock() }
        return elementRegistry[id]
    }

    func allCurrentElements() -> [UIElementNode] {
        lock.lock()
        defer { lock.unlock() }
        return Array(elementRegistry.values).sorted { $0.id < $1.id }
    }

    func findBestMatch(query: String, roleFilter: String? = nil, freshScan: Bool = false) -> UIElementNode? {
        if freshScan {
            _ = scan(appFilter: nil, full: true, maxElements: 200, budgetMs: 35)
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return nil }

        lock.lock()
        let candidates = Array(elementRegistry.values)
        lock.unlock()

        var best: (node: UIElementNode, score: Int)? = nil
        for node in candidates {
            if let rf = roleFilter?.lowercased(), !rf.isEmpty {
                if !node.role.lowercased().contains(rf) { continue }
            }
            let title = node.title.lowercased()
            let val = (node.value ?? "").lowercased()
            let ph = (node.placeholder ?? "").lowercased()

            var score = 0
            if title == q { score = 100 }
            else if ph == q || val == q { score = 88 }
            else if title.hasPrefix(q) { score = 80 }
            else if title.contains(q) { score = 68 }
            else if ph.contains(q) || val.contains(q) { score = 55 }

            if score > 0 {
                if interactiveRoles.contains(node.role) { score += 12 }
                if node.enabled { score += 5 }
                if best == nil || score > best!.score {
                    best = (node, score)
                }
            }
        }
        return best?.node
    }

    func scan(appFilter: String? = nil, full: Bool = false, maxElements: Int = 180, budgetMs: Double = 35.0) -> UIDelta {
        let t0 = nowMs()

        guard AXIsProcessTrusted() else {
            return UIDelta(
                appName: frontmostApp()?.localizedName ?? "Unknown",
                bundleId: frontmostApp()?.bundleIdentifier ?? "",
                windowTitle: "",
                totalElements: 0,
                isFullSnapshot: true,
                added: [],
                changed: [],
                removedIds: [],
                scanMs: ((nowMs() - t0) * 10).rounded() / 10
            )
        }

        let targetApp = resolveApp(filter: appFilter)
        guard let app = targetApp else {
            return UIDelta(
                appName: "None",
                bundleId: "",
                windowTitle: "",
                totalElements: 0,
                isFullSnapshot: true,
                added: [],
                changed: [],
                removedIds: [],
                scanMs: ((nowMs() - t0) * 10).rounded() / 10
            )
        }

        let appName = app.localizedName ?? "Unknown"
        let bundleId = app.bundleIdentifier ?? ""
        let axApp = AXUIElementCreateApplication(app.processIdentifier)

        // Focus window or main window first, fallback to all windows
        var roots: [AXUIElement] = []
        var windowTitle = ""
        if let focusedWin = axElementAttr(axApp, kAXFocusedWindowAttribute as String) {
            roots.append(focusedWin)
            windowTitle = axStringAttr(focusedWin, kAXTitleAttribute as String) ?? ""
        } else if let mainWin = axElementAttr(axApp, kAXMainWindowAttribute as String) {
            roots.append(mainWin)
            windowTitle = axStringAttr(mainWin, kAXTitleAttribute as String) ?? ""
        } else if let wins = axElementArrayAttr(axApp, kAXWindowsAttribute as String), let first = wins.first {
            roots.append(first)
            windowTitle = axStringAttr(first, kAXTitleAttribute as String) ?? ""
        }

        // Also include menu bar popover if open
        if let focusedEl = axElementAttr(axApp, kAXFocusedUIElementAttribute as String) {
            if roots.isEmpty { roots.append(focusedEl) }
        }

        let screenBounds = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let deadline = t0 + budgetMs

        var collected: [UIElementNode] = []
        var seenSpatialKeys = Set<String>()
        var queue: [(el: AXUIElement, depth: Int)] = roots.map { ($0, 0) }
        var qIdx = 0
        let maxDepth = 11

        lock.lock()
        let currentIdByKey = lastIdByKey
        lock.unlock()

        var nextIdByKey: [String: String] = [:]

        while qIdx < queue.count && collected.count < maxElements {
            if (qIdx & 0x0F) == 0 && nowMs() > deadline {
                break
            }
            let (el, depth) = queue[qIdx]
            qIdx += 1

            let role = axStringAttr(el, kAXRoleAttribute as String) ?? ""
            let isInteractive = interactiveRoles.contains(role)
            let isInformative = informativeRoles.contains(role)

            let title = firstNonEmpty(
                axStringAttr(el, kAXTitleAttribute as String),
                axStringAttr(el, kAXDescriptionAttribute as String),
                axStringAttr(el, kAXHelpAttribute as String)
            )
            let value = truncate(axValueString(el), maxLen: 90)
            let placeholder = truncate(axStringAttr(el, kAXPlaceholderValueAttribute as String), maxLen: 60)

            let rect = axFrame(el)
            let visible = rect.width >= 4 && rect.height >= 4 &&
                rect.maxX > 0 && rect.maxY > 0 &&
                rect.minX < screenBounds.width + 200 && rect.minY < screenBounds.height + 200

            let hasContent = !title.isEmpty || (value != nil && !value!.isEmpty) || (placeholder != nil && !placeholder!.isEmpty)

            if visible && (isInteractive || (isInformative && hasContent)) {
                let spatialKey = "\(role)|\(title)|\(Int(rect.origin.x / 8)),\(Int(rect.origin.y / 8)),\(Int(rect.width / 8)),\(Int(rect.height / 8))"
                if !seenSpatialKeys.contains(spatialKey) {
                    seenSpatialKeys.insert(spatialKey)

                    let stableKey = "\(bundleId)|\(role)|\(title)|\(Int(rect.origin.x / 12)),\(Int(rect.origin.y / 12))"
                    let eid: String
                    if let existing = currentIdByKey[stableKey] {
                        eid = existing
                    } else {
                        lock.lock()
                        eid = "e\(nextIdCounter)"
                        nextIdCounter += 1
                        lock.unlock()
                    }
                    nextIdByKey[stableKey] = eid

                    let enabled = axBoolAttr(el, kAXEnabledAttribute as String) ?? true
                    let focused = axBoolAttr(el, kAXFocusedAttribute as String) ?? false
                    let actions = isInteractive ? axActions(el) : []

                    let node = UIElementNode(
                        id: eid,
                        role: role.replacingOccurrences(of: "AX", with: ""),
                        title: truncate(title, maxLen: 80) ?? "",
                        value: value,
                        placeholder: placeholder,
                        enabled: enabled,
                        focused: focused,
                        bounds: RectBox(rect),
                        actions: actions
                    )
                    collected.append(node)
                }
            }

            if depth < maxDepth {
                if let children = axElementArrayAttr(el, kAXChildrenAttribute as String) {
                    let cap = min(children.count, 80)
                    for i in 0..<cap {
                        queue.append((children[i], depth + 1))
                    }
                }
            }
        }

        // Compute semantic diff
        var added: [UIElementNode] = []
        var changed: [UIElementNode] = []
        var removedIds: [String] = []

        var newRegistry: [String: UIElementNode] = [:]
        for n in collected {
            newRegistry[n.id] = n
        }

        lock.lock()
        let prevRegistry = elementRegistry
        let forceFull = full || prevRegistry.isEmpty
        if forceFull {
            added = collected
        } else {
            for node in collected {
                if let prev = prevRegistry[node.id] {
                    if prev.signature() != node.signature() {
                        changed.append(node)
                    }
                } else {
                    added.append(node)
                }
            }
            for (oldId, _) in prevRegistry {
                if newRegistry[oldId] == nil {
                    removedIds.append(oldId)
                }
            }
        }
        elementRegistry = newRegistry
        lastIdByKey = nextIdByKey
        lock.unlock()

        return UIDelta(
            appName: appName,
            bundleId: bundleId,
            windowTitle: windowTitle,
            totalElements: collected.count,
            isFullSnapshot: forceFull,
            added: added,
            changed: changed,
            removedIds: removedIds,
            scanMs: (nowMs() - t0).rounded()
        )
    }

    // MARK: - Helpers

    private func frontmostApp() -> NSRunningApplication? {
        let myPid = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != myPid {
            return front
        }
        return NSWorkspace.shared.runningApplications.first {
            $0.activationPolicy == .regular && $0.processIdentifier != myPid
        }
    }

    private func resolveApp(filter: String?) -> NSRunningApplication? {
        let myPid = ProcessInfo.processInfo.processIdentifier
        guard let f = filter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !f.isEmpty else {
            return frontmostApp()
        }
        return NSWorkspace.shared.runningApplications.first { app in
            app.processIdentifier != myPid && (
                (app.localizedName?.lowercased().contains(f) ?? false) ||
                (app.bundleIdentifier?.lowercased().contains(f) ?? false)
            )
        } ?? frontmostApp()
    }

    private func axElementAttr(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let unwrapped = ref,
              CFGetTypeID(unwrapped) == AXUIElementGetTypeID() else {
            return nil
        }
        return (unwrapped as! AXUIElement)
    }

    private func axElementArrayAttr(_ el: AXUIElement, _ attr: String) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let arr = ref as? [AXUIElement] else {
            return nil
        }
        return arr
    }

    private func axStringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private func axValueString(_ el: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &ref) == .success,
              let v = ref else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    private func axBoolAttr(_ el: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        if let b = ref as? Bool { return b }
        if let n = ref as? NSNumber { return n.boolValue }
        return nil
    }

    private func axFrame(_ el: AXUIElement) -> CGRect {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pVal = posRef, let sVal = sizeRef,
              CFGetTypeID(pVal) == AXValueGetTypeID(),
              CFGetTypeID(sVal) == AXValueGetTypeID() else {
            return .zero
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        AXValueGetValue(pVal as! AXValue, .cgPoint, &pt)
        AXValueGetValue(sVal as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    private func axActions(_ el: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(el, &names) == .success,
              let arr = names as? [String] else { return [] }
        return arr.prefix(4).map { $0.replacingOccurrences(of: "AX", with: "") }
    }

    private func firstNonEmpty(_ values: String?...) -> String {
        for v in values {
            if let s = v?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return ""
    }

    private func truncate(_ s: String?, maxLen: Int) -> String? {
        guard let raw = s?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let singleLine = raw.replacingOccurrences(of: "\n", with: " ")
        if singleLine.count <= maxLen { return singleLine }
        return String(singleLine.prefix(maxLen - 1)) + "…"
    }
}
