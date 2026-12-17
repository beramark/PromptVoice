import AppKit
import Carbon
import Observation

enum ShortcutRole: UInt32, Identifiable, CaseIterable {
    case hold = 1, toggle
    var id: UInt32 { rawValue }
    var title: String { self == .hold ? "Hold to dictate" : "Toggle dictation" }
    var other: Self { self == .hold ? .toggle : .hold }
    var standard: Shortcut { self == .hold ? .modifier(.fn) : .combo(UInt32(kVK_Space), UInt32(controlKey | optionKey), "Space") }
}

enum HoldKey: String, Codable, CaseIterable {
    case fn = "Fn", command = "Right ⌘", option = "Right ⌥", control = "Right ⌃"

    var code: UInt16 {
        switch self {
        case .fn: UInt16(kVK_Function)
        case .command: UInt16(kVK_RightCommand)
        case .option: UInt16(kVK_RightOption)
        case .control: UInt16(kVK_RightControl)
        }
    }

    var flag: NSEvent.ModifierFlags {
        switch self {
        case .fn: .function
        case .command: .command
        case .option: .option
        case .control: .control
        }
    }

    var physicalFlag: NSEvent.ModifierFlags {
        switch self {
        case .fn: .function
        case .command: .init(rawValue: UInt(NX_DEVICERCMDKEYMASK))
        case .option: .init(rawValue: UInt(NX_DEVICERALTKEYMASK))
        case .control: .init(rawValue: UInt(NX_DEVICERCTLKEYMASK))
        }
    }

    func isPhysicallyHeld(keyState: (CGKeyCode) -> Bool, flags: NSEvent.ModifierFlags) -> Bool {
        switch self {
        case .command, .option, .control:
            return keyState(CGKeyCode(code))
        case .fn:
            return keyState(CGKeyCode(kVK_Function)) || (flags.contains(.function) && !flags.contains(.numericPad))
        }
    }
}

enum Shortcut: Equatable, Codable {
    case modifier(HoldKey)
    case combo(UInt32, UInt32, String)
    case off

    var label: String {
        switch self {
        case .modifier(let key): return key.rawValue
        case .off: return "Off"
        case .combo(_, let mask, let name):
            let symbols = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            return symbols.compactMap { mask & UInt32($0.0) != 0 ? $0.1 : nil }.joined() + name
        }
    }

    func matches(_ other: Self) -> Bool {
        if case let .combo(key, mask, _) = self, case let .combo(k, m, _) = other {
            return key == k && mask == m
        }
        return self == other
    }

    private static let functions = [kVK_F1,kVK_F2,kVK_F3,kVK_F4,kVK_F5,kVK_F6,kVK_F7,kVK_F8,kVK_F9,kVK_F10,
                                    kVK_F11,kVK_F12,kVK_F13,kVK_F14,kVK_F15,kVK_F16,kVK_F17,kVK_F18,kVK_F19,kVK_F20]

    static func capture(_ event: NSEvent) -> Self? {
        let code = Int(event.keyCode)
        let flags = event.modifierFlags
        let mapping: [(NSEvent.ModifierFlags, Int)] = [(.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey)]
        let mask = mapping.reduce(UInt32(0)) { value, pair in
            flags.contains(pair.0) ? value | UInt32(pair.1) : value
        }
        if let index = functions.firstIndex(of: code) {
            return .combo(UInt32(code), mask, "F" + String(index + 1))
        }
        guard !flags.intersection([.command, .control, .option]).isEmpty,
              !flags.contains(.function), code != kVK_Escape else { return nil }
        // Keep common clipboard, window and editing commands available.
        if mask == cmdKey && [kVK_ANSI_A,kVK_ANSI_C,kVK_ANSI_X,kVK_ANSI_V,kVK_ANSI_Z,kVK_ANSI_Q,kVK_ANSI_W,kVK_ANSI_H,kVK_ANSI_M].contains(code) { return nil }
        let name: String
        switch code {
        case kVK_Space: name = "Space"
        case kVK_Return: name = "Return"
        case kVK_Delete: name = "Delete"
        default:
            guard let key = event.characters(byApplyingModifiers: []), key.count == 1,
                  key.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
            name = key.uppercased()
        }
        return .combo(UInt32(code), mask, name)
    }
}

