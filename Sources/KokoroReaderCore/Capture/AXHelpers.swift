import Foundation
import ApplicationServices
import AppKit

/// Pure-Swift snapshot of an AX node's metadata, decoupled from `AXUIElement`
/// so `ContentFilter` rules are fast and 100% unit-testable without live macOS UI.
public struct AXNodeDescriptor: Equatable, Sendable {
    public let role: String
    public let subrole: String
    public let roleDescription: String
    public let domIdentifier: String
    public let domClasses: [String]
    public let title: String

    public init(
        role: String,
        subrole: String = "",
        roleDescription: String = "",
        domIdentifier: String = "",
        domClasses: [String] = [],
        title: String = ""
    ) {
        self.role = role
        self.subrole = subrole
        self.roleDescription = roleDescription
        self.domIdentifier = domIdentifier
        self.domClasses = domClasses
        self.title = title
    }
}

public enum AXHelpers {
    // MARK: - Trust & App Accessibility Activation

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private static let frameworkCacheLock = NSLock()
    private static var webFrameworkCache: [String: Bool] = [:]
    private static var confirmedWebAXPIDs: Set<pid_t> = []

    /// Record that `pid` has a live `AXWebArea` / marker container, so subsequent captures
    /// can skip redundant `AXEnhancedUserInterface` / `AXManualAccessibility` writes.
    public static func markWebAccessibilityConfirmed(for pid: pid_t) {
        frameworkCacheLock.lock()
        confirmedWebAXPIDs.insert(pid)
        frameworkCacheLock.unlock()
    }

    public static func clearWebAccessibilityConfirmed(for pid: pid_t) {
        frameworkCacheLock.lock()
        confirmedWebAXPIDs.remove(pid)
        frameworkCacheLock.unlock()
    }

    public static func isWebAccessibilityConfirmed(for pid: pid_t) -> Bool {
        frameworkCacheLock.lock()
        let ok = confirmedWebAXPIDs.contains(pid)
        frameworkCacheLock.unlock()
        return ok
    }

    /// Inspects the app bundle's `Contents/Frameworks` (cached per bundle ID) to detect
    /// Electron / Chromium / CEF apps automatically without maintaining an exhaustive bundle list.
    public static func hasEmbeddedWebFramework(appInfo: CapturedAppInfo) -> Bool {
        let key = appInfo.bundleIdentifier.isEmpty ? "pid:\(appInfo.pid)" : appInfo.bundleIdentifier
        frameworkCacheLock.lock()
        if let cached = webFrameworkCache[key] {
            frameworkCacheLock.unlock()
            return cached
        }
        frameworkCacheLock.unlock()

        var detected = false
        if let bundleURL = NSRunningApplication(processIdentifier: appInfo.pid)?.bundleURL {
            let frameworksDir = bundleURL.appendingPathComponent("Contents/Frameworks")
            if let items = try? FileManager.default.contentsOfDirectory(atPath: frameworksDir.path) {
                detected = items.contains { name in
                    let lower = name.lowercased()
                    return lower.contains("electron") || lower.contains("chromium") || lower.contains("cef")
                }
            }
        }

        if !appInfo.bundleIdentifier.isEmpty {
            frameworkCacheLock.lock()
            webFrameworkCache[key] = detected
            frameworkCacheLock.unlock()
        }
        return detected
    }

    /// Default per-call Mach IPC timeout applied to AXUIElements so a stalled browser/Electron
    /// renderer can never hang KokoroReader for macOS's 6-second default timeout.
    public static let defaultMessagingTimeoutSeconds: Float = 1.0

    public static func applyDefaultTimeout(_ element: AXUIElement, seconds: Float = defaultMessagingTimeoutSeconds) {
        _ = AXUIElementSetMessagingTimeout(element, seconds)
    }

    public static func applicationElement(for pid: pid_t, timeout: Float = defaultMessagingTimeoutSeconds) -> AXUIElement {
        let appEl = AXUIElementCreateApplication(pid)
        applyDefaultTimeout(appEl, seconds: timeout)
        return appEl
    }

    /// True for Chromium / Electron / CEF apps that require `AXEnhancedUserInterface` /
    /// `AXManualAccessibility` to expose their renderer AX tree.
    public static func needsManualWebAXActivation(_ appInfo: CapturedAppInfo) -> Bool {
        appInfo.isChromiumOrElectron || hasEmbeddedWebFramework(appInfo: appInfo)
    }

    public static func isWebEngineApp(_ appInfo: CapturedAppInfo) -> Bool {
        needsManualWebAXActivation(appInfo) || appInfo.isBrowser
    }

