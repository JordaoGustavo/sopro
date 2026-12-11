import AppKit
import ApplicationServices
import Carbon.HIToolbox

struct PasteboardSnapshot {
    let items: [[NSPasteboard.PasteboardType: Data]]

    static func capture(_ pasteboard: NSPasteboard) -> PasteboardSnapshot? {
        let items = pasteboard.pasteboardItems?.compactMap { item -> [NSPasteboard.PasteboardType: Data]? in
            var contents: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    contents[type] = data
                }
            }
            return contents.isEmpty ? nil : contents
        }
        guard let items, !items.isEmpty else { return nil }
        return PasteboardSnapshot(items: items)
    }

    func shouldRestore(to pasteboard: NSPasteboard, writtenChangeCount: Int) -> Bool {
        pasteboard.changeCount == writtenChangeCount
    }

    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        for contents in items {
            pasteboard.declareTypes(Array(contents.keys), owner: nil)
            for (type, data) in contents {
                pasteboard.setData(data, forType: type)
            }
        }
    }
}

enum TextInserter {
    static var clipboardRestoreDelay: TimeInterval = 1.2

    static func paste(_ text: String) {
        Task { await insert(text) }
    }

    static func insert(
        _ text: String,
        onto pasteboard: NSPasteboard = .general,
        postKeystrokes: Bool = true,
        into anchor: FocusedField.Anchor? = nil,
        keepOnClipboard: Bool = false
    ) async {
        guard !text.isEmpty else { return }

        if postKeystrokes {
            await restoreTarget(anchor)
            if let anchor, FocusedField.insert(text, into: anchor),
               landed(text, pid: anchor.pid) {
                return
            }
            if insertViaAccessibility(text), landed(text, pid: anchor?.pid) {
                return
            }
        }

        await pasteViaClipboard(
            text,
            onto: pasteboard,
            postKeystrokes: postKeystrokes,
            keepOnClipboard: keepOnClipboard
        )
    }

    @MainActor
    private static func restoreTarget(_ anchor: FocusedField.Anchor?) async {
        let app = anchor?.app
            ?? NSWorkspace.shared.frontmostApplication
        guard let app,
              app.bundleIdentifier != Bundle.main.bundleIdentifier
        else { return }

        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(to: app)
            app.activate()
        } else {
            app.activate(options: .activateIgnoringOtherApps)
        }
        for _ in 0..<10 where !app.isActive {
            try? await Task.sleep(nanoseconds: 40_000_000)
            if #available(macOS 14.0, *) {
                app.activate()
            }
        }
        if let anchor {
            FocusedField.focus(anchor)
        }
        try? await Task.sleep(nanoseconds: 40_000_000)
    }

    static func replaceIfUnchanged(
        original: String,
        with cleaned: String,
        pid: pid_t?
    ) async -> Bool {
        guard !original.isEmpty, original != cleaned else { return false }
        guard let current = FocusedField.value(in: pid),
              let next = DictationReplace.updatedField(
                current: current,
                original: original,
                cleaned: cleaned
              )
        else {
            return false
        }
        if FocusedField.setValue(next, in: pid) {
            return true
        }
        guard current == original else { return false }
        postUndoKeystroke()
        try? await Task.sleep(nanoseconds: 40_000_000)
        await pasteViaClipboard(cleaned, onto: .general, postKeystrokes: true)
        return true
    }

    private static func landed(_ text: String, pid: pid_t?) -> Bool {
        CorrectionLearner.mentionsPaste(
            original: text,
            field: FocusedField.value(in: pid) ?? ""
        )
    }

    private static func insertViaAccessibility(_ text: String) -> Bool {
        let system = AXUIElementCreateSystemWide()
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(
            system,
            kAXFocusedUIElementAttribute as CFString,
            &focused
        ) == .success,
              let element = focused
        else {
            return false
        }

        let axElement = element as! AXUIElement
        var role: AnyObject?
        guard AXUIElementCopyAttributeValue(
            axElement,
            kAXRoleAttribute as CFString,
            &role
        ) == .success,
              let roleName = role as? String
        else {
            return false
        }

        let textRoles: Set<String> = [
            "AXTextField",
            "AXTextArea",
            "AXSearchField",
            "AXComboBox"
        ]
        guard textRoles.contains(roleName) else { return false }

        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(
            axElement,
            kAXSelectedTextAttribute as CFString,
            &settable
        ) == .success, settable.boolValue else {
            return false
        }

        return AXUIElementSetAttributeValue(
            axElement,
            kAXSelectedTextAttribute as CFString,
            text as CFTypeRef
        ) == .success
    }

    private static func pasteViaClipboard(
        _ text: String,
        onto pasteboard: NSPasteboard,
        postKeystrokes: Bool,
        keepOnClipboard: Bool = false
    ) async {
        let previous = PasteboardSnapshot.capture(pasteboard)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let written = pasteboard.changeCount

        if postKeystrokes {
            try? await Task.sleep(nanoseconds: 30_000_000)
            postPasteKeystroke()
        }
        // No text field to confirm the paste: leave the dictation on the clipboard so it is not lost.
        guard !keepOnClipboard else { return }

        let delay = clipboardRestoreDelay
        Task {
            let nanoseconds = UInt64(max(delay, 0) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard let previous, previous.shouldRestore(to: pasteboard, writtenChangeCount: written) else {
                return
            }
            previous.restore(to: pasteboard)
        }
    }

    private static func postPasteKeystroke() {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0

        let v = CGKeyCode(kVK_ANSI_V)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: false)
        else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private static func postUndoKeystroke() {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0
        let z = CGKeyCode(kVK_ANSI_Z)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: z, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: z, keyDown: false)
        else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}

