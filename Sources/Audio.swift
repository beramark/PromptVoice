import AVFoundation
import Accelerate
import CoreAudio
import AudioToolbox
import Synchronization
import os

struct AudioInputDevice: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let deviceID: AudioDeviceID
    let name: String
    let isBluetooth: Bool
    let isDefault: Bool
}

private func address(_ selector: AudioObjectPropertySelector,
                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

enum AudioDevices {
    fileprivate static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func read<T: BitwiseCopyable>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                                 initial: T) -> T? {
        var property = address(selector)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var property = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    fileprivate static func alive(_ id: AudioDeviceID) -> Bool {
        read(id, kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0)) == 1
    }

    fileprivate static func sampleRate(_ id: AudioDeviceID) -> Double? {
        read(id, kAudioDevicePropertyNominalSampleRate, initial: 0.0)
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var property = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &property, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else { return false }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, storage) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        return list.contains { $0.mNumberChannels > 0 }
    }

    static func availableInputs() -> [AudioInputDevice] {
        var property = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.stride)
        guard AudioObjectGetPropertyData(system, &property, 0, nil, &size, &ids) == noErr else { return [] }
        let defaultID = read(system, kAudioHardwarePropertyDefaultInputDevice, initial: AudioDeviceID(0))
        return ids.compactMap { id -> AudioInputDevice? in
            var hidden = address(kAudioDevicePropertyIsHidden)
            if AudioObjectHasProperty(id, &hidden),
               read(id, hidden.mSelector, initial: UInt32(0)) == 1 { return nil }
            guard alive(id), hasInput(id), let uid = string(id, kAudioDevicePropertyDeviceUID), !uid.isEmpty,
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            let transport = read(id, kAudioDevicePropertyTransportType, initial: UInt32(0))
            if transport == kAudioDeviceTransportTypeAggregate && uid.hasPrefix("CADefaultDeviceAggregate") { return nil }
            let bluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
            return AudioInputDevice(id: uid, deviceID: id, name: name, isBluetooth: bluetooth, isDefault: id == defaultID)
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    static func resolveInput(selectedUID: String?, from devices: [AudioInputDevice]? = nil) -> AudioInputDevice? {
        let inputs = devices ?? availableInputs()
        if let selectedUID, !selectedUID.isEmpty, let match = inputs.first(where: { $0.id == selectedUID }) {
            return match
        }
        return inputs.first(where: { $0.isDefault }) ?? inputs.first
    }
}

final class AudioBuffer: @unchecked Sendable {
    struct StreamHealth: Sendable, Equatable {
        let callbackCount: Int
        let hasNonZeroAudio: Bool
        let consecutiveExactZeroSeconds: Double
        let lastCallback: ContinuousClock.Instant?
    }

    private var callbackCount = 0
    private var hasNonZeroAudio = false
    private var consecutiveExactZeroFrames = 0
    private var lastCallback: ContinuousClock.Instant?
    private let lock = NSLock()
    private let converter: AVAudioConverter
    private var samples: [Float] = []
    private var power: Float = 0
    private var failed = false

    init(format: AVAudioFormat) throws {
        guard format.channelCount > 0, format.sampleRate > 0,
              let mono = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let converter = AVAudioConverter(from: format, to: mono) else { throw VoiceError.input }
        converter.downmix = true
        self.converter = converter
    }

    private static func peak(_ buffer: AVAudioPCMBuffer) -> Float {
        guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { return 0 }
        var peak: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            var magnitude: Float = 0
            vDSP_maxmgv(channels[channel], vDSP_Stride(buffer.stride), &magnitude, vDSP_Length(buffer.frameLength))
            peak = max(peak, magnitude)
        }
        return peak
    }

    func append(_ buffer: AVAudioPCMBuffer, rawPeak: Float? = nil) {
        lock.lock()
        defer { lock.unlock() }
        callbackCount += 1
        lastCallback = .now
        if (rawPeak ?? Self.peak(buffer)) > 1e-7 {
            hasNonZeroAudio = true
            consecutiveExactZeroFrames = 0
        } else if hasNonZeroAudio {
            consecutiveExactZeroFrames += Int(buffer.frameLength)
        }
        let size = Double(buffer.frameLength) * 16000 / buffer.format.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: AVAudioFrameCount(size + 128)) else { return }
        // Each callback supplies one buffer. A subsequent pull must not repeat it.
        nonisolated(unsafe) var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return buffer
        }
        guard status != .error, let data = out.floatChannelData?[0] else {
            failed = true
            return
        }
        guard out.frameLength > 0 else { return }
        let frame = UnsafeBufferPointer(start: data, count: Int(out.frameLength))
        power = vDSP.rootMeanSquare(frame)
        samples.append(contentsOf: frame)
    }

    func reset() {
        lock.withLock {
            callbackCount = 0
            lastCallback = nil
            hasNonZeroAudio = false
            consecutiveExactZeroFrames = 0
            converter.reset()
            samples.removeAll(keepingCapacity: true)
            power = 0
            failed = false
        }
    }

    var streamHealth: StreamHealth {
        lock.withLock {
            StreamHealth(callbackCount: callbackCount, hasNonZeroAudio: hasNonZeroAudio,
                         consecutiveExactZeroSeconds: Double(consecutiveExactZeroFrames) / converter.inputFormat.sampleRate,
                         lastCallback: lastCallback)
        }
    }

    var durationSeconds: Double { lock.withLock { Double(samples.count) / 16000.0 } }
    var level: Float { lock.withLock { power } }
    func snapshot() throws -> [Float] {
        try lock.withLock {
            if failed { throw VoiceError.input }
            return samples
        }
    }
}