    /// Enable Chromium / Electron accessibility trees on demand so `AXSelectedTextMarkerRange`
    /// and `AXBoundsForTextMarkerRange` become available in Chrome, Arc, VS Code, Slack, and Claude Desktop.
    /// Returns `true` if AX activation attributes were actively written (cold activation or forced refresh).
    @discardableResult
    public static func enableWebAccessibilityIfNeeded(
        appElement: AXUIElement,
        appInfo: CapturedAppInfo,
        force: Bool = false
    ) -> Bool {
        guard needsManualWebAXActivation(appInfo) else { return false }
        if !force && isWebAccessibilityConfirmed(for: appInfo.pid) {
            return false
        }
        if !force,
           let enhanced = (copyAttr(appElement, "AXEnhancedUserInterface") as? NSNumber)?.boolValue,
           enhanced {
            markWebAccessibilityConfirmed(for: appInfo.pid)
            return false
        }
        _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return true
    }

    // MARK: - Typed Attribute Accessors

    public static func copyAttr(_ element: AXUIElement, _ attr: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
        return err == .success ? value : nil
    }

    public static func copyParamAttr(_ element: AXUIElement, _ attr: String, param: CFTypeRef) -> CFTypeRef? {
        copyParamAttrWithError(element, attr, param: param).1
    }

    public static func copyParamAttrWithError(
        _ element: AXUIElement,
        _ attr: String,
        param: CFTypeRef
    ) -> (AXError, CFTypeRef?) {
        var value: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(element, attr as CFString, param, &value)
        return (err, err == .success ? value : nil)
    }

    public static func stringAttr(_ element: AXUIElement, _ attr: String) -> String? {
        copyAttr(element, attr) as? String
    }

    public static func stringArrayAttr(_ element: AXUIElement, _ attr: String) -> [String]? {
        copyAttr(element, attr) as? [String]
    }

    public static func intParamAttr(_ element: AXUIElement, _ attr: String, param: CFTypeRef) -> Int? {
        (copyParamAttr(element, attr, param: param) as? NSNumber)?.intValue
    }

    public static func parameterizedAttributeNames(for element: AXUIElement) -> Set<String> {
        var names: CFArray?
        let err = AXUIElementCopyParameterizedAttributeNames(element, &names)
        guard err == .success, let list = names as? [String] else { return [] }
        return Set(list)
    }

    public static func elementAttr(_ element: AXUIElement, _ attr: String) -> AXUIElement? {
        asElement(copyAttr(element, attr))
    }

    public static func elementsAttr(_ element: AXUIElement, _ attr: String) -> [AXUIElement] {
        guard let arr = copyAttr(element, attr) as? [AnyObject] else { return [] }
        return arr.compactMap { asElement($0) }
    }

    public static func asElement(_ ref: CFTypeRef?) -> AXUIElement? {
        guard let ref = ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    public static func asTextMarker(_ ref: CFTypeRef?) -> AXTextMarker? {
        guard let ref = ref, CFGetTypeID(ref) == AXTextMarkerGetTypeID() else { return nil }
        return (ref as! AXTextMarker)
    }

    public static func asTextMarkerRange(_ ref: CFTypeRef?) -> AXTextMarkerRange? {
        guard let ref = ref, CFGetTypeID(ref) == AXTextMarkerRangeGetTypeID() else { return nil }
        return (ref as! AXTextMarkerRange)
    }

    public static func asRect(_ ref: CFTypeRef?) -> CGRect? {
        guard let ref = ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        let axVal = ref as! AXValue
        guard AXValueGetType(axVal) == .cgRect else { return nil }
        var rect = CGRect.zero
        return AXValueGetValue(axVal, .cgRect, &rect) ? rect : nil
    }

    public static func asRange(_ ref: CFTypeRef?) -> CFRange? {
        guard let ref = ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        let axVal = ref as! AXValue
        guard AXValueGetType(axVal) == .cfRange else { return nil }
        var range = CFRange(location: 0, length: 0)
        return AXValueGetValue(axVal, .cfRange, &range) ? range : nil
    }

    public static func focusedWindowFrame(for pid: pid_t) -> CGRect? {
        let appEl = applicationElement(for: pid)
        guard let win = elementAttr(appEl, kAXFocusedWindowAttribute)
            ?? elementAttr(appEl, kAXMainWindowAttribute) else { return nil }
        if let frame = asRect(copyAttr(win, "AXFrame")) {
            return frame
        }
        // Fallback: combine AXPosition + AXSize
        var pos = CGPoint.zero
        var size = CGSize.zero
        if let pRef = copyAttr(win, kAXPositionAttribute), CFGetTypeID(pRef) == AXValueGetTypeID(),
           let sRef = copyAttr(win, kAXSizeAttribute), CFGetTypeID(sRef) == AXValueGetTypeID(),
           AXValueGetValue(pRef as! AXValue, .cgPoint, &pos),
           AXValueGetValue(sRef as! AXValue, .cgSize, &size) {
            return CGRect(origin: pos, size: size)
        }
        return nil
    }

    public static func findAncestor(_ element: AXUIElement, matchingRole role: String, maxDepth: Int = 40) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<maxDepth {
            guard let el = current else { return nil }
            if stringAttr(el, kAXRoleAttribute) == role { return el }
            current = elementAttr(el, kAXParentAttribute)
        }
        return nil
    }

