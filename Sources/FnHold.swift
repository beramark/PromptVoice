import AppKit
import Carbon

/// Observe modifier changes without swallowing Fn shortcuts. Key-down events
/// are used only to detect a chord. No typed characters are read or saved.
@MainActor
final class FnHold {
    var changed: (Bool) -> Void = { _ in }
    private var poller: Task<Void, Never>?
    private var sawPhysicalKey = false
    var begin: () -> Bool = { false }
    var finish: () -> Void = {}
    var cancel: () -> Void = {}
    private var global: Any?
    private var local: Any?
    private var pending: Task<Void, Never>?
    private var pressed = false
    private var recording = false
    private let delay: Duration
    private let physicallyHeld: (() -> Bool)?
    private let currentFlags: () -> NSEvent.ModifierFlags
    private var key = HoldKey.fn
    private var otherFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
        if key == .fn { flags.insert(.numericPad) }
        return flags.subtracting(key.flag)
    }

    init(delay: Duration = .milliseconds(100), physicallyHeld: (() -> Bool)? = nil,
         currentFlags: (() -> NSEvent.ModifierFlags)? = nil) {
        self.delay = delay
        self.physicallyHeld = physicallyHeld
        self.currentFlags = currentFlags ?? { NSEvent.modifierFlags }
    }

    private func held(_ flags: NSEvent.ModifierFlags) -> Bool {
        physicallyHeld?() ?? key.isPhysicallyHeld(keyState: {
            CGEventSource.keyState(.combinedSessionState, key: $0)
        }, flags: flags)
    }

    @discardableResult
    func enable(_ active: Bool, globalAccess: Bool = false, key: HoldKey = .fn) -> Bool {
        if !active || key != self.key {
            poller?.cancel()
            poller = nil
            release(discard: true)
            self.key = key
        }
        if !active {
            if let global { NSEvent.removeMonitor(global) }
            if let local { NSEvent.removeMonitor(local) }
            global = nil
            local = nil
            return false
        }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown]
        if !globalAccess, let existing = global {
            NSEvent.removeMonitor(existing)
            global = nil
        }
        if globalAccess && global == nil {
            global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
                self?.handle(event)
            }
        }
        if local == nil {
            local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                self?.handle(event)
                return event
            }
        }
        // Poll independently of global event monitoring and Accessibility.
        if poller == nil {
            poller = Task { [weak self] in
                while !Task.isCancelled && self != nil {
                    self?.poll()
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
        }
        return true
    }

    private func poll() {
        let flags = currentFlags()
        sample(flags, down: held(flags))
    }

    func sample(_ flags: NSEvent.ModifierFlags) {
        sample(flags, down: flags.contains(key.physicalFlag))
    }

    private func sample(_ flags: NSEvent.ModifierFlags, down: Bool) {
        // Interrupt Fn + navigation, but don't rearm while Fn is still down.
        let navigation = key == .fn && flags.contains(.numericPad)
        if pressed && (navigation || (down && !flags.intersection(otherFlags).isEmpty)) { interrupt() }
        if down {
            guard !navigation, !sawPhysicalKey else { return }
            sawPhysicalKey = true
            press(flags)
        } else if pressed && (sawPhysicalKey || key != .fn || pending == nil) {
            release(discard: false)
        }
    }

    private func handle(_ event: NSEvent) {
        if event.type == .keyDown {
            if pressed { interrupt() }
            return
        }
        modifier(key: event.keyCode, flags: event.modifierFlags)
    }

    func modifier(key: UInt16, flags: NSEvent.ModifierFlags) {
        guard key == self.key.code else {
            if pressed { interrupt() }
            return
        }
        let sides: UInt = switch self.key {
        case .fn: 0
        case .command: UInt(NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK)
        case .option: UInt(NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK)
        case .control: UInt(NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK)
        }
        let required = flags.rawValue & sides == 0 ? self.key.flag : self.key.physicalFlag
        guard flags.contains(required) else { release(discard: false); return }
        if self.key == .fn && flags.contains(.numericPad) {
            if pressed { interrupt() }
            return
        }
        press(flags)
    }

    private func press(_ flags: NSEvent.ModifierFlags) {
        if held(flags) { sawPhysicalKey = true }
        guard !pressed else { return }
        pressed = true
        changed(true)
        guard flags.intersection(otherFlags).isEmpty else { return }
        pending = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            while !Task.isCancelled, let self, pressed {
                // Fn can arrive via flagsChanged before the hardware state catches up.
                // Once observed, keep watching even across a long transcription.
                if held(currentFlags()) {
                    sawPhysicalKey = true
                } else if sawPhysicalKey || key != .fn {
                    release(discard: false)
                    return
                }
                if !recording && begin() {
                    guard !Task.isCancelled, pressed else { return }
                    recording = true
                }
                try? await Task.sleep(for: .milliseconds(recording ? 25 : 35))
            }
        }
    }

    func interrupt() {
        let wasRecording = recording
        disarm()
        if wasRecording { cancel() }
    }

    /// A different control (e.g. Escape or the time limit) ended the session.
    func disarm() {
        pending?.cancel()
        pending = nil
        recording = false
        if pressed && !held(currentFlags()) { clearPress() }
    }

    private func clearPress() {
        sawPhysicalKey = false
        guard pressed else { return }
        pressed = false
        changed(false)
    }

    private func release(discard: Bool) {
        clearPress()
        let wasRecording = recording
        disarm()
        guard wasRecording else { return }
        if discard { cancel() } else { finish() }
    }
}