// One producer (AUHAL) and one consumer (convertQueue). A slot remains occupied
// through conversion. Producer and consumer coordinate without blocking locks.
final class RenderContext: @unchecked Sendable {
    private static let slotCount = 32
    private static let slotMask = slotCount - 1

    private struct Slot {
        let list: UnsafeMutableAudioBufferListPointer
        var frames: UInt32 = 0
    }

    private class RingState: @unchecked Sendable {
        func begin() {}
        func finish() {}
        func markFailed() {}
        var isFailed: Bool { false }
        func producerPrepareSlot(frames: UInt32, capacity: UInt32) -> Int? { nil }
        func producerCommitWrite(to next: Int) {}
        func consumerReadIndex() -> Int { 0 }
        func consumerWriteIndex() -> Int { 0 }
        func consumerAdvanceRead(to next: Int) {}
    }

    @available(macOS 15.0, *)
    private final class AtomicRingState: RingState, @unchecked Sendable {
        private let capturing = Atomic<Bool>(false)
        private let failed = Atomic<Bool>(false)
        private let read = Atomic<Int>(0)
        private let write = Atomic<Int>(0)

        override func begin() {
            read.store(0, ordering: .relaxed)
            write.store(0, ordering: .relaxed)
            failed.store(false, ordering: .relaxed)
            capturing.store(true, ordering: .releasing)
        }

        override func finish() {
            capturing.store(false, ordering: .releasing)
        }

        override func markFailed() {
            failed.store(true, ordering: .releasing)
        }

        override var isFailed: Bool { failed.load(ordering: .acquiring) }

        override func producerPrepareSlot(frames: UInt32, capacity: UInt32) -> Int? {
            guard capturing.load(ordering: .acquiring), !failed.load(ordering: .acquiring) else { return nil }
            let w = write.load(ordering: .relaxed)
            let r = read.load(ordering: .acquiring)
            guard frames <= capacity, (w &- r) < RenderContext.slotCount else {
                failed.store(true, ordering: .releasing)
                return nil
            }
            return w
        }

        override func producerCommitWrite(to next: Int) {
            write.store(next, ordering: .releasing)
        }

        override func consumerReadIndex() -> Int { read.load(ordering: .relaxed) }
        override func consumerWriteIndex() -> Int { write.load(ordering: .acquiring) }
        override func consumerAdvanceRead(to next: Int) { read.store(next, ordering: .releasing) }
    }

    private final class FallbackRingState: RingState, @unchecked Sendable {
        private var lock = os_unfair_lock()
        private var capturing = false
        private var failed = false
        private var read = 0
        private var write = 0

        override func begin() {
            os_unfair_lock_lock(&lock)
            read = 0
            write = 0
            failed = false
            capturing = true
            os_unfair_lock_unlock(&lock)
        }

        override func finish() {
            os_unfair_lock_lock(&lock)
            capturing = false
            os_unfair_lock_unlock(&lock)
        }

        override func markFailed() {
            if os_unfair_lock_trylock(&lock) {
                failed = true
                os_unfair_lock_unlock(&lock)
            }
        }

        override var isFailed: Bool {
            os_unfair_lock_lock(&lock)
            defer { os_unfair_lock_unlock(&lock) }
            return failed
        }

        override func producerPrepareSlot(frames: UInt32, capacity: UInt32) -> Int? {
            guard os_unfair_lock_trylock(&lock) else { return nil }
            defer { os_unfair_lock_unlock(&lock) }
            guard capturing, !failed else { return nil }
            guard frames <= capacity, (write &- read) < RenderContext.slotCount else {
                failed = true
                return nil
            }
            return write
        }

        override func producerCommitWrite(to next: Int) {
            guard os_unfair_lock_trylock(&lock) else { return }
            write = next
            os_unfair_lock_unlock(&lock)
        }

        override func consumerReadIndex() -> Int {
            os_unfair_lock_lock(&lock)
            defer { os_unfair_lock_unlock(&lock) }
            return read
        }

