import Foundation

public enum ContentDecision: Equatable, Sendable {
    case read
    case skip(reason: String)
    case stop(ContinuationStopReason)
}

/// Pluggable rule evaluated during auto-continuation on each newly encountered paragraph/node.
public protocol ContentFilterRule: Sendable {
    var name: String { get }
    func evaluate(
        text: String,
        ancestors: [AXNodeDescriptor],
        originAncestors: [AXNodeDescriptor],
        appInfo: CapturedAppInfo,
        settings: ReaderSettings
    ) -> ContentDecision?
}

/// Evaluates whether a newly stepped paragraph/block during auto-continuation should be read,
/// skipped (UI chrome, buttons, embedded cards), or cleanly stop reading (code blocks, chat inputs, footers).
public struct ContentFilter: Sendable {
    public let rules: [ContentFilterRule]

    public init(rules: [ContentFilterRule] = ContentFilter.defaultRules) {
        self.rules = rules
    }

    public static let defaultRules: [ContentFilterRule] = [
        CodeBlockStopRule(),
        InputAreaStopRule(),
        UIChromeSkipRule(),
        EmbeddedCalloutSkipRule(),
        EmptyOrNoiseSkipRule()
    ]

    public func evaluate(
        text: String,
        ancestors: [AXNodeDescriptor],
        originAncestors: [AXNodeDescriptor],
        appInfo: CapturedAppInfo,
        settings: ReaderSettings
    ) -> ContentDecision {
        for rule in rules {
            if let decision = rule.evaluate(
                text: text,
                ancestors: ancestors,
                originAncestors: originAncestors,
                appInfo: appInfo,
                settings: settings
            ) {
                return decision
            }
        }
        return .read
    }
}

// MARK: - Built-In Rules

/// Stops (or skips if `stopOnCodeBlock == false`) when entering a code block in VS Code AI chat,
/// web pages, docs, or markdown renderers.
public struct CodeBlockStopRule: ContentFilterRule {
    public let name = "CodeBlockStopRule"

    private static let codeClassKeywords: [String] = [
        "md-code-surface",  // Antigravity / VS Code markdown code surface (confirmed via live AX probe)
        "code-line",        // Antigravity / VS Code code line
        "line-content",     // Code editor / markdown line wrapper
        "code-block",
        "codeblock",
        "hljs",
        "shiki",
        "prism",
        "monaco-editor",
        "view-lines",
        "cm-content",
        "chroma",
        "syntax"
    ]

    /// Exact-match classes for preformatted code blocks (must NOT substring-match Tailwind `whitespace-pre-wrap`,
    /// which is used on inline `<code>` spans and chat prose bubbles).
    private static let exactCodeClasses: Set<String> = [
        "whitespace-pre"
    ]

    private static let codeRoles: Set<String> = [
        "AXCode"
    ]

    public init() {}

    public func evaluate(
        text: String,
        ancestors: [AXNodeDescriptor],
        originAncestors: [AXNodeDescriptor],
        appInfo: CapturedAppInfo,
        settings: ReaderSettings
    ) -> ContentDecision? {
        // Origin-relative invariant: if the user's starting selection already lived inside a
        // code-styled editor wrapper (e.g. Obsidian's CodeMirror `.cm-content` or VS Code's
        // `.monaco-editor` for Markdown prose), do not treat those inherited wrapper classes/roles
        // as entering a new code block.
        let originCodeRoles = Set(originAncestors.flatMap { [$0.role, $0.subrole] }.filter { Self.codeRoles.contains($0) })
        let originClasses = Set(originAncestors.flatMap { $0.domClasses.map { $0.lowercased() } })
        let originRoleDescs = Set(originAncestors.map { $0.roleDescription.lowercased() })

        let isCodeNode = ancestors.contains { node in
            if (Self.codeRoles.contains(node.role) && !originCodeRoles.contains(node.role))
                || (Self.codeRoles.contains(node.subrole) && !originCodeRoles.contains(node.subrole)) {
                return true
            }
            let roleDesc = node.roleDescription.lowercased()
            if (roleDesc.contains("code block") || roleDesc == "codeblock") && !originRoleDescs.contains(roleDesc) {
                return true
            }
            for cls in node.domClasses {
                let lower = cls.lowercased()
                if originClasses.contains(lower) {
                    continue
                }
                if lower.hasPrefix("language-") || lower.hasPrefix("lang-") {
                    return true
                }
                if Self.exactCodeClasses.contains(lower) {
                    // Single-line inline `<code>` pills (`AXCodeStyleGroup`) sometimes carry `whitespace-pre`
                    // to avoid wrapping; keep reading them unless a block-code ancestor or newline is present.
                    if node.subrole == "AXCodeStyleGroup" && !text.contains("\n") && !text.contains("\r") {
                        continue
                    }
                    return true
                }
                if Self.codeClassKeywords.contains(where: { lower.contains($0) }) {
                    return true
                }
            }
            return false
        }

        guard isCodeNode else { return nil }
        return settings.stopOnCodeBlock ? .stop(.codeBlockEncountered) : .skip(reason: "code block")
    }
}

