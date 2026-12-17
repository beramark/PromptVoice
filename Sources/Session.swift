import AppKit
import AVFoundation
import Observation

enum MicSignalState: Equatable, Sendable { case connecting, live, silentDrop }

@Observable @MainActor
final class Session {
    enum Phase { case loading, idle, listening, finishing, failed }
    var phase = Phase.loading
    var waveform: [CGFloat] = Array(repeating: 0.08, count: 14)
    var last = ""
    var message = "Loading Whisper…"
    var holdPressed = false
    var shortcutStatus: LocalizedStringResource {
        if !keys.conflicts.isEmpty { return "Shortcut unavailable · Choose another key" }
        if micAccess != .authorized { return "Enable the microphone to dictate" }
        if holdPressed { return "Shortcut detected · Keep holding to dictate" }
        if !canPaste { return "Manual copy only · Enable Accessibility to paste" }
        if keys[.hold] == .off { return "Use the toggle shortcut or waveform menu" }
        return "Hold to dictate · Release to paste"
    }
    @ObservationIgnored var updateShortcut: () -> Void = {}
    @ObservationIgnored private var shuttingDown = false
    @ObservationIgnored private var processing: Task<Void, Never>?
    var holdingShortcut = false
    @ObservationIgnored private let fn = FnHold()
    var micAccess = AVCaptureDevice.authorizationStatus(for: .audio)
    var micSignal: MicSignalState = .live
    var selectedInputUID: String {
        didSet {
            defaults.set(selectedInputUID, forKey: "SelectedInputUID")
            micEngine.selectedDeviceUID = preferredUID
            refreshInputDevices()
            if phase == .idle, micAccess == .authorized, !shuttingDown {
                micEngine.shutdown()
                try? micEngine.prepare()
            }
        }
    }
    var selectedInputName: String {
        didSet { defaults.set(selectedInputName, forKey: "SelectedInputName") }
    }
    var inputDevices: [AudioInputDevice] = []
    var activeInputDevice: AudioInputDevice?
    var selectedInputUnavailable: Bool {
        !selectedInputUID.isEmpty && !inputDevices.contains { $0.id == selectedInputUID }
    }
    var unavailableInputLabel: String {
        (selectedInputName.isEmpty ? "Previous mic" : selectedInputName) + " (Unavailable)"
    }
    private var preferredUID: String? { selectedInputUID.isEmpty ? nil : selectedInputUID }
    var canPaste = AXIsProcessTrusted()
    var level: CGFloat = 0
    var seconds = 0
    var destinationName = ""
    var isBusy: Bool { phase == .listening || phase == .finishing }
    private let defaults: UserDefaults
    let keys: Shortcuts
    let vocabulary: VocabularyStore
    var removeFillers: Bool {
        didSet {
            defaults.set(removeFillers, forKey: "RemoveFillers")
            prewarmCleanup()
        }
    }
    private var wantsAI: Bool {
        didSet {
            defaults.set(wantsAI, forKey: "AICleanupEnabled")
            prewarmCleanup()
        }
    }
    var aiCleanupEnabled: Bool {
        get { wantsAI && aiCleanupAvailable }
        set { wantsAI = newValue }
    }
    var aiCleanupAvailable: Bool { LocalAICleaner.isAvailable }
    var aiCleanupStatus: String { LocalAICleaner.statusLabel }
    @ObservationIgnored private let cleanup = TextCleanupPipeline()
    @ObservationIgnored var updateIcon: (Bool) -> Void = { _ in }
    @ObservationIgnored private var overlay: Overlay?
    @ObservationIgnored private var permissionPoll: Task<Void, Never>?
    @ObservationIgnored private var loader: Task<Void, Never>?
    @ObservationIgnored private var prewarmTask: Task<Void, Never>?
    @ObservationIgnored private var pendingClipboard: (swap: ClipboardSwap, task: Task<Void, Never>)?
    @ObservationIgnored private let decoder = Decoder()
    @ObservationIgnored private let micEngine = MicrophoneEngine()
    @ObservationIgnored private var activeAudio: AudioBuffer?
    @ObservationIgnored private var pendingComboHold = false
    @ObservationIgnored private var target: Destination?
    @ObservationIgnored private var recordingStart: ContinuousClock.Instant?
    @ObservationIgnored private var meter: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selectedInputName = defaults.string(forKey: "SelectedInputName") ?? ""
        selectedInputUID = defaults.string(forKey: "SelectedInputUID") ?? ""
        keys = Shortcuts(defaults: defaults)
        vocabulary = VocabularyStore(defaults: defaults)
        removeFillers = defaults.object(forKey: "RemoveFillers") as? Bool ?? true
        wantsAI = defaults.object(forKey: "AICleanupEnabled") as? Bool ?? LocalAICleaner.isAvailable
        micEngine.selectedDeviceUID = preferredUID
    }

    func selectInput(uid: String) {
        guard !isBusy, !shuttingDown else { return }
        if uid.isEmpty {
            selectedInputName = ""
        } else if let device = inputDevices.first(where: { $0.id == uid }) {
            selectedInputName = device.name
        } else if uid != selectedInputUID {
            selectedInputName = AudioDevices.availableInputs().first(where: { $0.id == uid })?.name ?? ""
        }
        selectedInputUID = uid
    }

    func refreshInputDevices() {
        inputDevices = AudioDevices.availableInputs()
        activeInputDevice = micEngine.capturing ? micEngine.activeDevice :
            AudioDevices.resolveInput(selectedUID: preferredUID, from: inputDevices)
        if let selected = inputDevices.first(where: { $0.id == selectedInputUID }), selected.name != selectedInputName {
            selectedInputName = selected.name
        }
    }

    nonisolated static func nextMicSignal(current _: MicSignalState, isBluetooth: Bool, elapsed: Double,
                                          health: AudioBuffer.StreamHealth) -> MicSignalState {
        if health.hasNonZeroAudio {
            return health.consecutiveExactZeroSeconds >= 2 ? .silentDrop : .live
        }
        if elapsed >= 2.5 { return .silentDrop }
        return isBluetooth ? .connecting : .live
    }

    nonisolated static func isStalled(elapsed: Double, isBluetooth: Bool, health: AudioBuffer.StreamHealth,
                                      now: ContinuousClock.Instant = .now) -> Bool {
        if health.callbackCount > 0 {
            return health.lastCallback.map { $0.duration(to: now) > .seconds(1.5) } ?? false
        }
        return elapsed >= (isBluetooth ? 4.0 : 2.0)
    }

    private func hud() -> Overlay? {
        guard !shuttingDown else { return nil }
        if overlay == nil { overlay = Overlay(session: self) }
        return overlay
    }

    func prewarmCleanup() {
        prewarmTask?.cancel()
        prewarmTask = nil
        guard !shuttingDown, aiCleanupEnabled else { return }
        prewarmTask = Task { [cleanup, entries = vocabulary.entries, removeFillers] in
            guard !Task.isCancelled else { return }
            await cleanup.prewarm(vocabulary: entries, removeFillers: removeFillers)
        }
    }

    func shutdown() async {
        guard !shuttingDown else { await processing?.value; return }
        shuttingDown = true
        permissionPoll?.cancel()
        permissionPoll = nil
        loader?.cancel()
        loader = nil
        prewarmTask?.cancel()
        prewarmTask = nil
        flushPendingClipboard()
        fn.enable(false)
        keys.teardown()
        clearControls()
        micEngine.shutdown()
        overlay?.teardown()
        overlay = nil
        activeAudio = nil
        recordingStart = nil
        target = nil
        updateIcon(false)
        await processing?.value
        // Free Metal buffers before the framework runs its process-exit handlers.
        await decoder.unload()
    }

    func handleShortcut(_ role: ShortcutRole, down: Bool) {
        guard !shuttingDown else { return }
        if !down && role == .hold {
            pendingComboHold = false
            holdPressed = false
            if holdingShortcut { finish() }
            return
        }
        guard keys.editing == nil else { return }
        if role == .toggle {
            if down { toggle() }
        } else if phase == .idle {
            holdPressed = startHold()
        } else if phase == .finishing || phase == .loading {
            pendingComboHold = true
            holdPressed = true
        }
    }

    func start() {
        guard !shuttingDown, loader == nil else { return }
        micEngine.onDevicesChanged = { [weak self] in self?.refreshInputDevices() }
        micEngine.startMonitoringDevices()
        keys.action = { [weak self] role, down in self?.handleShortcut(role, down: down) }
        keys.cancel = { [weak self] in self?.cancel() }
        keys.onChange = { [weak self] in
            self?.checkPermissions()
            self?.updateShortcut()
        }
        keys.register()
        fn.changed = { [weak self] pressed in self?.holdPressed = pressed }
        fn.begin = { [weak self] in self?.startHold() ?? false }
        fn.finish = { [weak self] in self?.finish() }
        fn.cancel = { [weak self] in self?.cancel() }
        checkPermissions()
        // The user can grant access in Settings while this window is closed.
        permissionPoll = Task { [weak self] in
            while !Task.isCancelled, let self, !shuttingDown {
                try? await Task.sleep(for: .seconds(canPaste && micAccess == .authorized ? 15 : 2))
                guard !Task.isCancelled else { return }
                checkPermissions()
            }
        }
        loader = Task {
            do {
                guard !shuttingDown else { return }
                try await decoder.load()
                guard !shuttingDown else { return }
                if micAccess == .authorized { try? micEngine.prepare() }
                prewarmCleanup()
                complete("Ready to dictate", showStatus: false)
            } catch {
                guard !shuttingDown else { return }
                clearControls()
                phase = .failed
                message = error.localizedDescription
            }
        }
    }

    private func startHold() -> Bool {
        guard phase == .idle, keys.editing == nil else { return false }
        startRecording()
        holdingShortcut = phase == .listening
        return holdingShortcut
    }

    func checkPermissions() {
        guard !shuttingDown else { return }
        refreshInputDevices()
        micAccess = AVCaptureDevice.authorizationStatus(for: .audio)
        canPaste = AXIsProcessTrusted()
        if phase == .idle, micAccess == .authorized { try? micEngine.prepare() }
        if keys.editing != nil {
            pendingComboHold = false
            holdPressed = false
        }
        if case let .modifier(key) = keys[.hold], keys.editing == nil {
            fn.enable(micAccess == .authorized, globalAccess: canPaste, key: key)
        } else {
            fn.enable(false)
        }
    }

    func requestMic() {
        if micAccess == .notDetermined {
            Task {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
                checkPermissions()
            }
        } else { settings("Microphone") }
    }

    func requestPaste() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        settings("Accessibility")
    }

    private func settings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
            NSWorkspace.shared.open(url)
        }
    }

    func toggle() {
        guard !shuttingDown, keys.editing == nil else { return }
        if phase == .listening { finish(); return }
        startRecording()
    }

    private func startRecording() {
        guard phase == .idle, !shuttingDown else { return }
        if micAccess != .authorized { checkPermissions() }
        guard micAccess == .authorized else {
            message = "Enable microphone access, then press the shortcut again."
            requestMic()
            return
        }
        micEngine.selectedDeviceUID = preferredUID
        do { activeAudio = try micEngine.startCapture() } catch {
            message = error.localizedDescription
            hud()?.show(temporary: true)
            return
        }
        activeInputDevice = micEngine.activeDevice
        let isBluetooth = activeInputDevice?.isBluetooth ?? false
        micSignal = isBluetooth ? .connecting : .live
        let start = ContinuousClock.now
        recordingStart = start
        target = Destination.current()
        destinationName = target?.app.localizedName ?? "Practice"
        waveform = Array(repeating: 0.08, count: 14)
        level = 0
        seconds = 0
        phase = .listening
        message = "Listening"
        keys.allowCancel(true)
        updateIcon(true)
        hud()?.show()
        meter = Task {
            var liveStart: ContinuousClock.Instant? = isBluetooth ? nil : start
            while !Task.isCancelled, let audio = activeAudio {
                guard micEngine.isRunning else { cancel("Microphone disconnected"); return }
                let health = audio.streamHealth
                let now = ContinuousClock.now
                let duration = start.duration(to: now)
                let elapsed = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
                if Self.isStalled(elapsed: elapsed, isBluetooth: isBluetooth, health: health, now: now) {
                    cancel("Microphone disconnected")
                    return
                }
                if duration >= .seconds(120) { finish(); return }
                micSignal = Self.nextMicSignal(current: micSignal, isBluetooth: isBluetooth, elapsed: elapsed, health: health)
                if liveStart == nil && health.hasNonZeroAudio { liveStart = now }
                seconds = liveStart.map { Int($0.duration(to: now).components.seconds) } ?? 0
                let amplitude = min(1, CGFloat(audio.level) * 14)
                level += (amplitude - level) * (amplitude > level ? 0.7 : 0.25)
                waveform = Array(waveform.dropFirst()) + [micSignal == .live ? max(0.08, level) : 0.08]
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    private func clearControls() {
        fn.disarm()
        keys.resetPressed(.hold)
        pendingComboHold = false
        holdingShortcut = false
        holdPressed = false
        meter?.cancel()
        meter = nil
        micSignal = .live
        keys.allowCancel(false)
    }

    func cancel(_ reason: String = "Dictation cancelled") {
        if pendingComboHold {
            pendingComboHold = false
            holdPressed = false
        }
        guard phase == .listening, !shuttingDown else { return }
        micEngine.stopCapture()
        activeAudio = nil
        recordingStart = nil
        clearControls()
        updateIcon(false)
        complete(reason)
    }

    private func finish() {
        guard phase == .listening, let audio = activeAudio else { return }
        let startedAt = recordingStart
        recordingStart = nil
        let heldDuration = startedAt.map {
            let d = $0.duration(to: .now)
            return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        } ?? 0
        clearControls()
        phase = .finishing
        message = "Transcribing…"
        processing = Task { [self] in
            do {
                // Keep the last syllable when the user releases mid-word.
                if !shuttingDown { try? await Task.sleep(for: .milliseconds(120)) }
                guard !shuttingDown else { return }
                let captureFailed = !micEngine.stopCapture()
                let health = audio.streamHealth
                let recordingDuration = audio.durationSeconds
                activeAudio = nil
                updateIcon(false)
                if !health.hasNonZeroAudio && max(recordingDuration, heldDuration) >= 0.4 {
                    complete(captureFailed ? "Microphone disconnected" : "No microphone signal — check mic connection")
                    return
                }
                let dropped = captureFailed || health.consecutiveExactZeroSeconds >= 2
                let emptyMessage = captureFailed ? "Microphone disconnected" :
                    (dropped ? "Microphone dropped — reconnect mic" : "No speech detected")
                let samples = try audio.snapshot()
                let raw = try await decoder.decode(samples, prompt: vocabulary.whisperPrompt)
                guard !shuttingDown else { return }
                guard !raw.isEmpty else { complete(emptyMessage); return }
                let useAI = aiCleanupEnabled
                if useAI { message = "Cleaning up…" }
                let text = await cleanup.process(raw, vocabulary: vocabulary.entries,
                                                 removeFillers: removeFillers, useAI: useAI)
                guard !shuttingDown else { return }
                guard !text.isEmpty else { complete(emptyMessage); return }
                last = text
                flushPendingClipboard()
                if let target, let swap = await target.paste(text, shouldAbortWait: { [weak self] in
                    self?.shouldAbortPasteWait() ?? true
                }) {
                    scheduleClipboardRestore(swap)
                    complete(dropped ? "Paste sent (mic dropped early)" : "Paste sent to " + destinationName)
                } else {
                    complete(target == nil ? "Practice saved in PromptVoice" : "Use Copy in the PromptVoice menu")
                }
            } catch { complete(error.localizedDescription) }
        }
    }

    func shouldAbortPasteWait() -> Bool {
        shuttingDown || holdPressed || pendingComboHold
    }

    private func flushPendingClipboard() {
        pendingClipboard?.task.cancel()
        pendingClipboard?.swap.restore()
        pendingClipboard = nil
    }

    func scheduleClipboardRestore(_ swap: ClipboardSwap) {
        guard !shuttingDown else { swap.restore(); return }
        pendingClipboard = (swap, Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            swap.restore()
            self?.pendingClipboard = nil
        })
    }

    func complete(_ status: String, showStatus: Bool = true) {
        recordingStart = nil
        target = nil
        guard !shuttingDown else { return }
        micSignal = .live
        activeInputDevice = AudioDevices.resolveInput(selectedUID: preferredUID, from: inputDevices)
        message = status
        phase = .idle
        if pendingComboHold && keys.editing == nil {
            pendingComboHold = false
            holdPressed = startHold()
        } else {
            pendingComboHold = false
            holdPressed = false
            if showStatus { hud()?.show(temporary: true) }
        }
    }

    func copyLast() {
        guard !last.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(last, forType: .string)
        message = "Copied to clipboard"
    }
}
