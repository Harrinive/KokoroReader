import Foundation
import ApplicationServices
import CoreGraphics

/// Value wrapper around macOS `AXTextMarker` (`CFTypeRef`) providing Swift `Equatable` via `CFEqual`.
public struct AXTextMarkerBox: Equatable, @unchecked Sendable {
    public let raw: AXTextMarker

    public init(_ raw: AXTextMarker) {
        self.raw = raw
    }

    public static func == (lhs: AXTextMarkerBox, rhs: AXTextMarkerBox) -> Bool {
        CFEqual(lhs.raw, rhs.raw)
    }
}

/// Value wrapper around macOS `AXUIElement` (`CFTypeRef`) providing Swift `Equatable` via `CFEqual`.
public struct AXElementBox: Equatable, @unchecked Sendable {
    public let raw: AXUIElement

    public init(_ raw: AXUIElement) {
        self.raw = raw
    }

    public static func == (lhs: AXElementBox, rhs: AXElementBox) -> Bool {
        CFEqual(lhs.raw, rhs.raw)
    }
}

/// Low-level abstraction over a macOS `AXTextMarker`-capable document surface (`AXWebArea` or
/// Gecko/XUL marker container). Production uses `LiveAXTextMarkerBackend`; tests supply a
/// deterministic in-memory `SimulatedDocumentBackend` modeling WebKit, Chromium, and Gecko quirks.
public protocol TextMarkerBackend: Sendable {
    associatedtype Marker: Equatable & Sendable
    associatedtype Element: Equatable & Sendable

    var capabilities: TextMarkerCapabilities { get }

    func nextParagraphEnd(from marker: Marker) -> (AXError, Marker?)
    func paragraphRange(for marker: Marker) -> (AXError, (start: Marker, end: Marker)?)
    func nextWordEnd(from marker: Marker) -> (AXError, Marker?)
    func rightWordRange(for marker: Marker) -> (start: Marker, end: Marker)?
    func nextChar(from marker: Marker) -> (AXError, Marker?)
    func previousChar(from marker: Marker) -> Marker?

    func string(from start: Marker, to end: Marker) -> String?
    func bounds(from start: Marker, to end: Marker) -> CGRect?
    func element(for marker: Marker) -> Element?
    func ancestorChain(for element: Element, maxDepth: Int) -> [(element: Element, descriptor: AXNodeDescriptor)]
    func markerRange(for element: Element) -> (start: Marker, end: Marker)?
    func orderedRange(of a: Marker, and b: Marker) -> (start: Marker, end: Marker)?
    func markerIndex(_ marker: Marker) -> Int?

    func startMarker() -> Marker?
    func endMarker() -> Marker?
    func selectedRange() -> (start: Marker, end: Marker)?

    /// Current visible window/viewport frame in Quartz screen coordinates (for highlight clamping).
    func liveWindowFrame() -> CGRect?

    /// Check whether the underlying container handle is still alive (false after Electron/React detach).
    func isTargetAlive() -> Bool

    /// Attempt to re-acquire a fresh live backend when the target element or cursor went stale.
    /// Returns a replacement backend if refreshed, or `nil` if the existing backend remains usable.
    func refreshTargetIfNeeded(appInfo: CapturedAppInfo) -> Self?
}

/// Production `TextMarkerBackend` backed directly by a live macOS `AXUIElement`.
public final class LiveAXTextMarkerBackend: TextMarkerBackend, @unchecked Sendable {
    public typealias Marker = AXTextMarkerBox
    public typealias Element = AXElementBox

    public let targetElement: AXUIElement
    public let appPID: pid_t
    public let viewportElement: AXUIElement?
    public let capabilities: TextMarkerCapabilities

    public init(
        targetElement: AXUIElement,
        appPID: pid_t,
        viewportElement: AXUIElement? = nil,
        capabilities: TextMarkerCapabilities? = nil
    ) {
        self.targetElement = targetElement
        self.appPID = appPID
        self.viewportElement = viewportElement
        self.capabilities = capabilities ?? TextMarkerCapabilities.detect(for: targetElement)
    }