        override func consumerWriteIndex() -> Int {
            os_unfair_lock_lock(&lock)
            defer { os_unfair_lock_unlock(&lock) }
            return write
        }

        override func consumerAdvanceRead(to next: Int) {
            os_unfair_lock_lock(&lock)
            read = next
            os_unfair_lock_unlock(&lock)
        }
    }

    private let state: RingState
    private let convertQueue = DispatchQueue(label: "local.promptvoice.audio", qos: .userInitiated)
    private let ready: DispatchSourceUserDataAdd
    private let buffers: [AVAudioPCMBuffer]
    private let slots: UnsafeMutableBufferPointer<Slot>
    private let capacity: UInt32
    private let unit: AudioUnit
    let format: AVAudioFormat
    let buffer: AudioBuffer
    var renderFailed: Bool { state.isFailed }

    init(unit: AudioUnit, format: AVAudioFormat, capacity: UInt32) throws {
        self.unit = unit
        self.format = format
        self.capacity = capacity
        if #available(macOS 15.0, *) {
            state = AtomicRingState()
        } else {
            state = FallbackRingState()
        }
        buffer = try AudioBuffer(format: format)
        buffers = try (0..<Self.slotCount).map { _ in
            guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { throw VoiceError.input }
            return pcm
        }
        slots = UnsafeMutableBufferPointer<Slot>.allocate(capacity: Self.slotCount)
        for index in buffers.indices {
            slots.initializeElement(at: index, to: Slot(list: UnsafeMutableAudioBufferListPointer(buffers[index].mutableAudioBufferList)))
        }
        ready = DispatchSource.makeUserDataAddSource(queue: convertQueue)
        ready.setEventHandler { [weak self] in self?.drain() }
        ready.activate()
    }

    deinit {
        ready.cancel()
        slots.deinitialize()
        slots.deallocate()
    }

    func begin() {
        buffer.reset()
        state.begin()
    }

    func markFailed() {
        state.markFailed()
    }

    // Called after AudioOutputUnitStop. Explicitly drain any coalesced signal
    // that has not yet scheduled its handler on the conversion queue.
    func finish() {
        state.finish()
        convertQueue.sync { drain() }
    }

    private func drain() {
        while true {
            let r = state.consumerReadIndex()
            let w = state.consumerWriteIndex()
            guard r != w else { break }
            let slotIndex = r & Self.slotMask
            let pcm = buffers[slotIndex]
            pcm.frameLength = slots[slotIndex].frames
            buffer.append(pcm)
            state.consumerAdvanceRead(to: r &+ 1)
        }
    }

    func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>,
                _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard frames > 0 else { return noErr }
        guard let writeIndex = state.producerPrepareSlot(frames: frames, capacity: capacity) else { return noErr }

        let slot = slots.baseAddress! + (writeIndex & Self.slotMask)
        for i in slot.pointee.list.indices {
            slot.pointee.list[i].mDataByteSize = frames * UInt32(MemoryLayout<Float>.stride)
        }
        let status = AudioUnitRender(unit, flags, time, bus, frames, slot.pointee.list.unsafeMutablePointer)
        guard status == noErr else {
            state.markFailed()
            return status
        }
        slot.pointee.frames = frames
        state.producerCommitWrite(to: writeIndex &+ 1)
        ready.add(data: 1)
        return noErr
    }
}

private final class PropertyListener {
    private let object: AudioObjectID
    private var property: AudioObjectPropertyAddress
    // Call through C function pointers so Swift does not bridge the same
    // closure into two different blocks. Removal requires pointer identity.
    private typealias Block = @convention(block) (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void
    private typealias Registration = @convention(c) (AudioObjectID, UnsafePointer<AudioObjectPropertyAddress>,
                                                    DispatchQueue?, @escaping Block) -> OSStatus
    private let block: Block

    init?(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, changed: @escaping @MainActor @Sendable () -> Void) {
        self.object = object
        property = address(selector)
        block = { _, _ in Task { @MainActor in changed() } }
        let add: Registration = AudioObjectAddPropertyListenerBlock
        guard add(object, &property, .main, block) == noErr else { return nil }
    }

    deinit {
        let remove: Registration = AudioObjectRemovePropertyListenerBlock
        _ = remove(object, &property, .main, block)
    }
}

// The unit owns its callback registration, whose unretained context must
// remain alive until disposal, including on partial initialization failure.
private final class InputUnit {
    let unit: AudioUnit
    private(set) var context: RenderContext!
    var listeners: [PropertyListener] = []

