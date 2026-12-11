import AppKit
import ApplicationServices

/// After a paste, watch the focused field. If the user fixes a spelling, emit
/// those words so they can join the dictionary. Read-only AX — never writes.
@MainActor
final class EditMonitor {
    private var task: Task<Void, Never>?

    func cancel() {
        task?.cancel()
        task = nil
    }

    func watch(
        pasted: String,
        pid: pid_t?,
        dictionary: @escaping () -> [String],
        onLearn: @escaping ([String]) -> Void,
        onSettled: ((String) -> Void)? = nil
    ) {
        cancel()
        guard !pasted.isEmpty else { return }

        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            var sawPaste = false
            var lastValue: String?
            var stableSince: Date?
            let deadline = Date().addingTimeInterval(10)

            while Date() < deadline, !Task.isCancelled {
                let value = FocusedField.value(in: pid)
                if let value {
                    if !sawPaste {
                        if CorrectionLearner.mentionsPaste(original: pasted, field: value) {
                            sawPaste = true
                            lastValue = value
                            stableSince = Date()
                        }
                    } else if value != lastValue {
                        lastValue = value
                        stableSince = Date()
                    } else if let stableSince, Date().timeIntervalSince(stableSince) >= 0.8 {
                        let terms = CorrectionLearner.extract(
                            original: pasted,
                            edited: value,
                            dictionary: dictionary()
                        )
                        if !terms.isEmpty {
                            onLearn(terms)
                            onSettled?(value)
                            self?.task = nil
                            return
                        }
                    }
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }

            if !Task.isCancelled, let lastValue, sawPaste {
                onSettled?(lastValue)
                let terms = CorrectionLearner.extract(
                    original: pasted,
                    edited: lastValue,
                    dictionary: dictionary()
                )
                if !terms.isEmpty {
                    onLearn(terms)
                }
            }
            self?.task = nil
        }
    }
}

enum FocusedField {
    struct Anchor {
        let app: NSRunningApplication?
        let pid: pid_t
        let element: AXUIElement
    }

    static func snapshot() -> Anchor? {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication
        if let front,
           front.processIdentifier != selfPID,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            let appElement = AXUIElementCreateApplication(front.processIdentifier)
            if let element = focusedElement(from: appElement) {
                return Anchor(app: front, pid: front.processIdentifier, element: element)
            }
        }

