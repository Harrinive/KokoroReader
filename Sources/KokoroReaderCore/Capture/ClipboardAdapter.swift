import Foundation
import AppKit
import CoreGraphics

/// Universal fallback adapter that captures selected text from ANY macOS app via a transient
/// `Cmd+C` keypress, restoring the user's previous clipboard contents immediately afterward.
public struct ClipboardAdapter: DocumentAdapter {
    public let name = "ClipboardAdapter"
    public let priority = 10
    public let isIntrusiveFallback = true

    private let segmenter: SentenceSegmenter

    public init(segmenter: SentenceSegmenter = SentenceSegmenter()) {
        self.segmenter = segmenter
    }

    public func canHandle(app: CapturedAppInfo) -> Bool {
        true
    }

    public func captureSelection(app: CapturedAppInfo, settings: ReaderSettings) -> DocumentSession? {
        if case .captured(let session) = probeSelection(app: app, settings: settings, existingFingerprint: nil) {
            return session
        }
        return nil
    }

    public func probeSelection(
        app: CapturedAppInfo,
        settings: ReaderSettings,
        existingFingerprint: SelectionFingerprint?
    ) -> SelectionProbeResult {
        guard let rawText = captureTextViaClipboard(app: app),
              !SentenceSegmenter.sanitizeForSpeech(rawText).isEmpty else {
            return .unsupported
        }

        let fingerprint = SelectionFingerprint(
            appPID: app.pid,
            bundleIdentifier: app.bundleIdentifier,
            rawText: rawText
        )
        if let existing = existingFingerprint, existing == fingerprint {
            return .unchanged
        }

        let text = InlineBlockCoalescer.deduplicateCopiedKaTeXMath(rawText)
        var slices = segmenter.segment(text)
        guard !slices.isEmpty else { return .unsupported }
        let fastFirst = segmenter.refineSliceForFastStart(slices[0], in: text)
        if fastFirst.count > 1 {
            slices.replaceSubrange(0...0, with: fastFirst)
        }

        let units = slices.map { slice in
            SentenceUnit(
                displayText: slice.displayText,
                spokenText: slice.spokenText,
                anchor: nil,
                isContinued: false
            )
        }
        return .captured(StaticTextSession(
            appInfo: app,
            adapterName: name,
            initialSentences: units,
            selectionFingerprint: fingerprint
        ))
    }

    private func captureTextViaClipboard(app: CapturedAppInfo) -> String? {
        let pasteboard = NSPasteboard.general
        let savedItems = snapshotPasteboard(pasteboard)
        let beforeCount = pasteboard.changeCount

        postCommandC()

        // Poll briefly for the target app to populate the pasteboard (typically 15–60ms)
        var captured: String? = nil
        let deadline = Date().addingTimeInterval(0.22)
        while Date() < deadline {
            if pasteboard.changeCount != beforeCount {
                // Ignore Finder file-list copies (pressing Cmd+C on a highlighted file puts .fileURL + filename)
                if app.bundleIdentifier == "com.apple.finder" && pasteboard.types?.contains(.fileURL) == true {
                    captured = nil
                } else {
                    captured = pasteboard.string(forType: .string)
                }
                break
            }
            Thread.sleep(forTimeInterval: 0.015)
        }

        // Restore original clipboard contents immediately so the user's clipboard is untouched
        if pasteboard.changeCount != beforeCount {
            restorePasteboard(pasteboard, items: savedItems)
        }

        return captured
    }

    // MARK: - Helpers

    private func postCommandC() {
        // The global hotkey is `Option+Esc`; wait briefly for the physical Option key to release
        // so macOS never merges `.maskAlternate` into `Cmd+C` (producing Option+Cmd+C: Copy Style /
        // Copy Pathname / DevTools in target apps).
        let releaseDeadline = Date().addingTimeInterval(0.10)
        while Date() < releaseDeadline {
            let flags = CGEventSource.flagsState(.hidSystemState)
            if !flags.contains(.maskAlternate) && !flags.contains(.maskControl) {
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }

        // Use `.privateState` so synthetic key events carry strictly `.maskCommand` without
        // inheriting residual physical modifier flags from the HID session.
        let source = CGEventSource(stateID: .privateState)
        // Virtual keycode 8 = 'c'
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: false) else {
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    private func snapshotPasteboard(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        return items.map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }
    }

    private func restorePasteboard(_ pasteboard: NSPasteboard, items: [[NSPasteboard.PasteboardType: Data]]) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        let restored: [NSPasteboardItem] = items.map { dict in
            let item = NSPasteboardItem()
            for (type, data) in dict {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.writeObjects(restored)
    }
}