/// Stops cleanly when continuation walks out of the message stream into a chat input box
/// (e.g., "Ask anything, @ to mention, / for actions" in VS Code AI chat) or footer/navigation landmark.
public struct InputAreaStopRule: ContentFilterRule {
    public let name = "InputAreaStopRule"

    private static let inputRoles: Set<String> = [
        "AXTextArea",
        "AXTextField",
        "AXComboBox",
        "AXSearchField"
    ]

    private static let stopSubroles: Set<String> = [
        "AXLandmarkContentInfo", // HTML page <footer>
        "AXFieldset"             // Message action/timestamp bar (Antigravity) & chat composer fieldset (Claude)
    ]

    /// Container classes marking chat composers, turn boundaries, or floating overlays
    /// where auto-continuation out of an AI reply should stop cleanly.
    private static let boundaryClasses: Set<String> = [
        "surface-composer",
        "surface-composer-card",
        "files-changed-header",
        "agy-user-bubble",
        "agy-overlay"
    ]

    /// DOM element IDs marking chat composers/status footers in Gecko/XUL apps (where `AXDOMClassList` is absent).
    private static let boundaryDOMIdentifiers: Set<String> = [
        "llm-compose-area",
        "llm-context-previews",
        "llm-status",
        "llm-permission-control"
    ]

    /// Scrollable chat-stream containers that continuation should not walk out of into surrounding app chrome.
    private static let scopedContainerDOMIdentifiers: Set<String> = [
        "llm-chat-box"
    ]

    /// Outer frame markers indicating an ancestor chain was not truncated inside deep MathML/DOM nesting.
    private static let outerFrameDOMIdentifiers: Set<String> = [
        "llm-main",
        "zotero-view-item",
        "main-window"
    ]

    private static let outerFrameRoles: Set<String> = [
        "AXWebArea",
        "AXWindow",
        "AXApplication"
    ]

    public init() {}

    public func evaluate(
        text: String,
        ancestors: [AXNodeDescriptor],
        originAncestors: [AXNodeDescriptor],
        appInfo: CapturedAppInfo,
        settings: ReaderSettings
    ) -> ContentDecision? {
        // Do not stop if the user ORIGINALLY started reading inside a text area or that same boundary class
        let startedInEditable = originAncestors.contains { Self.inputRoles.contains($0.role) }
        let originClasses = Set(originAncestors.flatMap { $0.domClasses.map { $0.lowercased() } })
        let originDOMIDs = Set(originAncestors.compactMap { $0.domIdentifier.isEmpty ? nil : $0.domIdentifier.lowercased() })
        let startedInFieldset = originAncestors.contains { $0.subrole == "AXFieldset" }
        let insideArticle = ancestors.contains { $0.subrole == "AXDocumentArticle" }

        let activeScopedContainers = Self.scopedContainerDOMIdentifiers.intersection(originDOMIDs)
        if !activeScopedContainers.isEmpty && !ancestors.isEmpty {
            var sawScoped = false
            var reachedOuterFrame = false
            for node in ancestors {
                let domID = node.domIdentifier.lowercased()
                if activeScopedContainers.contains(domID) {
                    sawScoped = true
                    break
                }
                if Self.outerFrameRoles.contains(node.role) || Self.outerFrameDOMIdentifiers.contains(domID) {
                    reachedOuterFrame = true
                }
            }
            if !sawScoped && reachedOuterFrame {
                return .stop(.containerBoundaryReached)
            }
        }

        for node in ancestors {
            if !startedInEditable && Self.inputRoles.contains(node.role) {
                return .stop(.containerBoundaryReached)
            }
            // Only treat <footer> as end-of-page when outside an article body (articles often have
            // inline author/tag footers between sections).
            if node.subrole == "AXLandmarkContentInfo" && !insideArticle {
                return .stop(.containerBoundaryReached)
            }
            if node.subrole == "AXFieldset" && !startedInFieldset {
                return .stop(.containerBoundaryReached)
            }
            let domID = node.domIdentifier.lowercased()
            if !domID.isEmpty && Self.boundaryDOMIdentifiers.contains(domID) && !originDOMIDs.contains(domID) {
                return .stop(.containerBoundaryReached)
            }
            for cls in node.domClasses {
                let lower = cls.lowercased()
                if Self.boundaryClasses.contains(lower) && !originClasses.contains(lower) {
                    return .stop(.containerBoundaryReached)
                }
            }
            // Stop at Antigravity turn-separator hidden headings ("You said", "Agent said", "Agent working")
            if node.role == "AXHeading" && node.domClasses.contains(where: { $0.lowercased() == "sr-only" }) {
                let trimmed = SentenceSegmenter.sanitizeForSpeech(text).lowercased()
                if trimmed == "you said" || trimmed == "agent said" || trimmed == "agent working" {
                    return .stop(.containerBoundaryReached)
                }
            }
        }
        return nil
    }
}