        if let element = focusedElement(from: AXUIElementCreateSystemWide()) {
            var pid: pid_t = 0
            AXUIElementGetPid(element, &pid)
            guard pid != selfPID, pid > 0 else { return nil }
            let app = NSRunningApplication(processIdentifier: pid) ?? front
            if app?.bundleIdentifier == Bundle.main.bundleIdentifier { return nil }
            return Anchor(app: app, pid: pid, element: element)
        }
        return nil
    }

    static func focus(_ anchor: Anchor) {
        var window: AnyObject?
        if AXUIElementCopyAttributeValue(
            anchor.element,
            kAXWindowAttribute as CFString,
            &window
        ) == .success {
            AXUIElementPerformAction(window as! AXUIElement, kAXRaiseAction as CFString)
        }
        AXUIElementSetAttributeValue(
            anchor.element,
            kAXFocusedAttribute as CFString,
            kCFBooleanTrue
        )
    }

    static func insert(_ text: String, into anchor: Anchor) -> Bool {
        focus(anchor)
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(
            anchor.element,
            kAXSelectedTextAttribute as CFString,
            &settable
        ) == .success, settable.boolValue {
            if AXUIElementSetAttributeValue(
                anchor.element,
                kAXSelectedTextAttribute as CFString,
                text as CFTypeRef
            ) == .success {
                return true
            }
        }

        guard let current = stringValue(anchor.element, kAXValueAttribute as CFString) else {
            return false
        }
        let range = selectedUTF16Range(of: anchor.element)
            ?? CFRange(location: current.utf16.count, length: 0)
        guard let next = CaretInsert.apply(
            current: current,
            utf16Location: range.location,
            utf16Length: range.length,
            insertion: text
        ) else {
            return false
        }
        settable = false
        guard AXUIElementIsAttributeSettable(
            anchor.element,
            kAXValueAttribute as CFString,
            &settable
        ) == .success, settable.boolValue else {
            return false
        }
        return AXUIElementSetAttributeValue(
            anchor.element,
            kAXValueAttribute as CFString,
            next as CFTypeRef
        ) == .success
    }

    /// Up to `limit` characters on each side of the caret, or nil when the field is unreadable.
    static func surroundings(of anchor: Anchor, limit: Int = 500) -> CaretSurroundings? {
        guard let current = stringValue(anchor.element, kAXValueAttribute as CFString) else {
            return nil
        }
        let utf16 = current.utf16
        let range = selectedUTF16Range(of: anchor.element)
            ?? CFRange(location: utf16.count, length: 0)
        guard range.location >= 0, range.length >= 0,
              range.location + range.length <= utf16.count,
              let start = String.Index(utf16.index(utf16.startIndex, offsetBy: range.location), within: current),
              let end = String.Index(utf16.index(utf16.startIndex, offsetBy: range.location + range.length), within: current)
        else {
            return nil
        }
        return CaretSurroundings(
            before: String(current[..<start].suffix(limit)),
            after: String(current[end...].prefix(limit))
        )
    }

    static func selectedText(of anchor: Anchor) -> String? {
        guard let text = stringValue(anchor.element, kAXSelectedTextAttribute as CFString),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return text
    }

    static func windowTitle(of anchor: Anchor) -> String? {
        var window: AnyObject?
        guard AXUIElementCopyAttributeValue(
            anchor.element,
            kAXWindowAttribute as CFString,
            &window
        ) == .success, let window else { return nil }
        return stringValue(window as! AXUIElement, kAXTitleAttribute as CFString)
    }

    static func value(in pid: pid_t?) -> String? {
        if let pid, pid > 0 {
            let app = AXUIElementCreateApplication(pid)
            if let value = value(from: app) {
                return value
            }
        }
        return value(from: AXUIElementCreateSystemWide())
    }

    private static func focusedElement(from root: AXUIElement) -> AXUIElement? {
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(
            root,
            kAXFocusedUIElementAttribute as CFString,
            &focused
        ) == .success else {
            return nil
        }
        return (focused as! AXUIElement)
    }

    private static func value(from root: AXUIElement) -> String? {
        guard let element = focusedElement(from: root) else { return nil }
        if let text = stringValue(element, kAXValueAttribute as CFString), !text.isEmpty {
            return text
        }
        if let selected = stringValue(element, kAXSelectedTextAttribute as CFString), !selected.isEmpty {
            return selected
        }
        return nil
    }

    private static func selectedUTF16Range(of element: AXUIElement) -> CFRange? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &value
        ) == .success,
              let axValue = value
        else {
            return nil
        }
        var range = CFRange()
        guard AXValueGetValue(axValue as! AXValue, .cfRange, &range) else {
            return nil
        }
        return range
    }

    private static func stringValue(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        if let text = value as? String { return text }
        if let text = value as? NSAttributedString { return text.string }
        return nil
    }

    static func setValue(_ text: String, in pid: pid_t?) -> Bool {
        if let pid, pid > 0 {
            let app = AXUIElementCreateApplication(pid)
            if setValue(text, from: app) {
                return true
            }
        }
        return setValue(text, from: AXUIElementCreateSystemWide())
    }

    private static func setValue(_ text: String, from root: AXUIElement) -> Bool {
        guard let element = focusedElement(from: root) else { return false }
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(
            element,
            kAXValueAttribute as CFString,
            &settable
        ) == .success, settable.boolValue {
            if AXUIElementSetAttributeValue(
                element,
                kAXValueAttribute as CFString,
                text as CFTypeRef
            ) == .success {
                return true
            }
        }
        settable = false
        if AXUIElementIsAttributeSettable(
            element,
            kAXSelectedTextAttribute as CFString,
            &settable
        ) == .success, settable.boolValue {
            return AXUIElementSetAttributeValue(
                element,
                kAXSelectedTextAttribute as CFString,
                text as CFTypeRef
            ) == .success
        }
        return false
    }
}

enum CaretInsert {
    static func apply(
        current: String,
        utf16Location: Int,
        utf16Length: Int,
        insertion: String
    ) -> String? {
        let units = Array(current.utf16)
        let loc = max(0, min(utf16Location, units.count))
        let len = max(0, min(utf16Length, units.count - loc))
        let prefix = String(utf16CodeUnits: Array(units[..<loc]), count: loc)
        let suffixUnits = Array(units[(loc + len)...])
        let suffix = String(utf16CodeUnits: suffixUnits, count: suffixUnits.count)
        return prefix + insertion + suffix
    }
}