    public func nextParagraphEnd(from marker: AXTextMarkerBox) -> (AXError, AXTextMarkerBox?) {
        let (err, raw) = AXHelpers.copyParamAttrWithError(
            targetElement,
            "AXNextParagraphEndTextMarkerForTextMarker",
            param: marker.raw
        )
        return (err, AXHelpers.asTextMarker(raw).map(AXTextMarkerBox.init))
    }

    public func paragraphRange(for marker: AXTextMarkerBox) -> (AXError, (start: AXTextMarkerBox, end: AXTextMarkerBox)?) {
        let (err, raw) = AXHelpers.copyParamAttrWithError(
            targetElement,
            "AXParagraphTextMarkerRangeForTextMarker",
            param: marker.raw
        )
        guard let r = AXHelpers.asTextMarkerRange(raw) else { return (err, nil) }
        return (err, (AXTextMarkerBox(AXTextMarkerRangeCopyStartMarker(r)), AXTextMarkerBox(AXTextMarkerRangeCopyEndMarker(r))))
    }

    public func nextWordEnd(from marker: AXTextMarkerBox) -> (AXError, AXTextMarkerBox?) {
        let (err, raw) = AXHelpers.copyParamAttrWithError(
            targetElement,
            "AXNextWordEndTextMarkerForTextMarker",
            param: marker.raw
        )
        return (err, AXHelpers.asTextMarker(raw).map(AXTextMarkerBox.init))
    }

    public func rightWordRange(for marker: AXTextMarkerBox) -> (start: AXTextMarkerBox, end: AXTextMarkerBox)? {
        guard let r = AXHelpers.asTextMarkerRange(
            AXHelpers.copyParamAttr(targetElement, "AXRightWordTextMarkerRangeForTextMarker", param: marker.raw)
        ) else { return nil }
        return (AXTextMarkerBox(AXTextMarkerRangeCopyStartMarker(r)), AXTextMarkerBox(AXTextMarkerRangeCopyEndMarker(r)))
    }

    public func nextChar(from marker: AXTextMarkerBox) -> (AXError, AXTextMarkerBox?) {
        let (err, raw) = AXHelpers.copyParamAttrWithError(
            targetElement,
            "AXNextTextMarkerForTextMarker",
            param: marker.raw
        )
        return (err, AXHelpers.asTextMarker(raw).map(AXTextMarkerBox.init))
    }

    public func previousChar(from marker: AXTextMarkerBox) -> AXTextMarkerBox? {
        AXHelpers.asTextMarker(
            AXHelpers.copyParamAttr(targetElement, "AXPreviousTextMarkerForTextMarker", param: marker.raw)
        ).map(AXTextMarkerBox.init)
    }

    public func string(from start: AXTextMarkerBox, to end: AXTextMarkerBox) -> String? {
        let range = AXTextMarkerRangeCreate(kCFAllocatorDefault, start.raw, end.raw)
        return AXHelpers.copyParamAttr(targetElement, "AXStringForTextMarkerRange", param: range) as? String
    }

    public func bounds(from start: AXTextMarkerBox, to end: AXTextMarkerBox) -> CGRect? {
        let range = AXTextMarkerRangeCreate(kCFAllocatorDefault, start.raw, end.raw)
        return AXHelpers.asRect(AXHelpers.copyParamAttr(targetElement, "AXBoundsForTextMarkerRange", param: range))
    }

    public func element(for marker: AXTextMarkerBox) -> AXElementBox? {
        AXHelpers.asElement(
            AXHelpers.copyParamAttr(targetElement, "AXUIElementForTextMarker", param: marker.raw)
        ).map(AXElementBox.init)
    }

    public func ancestorChain(for element: AXElementBox, maxDepth: Int) -> [(element: AXElementBox, descriptor: AXNodeDescriptor)] {
        AXHelpers.ancestorChain(for: element.raw, maxDepth: maxDepth).map { (AXElementBox($0.element), $0.descriptor) }
    }

    public func markerRange(for element: AXElementBox) -> (start: AXTextMarkerBox, end: AXTextMarkerBox)? {
        guard let r = AXHelpers.asTextMarkerRange(
            AXHelpers.copyParamAttr(targetElement, "AXTextMarkerRangeForUIElement", param: element.raw)
        ) else { return nil }
        return (AXTextMarkerBox(AXTextMarkerRangeCopyStartMarker(r)), AXTextMarkerBox(AXTextMarkerRangeCopyEndMarker(r)))
    }