@Observable @MainActor
final class Shortcuts {
    private(set) var bindings: [ShortcutRole: Shortcut] = [:]
    private(set) var conflicts: Set<ShortcutRole> = []
    var editing: ShortcutRole?
    var draft: Shortcut?
    var warning: String?
    @ObservationIgnored var action: (ShortcutRole, Bool) -> Void = { _, _ in }
    @ObservationIgnored var cancel: () -> Void = {}
    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored var comboStillHeld: ((UInt32, UInt32) -> Bool)?
    @ObservationIgnored private var watchdogs: [ShortcutRole: Task<Void, Never>] = [:]
    @ObservationIgnored private var pressed: Set<ShortcutRole> = []
    @ObservationIgnored private var refs: [ShortcutRole: EventHotKeyRef] = [:]
    @ObservationIgnored private var cancelKey: EventHotKeyRef?
    @ObservationIgnored private var handler: EventHandlerRef?
    @ObservationIgnored private var recorder: Any?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        for role in ShortcutRole.allCases {
            let saved = defaults.data(forKey: role.title).flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) }
            bindings[role] = saved ?? role.standard
        }
    }

    deinit {
        for task in watchdogs.values { task.cancel() }
    }

    func teardown() {
        for task in watchdogs.values { task.cancel() }
        watchdogs.removeAll()
        if let recorder { NSEvent.removeMonitor(recorder) }
        recorder = nil
        allowCancel(false)
        for ref in refs.values { UnregisterEventHotKey(ref) }
        refs.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
        pressed.removeAll()
        editing = nil
        draft = nil
        warning = nil
        conflicts.removeAll()
    }

    subscript(role: ShortcutRole) -> Shortcut { bindings[role] ?? role.standard }
    func label(_ role: ShortcutRole) -> String { conflicts.contains(role) ? "Unavailable" : self[role].label }

    func register() {
        guard handler == nil else { return }
        let types = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
            guard let event, let user else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.signature == 0x50564F49 else { return OSStatus(eventNotHandledErr) }
            let keys = Unmanaged<Shortcuts>.fromOpaque(user).takeUnretainedValue()
            let value = id.id
            let down = GetEventKind(event) == kEventHotKeyPressed
            MainActor.assumeIsolated { keys.receive(value, down: down) }
            return noErr
        }, types.count, types, Unmanaged.passUnretained(self).toOpaque(), &handler)
        for role in ShortcutRole.allCases {
            if case .combo = self[role], result != noErr || !bind(self[role], to: role) { conflicts.insert(role) }
        }
    }

    func receive(_ id: UInt32, down: Bool) {
        guard let role = ShortcutRole(rawValue: id) else {
            if id == 3 && down { cancel() }
            return
        }
        if down {
            guard pressed.insert(role).inserted else { return }
        } else {
            guard pressed.contains(role) else { return }
            resetPressed(role)
        }
        if down, case let .combo(code, mask, _) = self[role] {
            watchRelease(role: role, code: code, mask: mask)
        }
        if editing != nil {
            if down && NSApp.isActive { select(self[role]) }
            return
        }
        action(role, down)
    }

    func resetPressed(_ role: ShortcutRole) {
        pressed.remove(role)
        watchdogs.removeValue(forKey: role)?.cancel()
    }

    private static func comboHeld(_ code: UInt32, _ mask: UInt32) -> Bool {
        guard let key = CGKeyCode(exactly: code),
              CGEventSource.keyState(.combinedSessionState, key: key) else { return false }
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let modifiers: [(Int, CGEventFlags)] = [(cmdKey, .maskCommand), (optionKey, .maskAlternate),
                                               (controlKey, .maskControl), (shiftKey, .maskShift)]
        return modifiers.allSatisfy { mask & UInt32($0) == 0 || flags.contains($1) }
    }

    private func watchRelease(role: ShortcutRole, code: UInt32, mask: UInt32) {
        watchdogs[role]?.cancel()
        watchdogs[role] = Task { [weak self] in
            // A delayed Carbon callback may arrive after both keys are up.
            var delay: Duration = self?.comboStillHeld == nil && !Self.comboHeld(code, mask)
                ? .milliseconds(120) : .milliseconds(25)
            while !Task.isCancelled {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, pressed.contains(role) else { return }
                guard comboStillHeld?(code, mask) ?? Self.comboHeld(code, mask) else {
                    receive(role.rawValue, down: false)
                    return
                }
                delay = .milliseconds(25)
            }
        }
    }

    // Claim the new key before dropping the previous registration.
    private func bind(_ shortcut: Shortcut, to role: ShortcutRole) -> Bool {
        resetPressed(role)
        if shortcut.matches(self[role]), refs[role] != nil { return true }
        var newRef: EventHotKeyRef?
        if case let .combo(code, mask, _) = shortcut {
            guard handler != nil, RegisterEventHotKey(code, mask,
                EventHotKeyID(signature: 0x50564F49, id: role.rawValue),
                GetApplicationEventTarget(), 0, &newRef) == noErr else { return false }
        }
        if let old = refs[role] { UnregisterEventHotKey(old) }
        refs[role] = newRef
        return true
    }

    func edit(_ role: ShortcutRole) {
        guard editing == nil else { return }
        resetPressed(.hold)
        draft = nil
        warning = nil
        editing = role
        onChange()
        recorder = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, editing != nil else { return event }
            guard !event.isARepeat else { return nil }
            if event.keyCode == kVK_Escape { closeEditor(); return nil }
            if event.keyCode == kVK_Return && event.modifierFlags.intersection([.control,.option,.command,.shift]).isEmpty {
                save()
                return nil
            }
            if let value = Shortcut.capture(event) { select(value) }
            else {
                draft = nil
                warning = "Try a function key or add ⌘, ⌥ or ⌃ to a key."
            }
            return nil
        }
    }

    func select(_ value: Shortcut) {
        guard let role = editing else { return }
        warning = nil
        draft = value
        if value != .off && value.matches(self[role.other]) {
            warning = "Already used for “" + role.other.title + "”. Choose another shortcut."
            draft = nil
        }
    }

    func save() {
        guard let role = editing, let draft else { return }
        guard bind(draft, to: role) else {
            warning = "That shortcut is unavailable. Try another one."
            self.draft = nil
            return
        }
        bindings[role] = draft
        conflicts.remove(role)
        defaults.set(try? JSONEncoder().encode(draft), forKey: role.title)
        closeEditor()
    }

    func closeEditor() {
        if editing != nil || recorder != nil {
            for role in ShortcutRole.allCases { resetPressed(role) }
        }
        if let recorder { NSEvent.removeMonitor(recorder) }
        recorder = nil
        editing = nil
        draft = nil
        warning = nil
        onChange()
    }

    func allowCancel(_ active: Bool) {
        if active && cancelKey == nil {
            RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: 0x50564F49, id: 3),
                                GetApplicationEventTarget(), 0, &cancelKey)
        } else if !active, let key = cancelKey {
            UnregisterEventHotKey(key)
            cancelKey = nil
        }
    }
}