/// Text around the caret, read before pasting so the dictation fits where it lands.
struct CaretSurroundings: Equatable {
    var before: String
    var after: String
}

/// Chat apps drop the final period on a one-line message, like people typing there do.
enum InsertionStyle {
    case standard
    case chat

    private static let chatBundles: Set<String> = [
        "com.tinyspeck.slackmacgap",
        "com.apple.MobileSMS",
        "net.whatsapp.WhatsApp",
        "WhatsApp",
        "com.hnc.Discord",
        "ru.keepcoder.Telegram",
        "com.microsoft.teams2",
        "com.microsoft.teams"
    ]

    static func forBundle(_ id: String?) -> InsertionStyle {
        guard let id else { return .standard }
        return chatBundles.contains(id) ? .chat : .standard
    }
}

/// Wispr-style fit: continue the casing of the sentence, fix the spacing on both sides,
/// and drop a final period that would land in the middle of existing text.
enum InsertionFit {
    private static let terminators: Set<Character> = [".", "!", "?", "…", ":"]
    private static let openers: Set<Character> = ["(", "[", "{", "\"", "'", "“", "‘", "/", "@", "#"]
    private static let closers: Set<Character> = [".", ",", ";", ":", "!", "?", ")", "]", "}", "\"", "'", "”", "’"]

    static func apply(
        _ text: String,
        around surroundings: CaretSurroundings?,
        style: InsertionStyle = .standard,
        keepCase: [String] = []
    ) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return text }

        if style == .chat, isSingleSentence(result), result.last == "." {
            result.removeLast()
        }
        guard let surroundings else { return result }

        let before = surroundings.before
        let after = surroundings.after
        let lastBefore = before.last
        let previousVisible = before.last(where: { !$0.isWhitespace })

        let continuesSentence = previousVisible.map { !terminators.contains($0) } ?? false
        if continuesSentence, before.last != "\n" {
            result = lowercasingFirstWord(result, keepCase: keepCase)
        } else if previousVisible != nil {
            result = capitalizingFirst(result)
        }

        let nextVisible = after.first(where: { !$0.isWhitespace })
        if let nextVisible, after.first != "\n" {
            if closers.contains(nextVisible) || nextVisible.isLowercase || nextVisible.isNumber {
                while let last = result.last, terminators.contains(last), last != ":" {
                    result.removeLast()
                }
            }
        }

        if let lastBefore, !lastBefore.isWhitespace, !openers.contains(lastBefore),
           let first = result.first, !closers.contains(first) {
            result = " " + result
        }
        if let firstAfter = after.first, !firstAfter.isWhitespace, !closers.contains(firstAfter) {
            result += " "
        }
        return result
    }

    private static func isSingleSentence(_ text: String) -> Bool {
        !text.contains("\n") && !text.dropLast().contains(where: { terminators.contains($0) })
    }

    private static func capitalizingFirst(_ text: String) -> String {
        guard let first = text.first, first.isLowercase else { return text }
        return first.uppercased() + text.dropFirst()
    }

    private static func lowercasingFirstWord(_ text: String, keepCase: [String]) -> String {
        let word = text.prefix(while: { $0.isLetter || $0 == "'" || $0 == "’" })
        guard let first = word.first, first.isUppercase else { return text }
        // Acronyms, "I", names and dictionary terms keep their capital.
        if word == "I" || word.hasPrefix("I'") || word.hasPrefix("I’") { return text }
        if word.dropFirst().contains(where: \.isUppercase) { return text }
        if keepCase.contains(where: { $0.hasPrefix(word) }) { return text }
        return first.lowercased() + text.dropFirst()
    }
}