    public func orderedRange(of a: AXTextMarkerBox, and b: AXTextMarkerBox) -> (start: AXTextMarkerBox, end: AXTextMarkerBox)? {
        guard let r = AXHelpers.asTextMarkerRange(
            AXHelpers.copyParamAttr(
                targetElement,
                "AXTextMarkerRangeForUnorderedTextMarkers",
                param: [a.raw, b.raw] as CFArray
            )
        ) else { return nil }
        return (AXTextMarkerBox(AXTextMarkerRangeCopyStartMarker(r)), AXTextMarkerBox(AXTextMarkerRangeCopyEndMarker(r)))
    }

    public func markerIndex(_ marker: AXTextMarkerBox) -> Int? {
        guard capabilities.supportsIndexForMarker else { return nil }
        return AXHelpers.intParamAttr(targetElement, "AXIndexForTextMarker", param: marker.raw)
    }

    public func startMarker() -> AXTextMarkerBox? {
        AXHelpers.asTextMarker(AXHelpers.copyAttr(targetElement, "AXStartTextMarker")).map(AXTextMarkerBox.init)
    }

    public func endMarker() -> AXTextMarkerBox? {
        AXHelpers.asTextMarker(AXHelpers.copyAttr(targetElement, "AXEndTextMarker")).map(AXTextMarkerBox.init)
    }

    public func selectedRange() -> (start: AXTextMarkerBox, end: AXTextMarkerBox)? {
        guard let r = AXHelpers.asTextMarkerRange(AXHelpers.copyAttr(targetElement, "AXSelectedTextMarkerRange")) else {
            return nil
        }
        return (AXTextMarkerBox(AXTextMarkerRangeCopyStartMarker(r)), AXTextMarkerBox(AXTextMarkerRangeCopyEndMarker(r)))
    }

    public func liveWindowFrame() -> CGRect? {
        guard let winFrame = AXHelpers.focusedWindowFrame(for: appPID) else { return nil }
        if let viewport = viewportElement,
           let vpFrame = AXHelpers.asRect(AXHelpers.copyAttr(viewport, "AXFrame")),
           !vpFrame.isNull, !vpFrame.isInfinite,
           vpFrame.width >= 80, vpFrame.height >= 80 {
            let clipped = winFrame.intersection(vpFrame)
            if !clipped.isNull, clipped.width >= 80, clipped.height >= 80 {
                return clipped
            }
        }
        return winFrame
    }

    public func isTargetAlive() -> Bool {
        AXHelpers.stringAttr(targetElement, kAXRoleAttribute) != nil
            && AXHelpers.copyAttr(targetElement, "AXStartTextMarker") != nil
    }

    public func refreshTargetIfNeeded(appInfo: CapturedAppInfo) -> LiveAXTextMarkerBackend? {
        let appEl = AXHelpers.applicationElement(for: appInfo.pid)
        AXHelpers.enableWebAccessibilityIfNeeded(appElement: appEl, appInfo: appInfo, force: true)
        guard !isTargetAlive(),
              let win = AXHelpers.elementAttr(appEl, kAXFocusedWindowAttribute)
                ?? AXHelpers.elementAttr(appEl, kAXMainWindowAttribute) else {
            return nil
        }
        let webAreas = AXHelpers.findWebAreas(in: win)
        let freshTarget = webAreas.first(where: { AXHelpers.copyAttr($0, "AXStartTextMarker") != nil })
            ?? AXHelpers.findMarkerContainers(in: win).first(where: { AXHelpers.copyAttr($0, "AXStartTextMarker") != nil })
        guard let fresh = freshTarget else { return nil }
        AXHelpers.applyDefaultTimeout(fresh)
        return LiveAXTextMarkerBackend(
            targetElement: fresh,
            appPID: appPID,
            viewportElement: viewportElement,
            capabilities: TextMarkerCapabilities.detect(for: fresh)
        )
    }
}