    init(device: AudioDeviceID) throws {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentInstanceNew(component, &instance) == noErr, let instance else { throw VoiceError.input }
        unit = instance

        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1))
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0))
        try set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device)

        var hw = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: hw))
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hw, &size) == noErr,
              hw.mSampleRate > 0, hw.mChannelsPerFrame > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: hw.mSampleRate,
                                         channels: hw.mChannelsPerFrame > 2 ? 1 : hw.mChannelsPerFrame) else {
            throw VoiceError.input
        }
        try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, format.streamDescription.pointee)
        // Multi-channel devices (>2 ch) map channel 0 so mono capture stays deterministic.
        if hw.mChannelsPerFrame > 2 {
            try set(kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 1, Int32(0))
        }
        var maximum: UInt32 = 0
        size = UInt32(MemoryLayout.size(ofValue: maximum))
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                   &maximum, &size) == noErr else { throw VoiceError.input }
        let renderContext = try RenderContext(unit: unit, format: format, capacity: max(4096, maximum))
        context = renderContext
        let callback = AURenderCallbackStruct(inputProc: { ref, flags, time, bus, frames, _ in
            Unmanaged<RenderContext>.fromOpaque(ref).takeUnretainedValue().render(flags, time, bus, frames)
        }, inputProcRefCon: Unmanaged.passUnretained(renderContext).toOpaque())
        try set(kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, callback)
        guard AudioUnitInitialize(unit) == noErr else { throw VoiceError.input }
    }

    private func set<T: BitwiseCopyable>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope,
                                         _ bus: AudioUnitElement, _ value: T) throws {
        let status = withUnsafePointer(to: value) {
            AudioUnitSetProperty(unit, property, scope, bus, $0, UInt32(MemoryLayout<T>.size))
        }
        guard status == noErr else { throw VoiceError.input }
    }

    @discardableResult
    func stop() -> Bool {
        let status = AudioOutputUnitStop(unit)
        if status != noErr { context?.markFailed() }
        context?.finish()
        return status == noErr
    }

    deinit {
        listeners.removeAll()
        stop()
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }
}

@MainActor
final class MicrophoneEngine {
    var selectedDeviceUID: String?
    private(set) var activeDevice: AudioInputDevice?
    private(set) var capturing = false
    var onDevicesChanged: (() -> Void)?
    private var systemListeners: [PropertyListener] = []
    private var input: InputUnit?
    private var deviceAlive = false
    private var configChanged = false

    var isRunning: Bool { capturing && deviceAlive && input?.context.renderFailed == false }

    func startMonitoringDevices() {
        guard systemListeners.isEmpty else { return }
        systemListeners = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice].compactMap { selector in
            PropertyListener(AudioDevices.system, selector) { [weak self] in
                guard let self, !systemListeners.isEmpty else { return }
                handleConfigChange()
            }
        }
    }

    func prepare() throws {
        startMonitoringDevices()
        guard !capturing else { return }
        guard let device = AudioDevices.resolveInput(selectedUID: selectedDeviceUID) else {
            tearDownInput()
            throw VoiceError.input
        }
        if let input, deviceAlive, activeDevice?.deviceID == device.deviceID, activeDevice?.id == device.id,
           input.context.format.sampleRate == AudioDevices.sampleRate(device.deviceID) {
            activeDevice = device
            return
        }

        tearDownInput()
        let prepared = try InputUnit(device: device.deviceID)
        prepared.listeners = [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate].compactMap { selector in
            PropertyListener(device.deviceID, selector) { [weak self, weak prepared] in
                guard let self, let prepared, input === prepared else { return }
                handleConfigChange()
            }
        }
        input = prepared
        activeDevice = device
        deviceAlive = true
    }

    private func handleConfigChange() {
        if capturing, let activeDevice {
            configChanged = true
            if !AudioDevices.alive(activeDevice.deviceID) { deviceAlive = false }
        } else {
            tearDownInput()
        }
        onDevicesChanged?()
    }

    func startCapture() throws -> AudioBuffer {
        guard !capturing else { throw VoiceError.input }
        for attempt in 0..<2 {
            do {
                try prepare()
                guard let input else { throw VoiceError.input }
                input.context.begin()
                guard AudioOutputUnitStart(input.unit) == noErr else { throw VoiceError.input }
                capturing = true
                return input.context.buffer
            } catch {
                tearDownInput()
                if attempt == 1 { throw error }
            }
        }
        throw VoiceError.input
    }

    @discardableResult
    func stopCapture() -> Bool {
        guard capturing else { return true }
        let stoppedCleanly = input?.stop() ?? false
        let captureFailed = !stoppedCleanly || !deviceAlive || input?.context.renderFailed == true
        capturing = false
        if configChanged || captureFailed { tearDownInput() }
        return !captureFailed
    }

    private func tearDownInput() {
        input = nil
        activeDevice = nil
        deviceAlive = false
        configChanged = false
    }

    func shutdown() {
        systemListeners.removeAll()
        stopCapture()
        tearDownInput()
    }
}