/// Skips interactive UI chrome interleaved inside articles or AI responses (e.g., "See more" buttons,
/// Copy/Edit action buttons, inline icons/images, toolbar chips).
public struct UIChromeSkipRule: ContentFilterRule {
    public let name = "UIChromeSkipRule"

    private static let skipRoles: Set<String> = [
        "AXButton",
        "AXPopUpButton",
        "AXMenuButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXToolbar",
        "AXTabGroup",
        "AXImage",
        "AXMenu",
        "AXMenuBar"
    ]

    private static let hiddenClasses: Set<String> = [
        "sr-only",
        "visually-hidden"
    ]

    /// Container roles/subroles that can legitimately enclose readable content when the user
    /// explicitly starts reading inside them (e.g. a side panel, tab panel, or Slack's `AXList.sr-only`).
    private static let inheritableContainerRoles: Set<String> = [
        "AXTabGroup",
        "AXList",
        "AXToolbar"
    ]

    public init() {}

    public func evaluate(
        text: String,
        ancestors: [AXNodeDescriptor],
        originAncestors: [AXNodeDescriptor],
        appInfo: CapturedAppInfo,
        settings: ReaderSettings
    ) -> ContentDecision? {
        // Origin-relative invariant: if the user's starting selection is already inside a
        // container role/landmark/hidden-classed wrapper (e.g., Slack's `AXList.sr-only`,
        // a docs sidebar `AXLandmarkComplementary`, or an app `AXTabGroup`), do not skip
        // subsequent paragraphs merely because they inherit that same enclosing wrapper.
        let originRoles = Set(originAncestors.map(\.role))
        let originSubroles = Set(originAncestors.map(\.subrole))
        let originHiddenContainerRoles = Set(
            originAncestors
                .filter { node in
                    node.domClasses.contains(where: { Self.hiddenClasses.contains($0.lowercased()) })
                        && (node.role == "AXList" || node.role == "AXGroup" && !node.subrole.isEmpty && node.subrole != "AXUnknown")
                }
                .map(\.role)
        )

        for node in ancestors {
            if Self.skipRoles.contains(node.role) {
                if Self.inheritableContainerRoles.contains(node.role) && originRoles.contains(node.role) {
                    continue
                }
                return .skip(reason: "UI chrome (\(node.role))")
            }
            if node.subrole == "AXLandmarkComplementary" || node.subrole == "AXLandmarkNavigation" {
                if originSubroles.contains(node.subrole) {
                    continue
                }
                return .skip(reason: "navigation/complementary chrome (\(node.subrole))")
            }
            if node.domClasses.contains(where: { Self.hiddenClasses.contains($0.lowercased()) }) {
                if originHiddenContainerRoles.contains(node.role) {
                    continue
                }
                return .skip(reason: "screen-reader-only chrome (.sr-only)")
            }
        }
        return nil
    }
}

/// Skips embedded pull-out/recommended-article cards inside news articles
/// (e.g., Nature's `.recommended.pull.pull--left` observed in live Safari probe).
public struct EmbeddedCalloutSkipRule: ContentFilterRule {
    public let name = "EmbeddedCalloutSkipRule"

    private static let calloutClassTokens: [String] = [
        "recommended",
        "pull--left",
        "pull--right",
        "related-articles",
        "advertisement",
        "newsletter-signup"
    ]

    public init() {}

    public func evaluate(
        text: String,
        ancestors: [AXNodeDescriptor],
        originAncestors: [AXNodeDescriptor],
        appInfo: CapturedAppInfo,
        settings: ReaderSettings
    ) -> ContentDecision? {
        let originClasses = Set(originAncestors.flatMap { $0.domClasses.map { $0.lowercased() } })
        for node in ancestors {
            for cls in node.domClasses {
                let lower = cls.lowercased()
                if originClasses.contains(lower) {
                    continue
                }
                if Self.calloutClassTokens.contains(where: { lower.contains($0) }) {
                    return .skip(reason: "embedded callout (.\(cls))")
                }
            }
        }
        return nil
    }
}

/// Skips blank lines or pure `\u{FFFC}` / symbol-only fragments.
public struct EmptyOrNoiseSkipRule: ContentFilterRule {
    public static let skipReason = "non-speakable whitespace/symbols"
    public let name = "EmptyOrNoiseSkipRule"

    public init() {}

    public func evaluate(
        text: String,
        ancestors: [AXNodeDescriptor],
        originAncestors: [AXNodeDescriptor],
        appInfo: CapturedAppInfo,
        settings: ReaderSettings
    ) -> ContentDecision? {
        let cleaned = SentenceSegmenter.sanitizeForSpeech(text)
        let hasAlnum = cleaned.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        if !hasAlnum {
            return .skip(reason: Self.skipReason)
        }
        return nil
    }
}
