import AppKit
import Carbon

@MainActor
struct Destination {
    enum AXLookup {
        case value(AXUIElement), absent, failed

        var element: AXUIElement? {
            if case let .value(value) = self { return value }
            return nil
        }
    }

    let app: NSRunningApplication
    let element: AXUIElement?
    let window: AXUIElement?

    init(app: NSRunningApplication, element: AXUIElement?, window: AXUIElement? = nil) {
        self.app = app
        self.element = element
        self.window = window
    }

    static func current() -> Self? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let element = focusedElement(app).element
        // Chromium can dispose of the original element before transcription finishes.
        let window = element.flatMap { windowElement(for: $0).element } ?? focusedWindow(for: app).element
        return Self(app: app, element: element, window: window)
    }

    private static func focusedElement(_ app: NSRunningApplication) -> AXLookup {
        appElement(app, attribute: kAXFocusedUIElementAttribute)
    }

    private static func focusedWindow(for app: NSRunningApplication) -> AXLookup {
        appElement(app, attribute: kAXFocusedWindowAttribute)
    }

    private static func windowElement(for element: AXUIElement) -> AXLookup {
        elementAttribute(kAXWindowAttribute, of: element)
    }

    private static func appElement(_ app: NSRunningApplication, attribute: String) -> AXLookup {
        guard AXIsProcessTrusted() else { return .failed }
        let target = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(target, 0.25)
        return elementAttribute(attribute, of: target)
    }

    private static func elementAttribute(_ attribute: String, of target: AXUIElement) -> AXLookup {
        var result: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(target, attribute as CFString, &result)
        switch status {
        case .success:
            guard let result, CFGetTypeID(result) == AXUIElementGetTypeID() else { return .failed }
            return .value(result as! AXUIElement)
        case .attributeUnsupported, .noValue:
            return .absent
        default:
            return .failed
        }
    }

    func stillFocused() -> Bool {
        guard !app.isTerminated, NSWorkspace.shared.frontmostApplication == app, AXIsProcessTrusted() else { return false }
        return matchesFocus(Self.focusedElement(app), subrole: { now in
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(now, kAXSubroleAttribute as CFString, &value)
            return (status, value as? String)
        }, windowOf: Self.windowElement, focusedWindow: { Self.focusedWindow(for: app) },
           editable: Self.isEditable)
    }

    func matchesFocus(_ focused: AXLookup, subrole: (AXUIElement) -> (AXError, String?),
                      windowOf: (AXUIElement) -> AXLookup, focusedWindow: () -> AXLookup,
                      editable: (AXUIElement) -> Bool) -> Bool {
        let now: AXUIElement
        switch focused {
        case .failed: return false
        case .absent: return element == nil && window == nil
        case .value(let found): now = found
        }
        switch subrole(now) {
        case (.success, let value):
            guard value != kAXSecureTextFieldSubrole else { return false }
        case (.attributeUnsupported, _), (.noValue, _): break
        default: return false
        }
        let needsEditable = element.map { !CFEqual($0, now) } ?? (window != nil)
        if window != nil || needsEditable {
            let original: AXUIElement
            if let window {
                original = window
            } else if let element, case let .value(found) = windowOf(element) {
                original = found
            } else {
                return false
            }
            let current: AXUIElement
            switch windowOf(now) {
            case .value(let found): current = found
            case .absent:
                guard case let .value(found) = focusedWindow() else { return false }
                current = found
            case .failed: return false
            }
            guard CFEqual(original, current) else { return false }
        }
        return !needsEditable || editable(now)
    }

    private static func isEditable(_ element: AXUIElement) -> Bool {
        var role: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        let roleName: String?
        switch status {
        case .success: roleName = role as? String
        case .attributeUnsupported, .noValue: roleName = nil
        default: return false
        }
        return compatibleRole(roleName) {
            var settable = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success
                && settable.boolValue
        }
    }

    static func compatibleRole(_ role: String?, valueSettable: () -> Bool) -> Bool {
        if let role, [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole, "AXWebArea", "AXSearchField"].contains(role) {
            return true
        }
        guard role == nil || [kAXGroupRole, "AXUnknown", "AXGenericElement"].contains(role) else { return false }
        return valueSettable()
    }

    /// A posted paste transfers responsibility for restoring the clipboard to the caller.
    /// On failure or cancellation the clipboard is already restored.
    func paste(_ text: String, shouldAbortWait: @escaping @MainActor () -> Bool = { false }) async -> ClipboardSwap? {
        // Wait for the user to release the dictation shortcut before sending Command-V.
        let flags: CGEventFlags = [.maskAlternate, .maskControl, .maskShift, .maskCommand, .maskSecondaryFn]
        for _ in 0..<60 {
            guard !Task.isCancelled, !shouldAbortWait() else { return nil }
            if CGEventSource.flagsState(.combinedSessionState).intersection(flags).isEmpty { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        guard !Task.isCancelled, !shouldAbortWait(),
              CGEventSource.flagsState(.combinedSessionState).intersection(flags).isEmpty,
              stillFocused(),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else { return nil }
        down.flags = .maskCommand
        up.flags = .maskCommand
        guard let transaction = ClipboardSwap(text: text, board: .general) else { return nil }
        guard stillFocused(), transaction.unchanged else { transaction.restore(); return nil }
        down.postToPid(app.processIdentifier)
        up.postToPid(app.processIdentifier)
        return transaction
    }
}

@MainActor
struct ClipboardSwap {
    let board: NSPasteboard
    private let saved: [NSPasteboardItem]
    private let version: Int
    var unchanged: Bool { board.changeCount == version }

    init?(text: String, board: NSPasteboard) {
        if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny { return nil }
        let original = board.changeCount
        var copies = [NSPasteboardItem]()
        guard let items = board.pasteboardItems else { return nil }
        for item in items {
            let copy = NSPasteboardItem()
            for type in item.types {
                // macOS can advertise a synthesized UTF-16 flavor without providing it.
                if type.rawValue == "public.utf16-external-plain-text",
                   item.types.contains(.string), item.data(forType: type) == nil { continue }
                guard let data = item.data(forType: type), copy.setData(data, forType: type) else { return nil }
            }
            copies.append(copy)
        }
        guard original == board.changeCount else { return nil }
        self.board = board
        saved = copies
        board.clearContents()
        let success = board.setString(text, forType: .string)
        version = board.changeCount
        if !success { restore(); return nil }
    }

    func restore() {
        guard unchanged else { return }
        board.clearContents()
        if !saved.isEmpty { board.writeObjects(saved) }
    }
}