    /// Breadth-first search for `AXWebArea` containers inside a window's native view hierarchy.
    /// Does not descend into an `AXWebArea`'s DOM children, keeping traversal fast (<5ms)
    /// while reaching deeply nested Electron/Chromium `WebContentsView`s (e.g., Claude Desktop at depth 9).
    public static func findWebAreas(in root: AXUIElement, maxDepth: Int = 16, maxNodes: Int = 250) -> [AXUIElement] {
        var results: [AXUIElement] = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        var visited = 0

        while head < queue.count && visited < maxNodes {
            let (el, depth) = queue[head]
            head += 1
            visited += 1

            let role = stringAttr(el, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" {
                results.append(el)
                continue
            }

            if depth < maxDepth {
                for child in elementsAttr(el, kAXChildrenAttribute).prefix(40) {
                    queue.append((child, depth + 1))
                }
            }
        }
        return results
    }

    /// Breadth-first search for non-`AXWebArea` containers that expose full `AXTextMarker` APIs
    /// (selection range + string + bounds), e.g., Gecko/XUL panels like `llm-for-zotero` inside Zotero
    /// where `#main-window` exposes `AXSelectedTextMarkerRange` without parameterized text-marker methods
    /// while direct descendant groups (`#zotero-view-item`, `#llm-main`, `#llm-chat-box`) support all of them.
    public static func findMarkerContainers(in root: AXUIElement, maxDepth: Int = 6, maxNodes: Int = 80) -> [AXUIElement] {
        var results: [AXUIElement] = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        var visited = 0

        while head < queue.count && visited < maxNodes {
            let (el, depth) = queue[head]
            head += 1
            visited += 1

            let role = stringAttr(el, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" {
                continue
            }

            if depth > 0, copyAttr(el, "AXSelectedTextMarkerRange") != nil {
                let paramNames = parameterizedAttributeNames(for: el)
                if paramNames.contains("AXStringForTextMarkerRange")
                    && paramNames.contains("AXBoundsForTextMarkerRange") {
                    results.append(el)
                    continue
                }
            }

            if depth < maxDepth {
                for child in elementsAttr(el, kAXChildrenAttribute).prefix(25) {
                    queue.append((child, depth + 1))
                }
            }
        }
        return results
    }

