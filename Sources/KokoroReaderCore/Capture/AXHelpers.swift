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

    /// Enable Chromium / Electron accessibility trees on demand so `AXSelectedTextMarkerRange`
    /// and `AXBoundsForTextMarkerRange` become available in Chrome, Arc, and VS Code webviews.
    public static func enableWebAccessibilityIfNeeded(appElement: AXUIElement, appInfo: CapturedAppInfo) {
        if appInfo.isChromiumOrElectron || appInfo.isBrowser {
            _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
    }

    // MARK: - Typed Attribute Accessors

    public static func copyAttr(_ element: AXUIElement, _ attr: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
        return err == .success ? value : nil
    }

    public static func copyParamAttr(_ element: AXUIElement, _ attr: String, param: CFTypeRef) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(element, attr as CFString, param, &value)
        return err == .success ? value : nil
    }

    public static func stringAttr(_ element: AXUIElement, _ attr: String) -> String? {
        copyAttr(element, attr) as? String
    }

    public static func stringArrayAttr(_ element: AXUIElement, _ attr: String) -> [String]? {
        copyAttr(element, attr) as? [String]
    }

    public static func elementAttr(_ element: AXUIElement, _ attr: String) -> AXUIElement? {
        asElement(copyAttr(element, attr))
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
        let appEl = AXUIElementCreateApplication(pid)
        guard let win = elementAttr(appEl, kAXFocusedWindowAttribute) else { return nil }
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

    public static func findAncestor(_ element: AXUIElement, matchingRole role: String, maxDepth: Int = 25) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<maxDepth {
            guard let el = current else { return nil }
            if stringAttr(el, kAXRoleAttribute) == role { return el }
            current = elementAttr(el, kAXParentAttribute)
        }
        return nil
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

    /// Collect descriptors walking upward from `element` toward the document boundary (`AXWebArea` / `AXWindow`).
    /// Stopping at `AXWebArea` prevents browser host chrome (such as Safari's outer `AXTabGroup`)
    /// from leaking into webpage DOM content-filter decisions.
    public static func ancestorDescriptors(for element: AXUIElement, maxDepth: Int = 12) -> [AXNodeDescriptor] {
        var result: [AXNodeDescriptor] = []
        var current: AXUIElement? = element
        for _ in 0..<maxDepth {
            guard let el = current else { break }
            let desc = descriptor(for: el)
            result.append(desc)
            if desc.role == "AXWebArea" || desc.role == "AXWindow" || desc.role == "AXApplication" { break }
            current = elementAttr(el, kAXParentAttribute)
        }
        return result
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

    public static func diagLog(_ message: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n"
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