    private static let descriptorAndParentAttrs: CFArray = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXRoleDescriptionAttribute,
        "AXDOMIdentifier",
        "AXDOMClassList",
        kAXTitleAttribute,
        kAXParentAttribute
    ] as CFArray

    /// Fetch all descriptor metadata + parent element in a single Mach IPC call via
    /// `AXUIElementCopyMultipleAttributeValues`, falling back cleanly if the target app omits batching.
    public static func descriptorAndParent(
        for element: AXUIElement
    ) -> (descriptor: AXNodeDescriptor, parent: AXUIElement?) {
        var valuesRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, descriptorAndParentAttrs, [], &valuesRef)
        if err == .success, let arr = valuesRef as? [AnyObject], arr.count == 7 {
            let desc = AXNodeDescriptor(
                role: (arr[0] as? String) ?? "",
                subrole: (arr[1] as? String) ?? "",
                roleDescription: (arr[2] as? String) ?? "",
                domIdentifier: (arr[3] as? String) ?? "",
                domClasses: (arr[4] as? [String]) ?? [],
                title: (arr[5] as? String) ?? ""
            )
            let parent = asElement(arr[6])
            return (desc, parent)
        }
        return (descriptor(for: element), elementAttr(element, kAXParentAttribute))
    }

    public static func descriptor(for element: AXUIElement) -> AXNodeDescriptor {
        AXNodeDescriptor(
            role: stringAttr(element, kAXRoleAttribute) ?? "",
            subrole: stringAttr(element, kAXSubroleAttribute) ?? "",
            roleDescription: stringAttr(element, kAXRoleDescriptionAttribute) ?? "",
            domIdentifier: stringAttr(element, "AXDOMIdentifier") ?? "",
            domClasses: stringArrayAttr(element, "AXDOMClassList") ?? [],
            title: stringAttr(element, kAXTitleAttribute) ?? ""
        )
    }

    /// Collect `(element, descriptor)` pairs walking upward from `element` toward the document boundary
    /// (`AXWebArea` / `AXWindow`). Stopping at `AXWebArea` prevents browser host chrome (such as Safari's
    /// outer `AXTabGroup`) from leaking into webpage DOM content-filter decisions.
    public static func ancestorChain(
        for element: AXUIElement,
        maxDepth: Int = 32
    ) -> [(element: AXUIElement, descriptor: AXNodeDescriptor)] {
        var result: [(element: AXUIElement, descriptor: AXNodeDescriptor)] = []
        result.reserveCapacity(min(maxDepth, 24))
        var current: AXUIElement? = element
        for _ in 0..<maxDepth {
            guard let el = current else { break }
            let (desc, parent) = descriptorAndParent(for: el)
            result.append((el, desc))
            if desc.role == "AXWebArea" || desc.role == "AXWindow" || desc.role == "AXApplication" { break }
            current = parent
        }
        return result
    }

    /// Collect descriptors walking upward from `element` toward the document boundary (`AXWebArea` / `AXWindow`).
    public static func ancestorDescriptors(for element: AXUIElement, maxDepth: Int = 32) -> [AXNodeDescriptor] {
        ancestorChain(for: element, maxDepth: maxDepth).map(\.descriptor)
    }

    // MARK: - Geometry Utilities (Quartz Top-Left Coordinates)

    /// Filter out zero-sized or corrupted oversized container rects (e.g., Electron returning
    /// viewport-sized `{2399, 969}` bounds on hidden/code elements).
    public static func isPlausibleWordRect(_ rect: CGRect, windowFrame: CGRect?) -> Bool {
        guard !rect.isNull, !rect.isInfinite, rect.width >= 1, rect.height >= 4 else { return false }
        // A single word should never be taller than 140pt (even huge headings are ~40–80pt)
        if rect.height > 140 { return false }
        if let win = windowFrame {
            if rect.width > win.width * 1.05 || rect.height > win.height * 0.6 {
                return false
            }
            // Reject rects completely outside the visible window frame
            if !rect.intersects(win.insetBy(dx: -4, dy: -4)) {
                return false
            }
        }
        return true
    }

    /// Merge word-level rects on the same visual line into crisp per-line bounding boxes.
    public static func mergeRectsByLine(_ rects: [CGRect]) -> [CGRect] {
        let valid = rects.filter { !$0.isNull && !$0.isInfinite && $0.width > 0 && $0.height > 0 }
        guard !valid.isEmpty else { return [] }

        // Group rects whose vertical centers lie within half a line height of an existing line group
        var lines: [CGRect] = []
        for rect in valid {
            let midY = rect.midY
            if let idx = lines.firstIndex(where: { existing in
                let tolerance = max(existing.height, rect.height) * 0.55
                return abs(existing.midY - midY) <= tolerance
            }) {
                lines[idx] = lines[idx].union(rect)
            } else {
                lines.append(rect)
            }
        }
        return lines.sorted { $0.minY < $1.minY }
    }

    /// Convert a Quartz global screen rect (top-left origin of primary display, Y increases downward)
    /// into AppKit Cocoa global screen coordinates (bottom-left origin of primary display, Y increases upward).
    /// Handles multi-monitor setups including external monitors positioned above the primary display (negative Quartz Y).
    public static func quartzToAppKitRect(_ quartzRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        let appKitY = primaryScreenHeight - quartzRect.origin.y - quartzRect.size.height
        return CGRect(
            x: quartzRect.origin.x,
            y: appKitY,
            width: quartzRect.size.width,
            height: quartzRect.size.height
        )
    }

    // MARK: - Lightweight Diagnostic Log (/tmp/kokororeader.log)

    private static let diagLogLock = NSLock()
    private static let diagDateFormatter = ISO8601DateFormatter()

    public static func diagLog(_ message: String) {
        diagLogLock.lock()
        defer { diagLogLock.unlock() }

        let line = "[\(diagDateFormatter.string(from: Date()))] \(message)\n"
        let url = URL(fileURLWithPath: "/tmp/kokororeader.log")
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: url.path),
               let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                // Truncate if log grows beyond 256 KB
                if (try? handle.seekToEnd()) ?? 0 > 262_144 {
                    try? handle.truncate(atOffset: 0)
                }
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }
}
