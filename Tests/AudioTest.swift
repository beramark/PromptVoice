import AVFoundation
import AudioToolbox

@main @MainActor
struct AudioTest {
    // Feed a software converter directly so the real render queue and stop
    // path run with deterministic samples and no input or output device.
    nonisolated static func checkOfflineRender() throws {
        var description = AudioComponentDescription(componentType: kAudioUnitType_FormatConverter,
            componentSubType: kAudioUnitSubType_AUConverter, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        let component = AudioComponentFindNext(nil, &description)!
        precondition(AudioComponentInstanceNew(component, &instance) == noErr)
        let unit = instance!
        defer { AudioUnitUninitialize(unit); AudioComponentInstanceDispose(unit) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        for scope in [kAudioUnitScope_Input, kAudioUnitScope_Output] {
            precondition(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, scope, 0, format.streamDescription,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr)
        }
        var callback = AURenderCallbackStruct(inputProc: { _, _, stamp, _, frames, data in
            let channels = UnsafeMutableAudioBufferListPointer(data!)
            let p = channels[0].mData!.assumingMemoryBound(to: Float.self)
            p.update(repeating: Float(stamp.pointee.mSampleTime + 1) / 256000, count: Int(frames))
            return noErr
        }, inputProcRefCon: nil)
        precondition(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input,
            0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr)
        precondition(AudioUnitInitialize(unit) == noErr)
        let context = try RenderContext(unit: unit, format: format, capacity: 4096)
        var flags = AudioUnitRenderActionFlags()
        var stamp = AudioTimeStamp()
        stamp.mFlags = .sampleTimeValid
        for _ in 0..<20 {
            context.begin()
            var expected = [Float]()
            for i in 0..<30 {
                let n = i % 2 == 0 ? 512 : 160
                let value = Float(stamp.mSampleTime + 1) / 256000
                precondition(context.render(&flags, &stamp, 0, UInt32(n)) == noErr)
                stamp.mSampleTime += Double(n)
                expected += Array(repeating: value, count: n)
            }
            context.finish()
            let samples = try context.buffer.snapshot()
            precondition(samples == expected)
            precondition(context.buffer.streamHealth.callbackCount == 30)
        }
        context.begin()
        _ = context.render(&flags, &stamp, 0, 4097)
        precondition(context.renderFailed)
        context.finish()
        print("Offline conversion passed for 600 variable-length slices, stop/drain, reset and oversize rejection")
    }

    static func checkStreamHealth() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let audio = try AudioBuffer(format: format)
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 12000)!
        pcm.frameLength = pcm.frameCapacity
        let channels = pcm.floatChannelData!
        for i in 0..<2 { channels[i].update(repeating: 0, count: Int(pcm.frameLength)) }
        let initial = AudioBuffer.StreamHealth(callbackCount: 0, hasNonZeroAudio: false,
                                               consecutiveExactZeroSeconds: 0, lastCallback: nil)
        precondition(audio.streamHealth == initial)
        audio.append(pcm)
        precondition(audio.streamHealth.callbackCount == 1 && audio.streamHealth.lastCallback != nil)
        precondition(!audio.streamHealth.hasNonZeroAudio && audio.streamHealth.consecutiveExactZeroSeconds == 0)
        channels[1][100] = -0.00001
        audio.append(pcm)
        precondition(audio.streamHealth.hasNonZeroAudio)
        channels[1][100] = 0
        for _ in 0..<8 { audio.append(pcm) }
        precondition(audio.streamHealth.callbackCount == 10 && audio.streamHealth.consecutiveExactZeroSeconds == 2)
        channels[0][70] = 0.02
        audio.append(pcm, rawPeak: 0.02)
        precondition(audio.streamHealth.hasNonZeroAudio && audio.streamHealth.consecutiveExactZeroSeconds == 0)
        audio.append(pcm, rawPeak: 1e-7)
        precondition(audio.streamHealth.consecutiveExactZeroSeconds == 0.25)
        audio.reset()
        precondition(audio.streamHealth == initial)
        // Right-channel-only stereo input must downmix into nonzero mono samples.
        for frame in 0..<Int(pcm.frameLength) {
            channels[0][frame] = 0
            channels[1][frame] = 0.25 * sinf(2 * .pi * 440 * Float(frame) / 48000)
        }
        audio.append(pcm)
        precondition(audio.streamHealth.hasNonZeroAudio)
        let downmixed = try audio.snapshot()
        let rightPeak = downmixed.map { abs($0) }.max() ?? 0
        precondition(rightPeak > 0.05)
        audio.reset()
        print("Stereo stream health, downmix, startup silence, dropout, recovery and reset passed")
    }

    static func checkInputResolution() {
        let first = AudioInputDevice(id: "first", deviceID: 7, name: "Headset", isBluetooth: true, isDefault: false)
        let other = AudioInputDevice(id: "other", deviceID: 8, name: "Internal", isBluetooth: false, isDefault: true)
        let devices = [first, other]
        precondition(AudioDevices.resolveInput(selectedUID: first.id, from: devices) == first)
        for uid in [nil, "", "missing"] {
            precondition(AudioDevices.resolveInput(selectedUID: uid, from: devices) == other)
            precondition(AudioDevices.resolveInput(selectedUID: uid, from: [first]) == first)
            precondition(AudioDevices.resolveInput(selectedUID: uid, from: []) == nil)
        }
        print("Saved input, default device and missing microphone fallback passed")
    }

    static func resample(_ path: String, chunkSize: AVAudioFrameCount? = 2048) throws -> [Float] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let audio = try AudioBuffer(format: file.processingFormat)
        let capacity = chunkSize ?? AVAudioFrameCount(file.length)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity)!
        while file.framePosition < file.length {
            try file.read(into: buffer)
            audio.append(buffer)
        }
        let samples = try audio.snapshot()
        let expected = Double(file.length) / file.processingFormat.sampleRate * 16000
        precondition(abs(Double(samples.count) - expected) < 256)
        audio.reset()
        precondition(audio.durationSeconds == 0 && audio.level == 0)
        return samples
    }

    static func microphoneSamples(_ path: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        precondition(file.processingFormat.sampleRate == 48000 && file.length > 30 * 48000)
        let chunked = try resample(path, chunkSize: 512)
        let continuous = try resample(path, chunkSize: nil)
        // Allow a small fixed converter delay, but no accumulated loss between callbacks.
        precondition(abs(Double(chunked.count) - Double(file.length) / 3) < 32)
        precondition(chunked == continuous)
        print("48 kHz, 512-frame chunks matched one pass:", file.length, "frames ->", chunked.count, "samples")
        return chunked
    }

    static func checkTranscript(_ text: String) {
        precondition(text.contains("GitHub") && text.contains("SwiftUI"), text)
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }
        precondition(words.contains("button") && words.contains("tests") && !words.contains("um"), text)
        let expected = "in github add a button to the swiftui settings page and run the tests"
        precondition(words.joined(separator: " ") == expected, text)
    }

    static func checkSegmentFilter() {
        let samples = [Float](repeating: 0, count: 3200) + [Float](repeating: 0.01, count: 3200)
        func reject(_ noSpeech: Float, _ confidence: Float, _ start: Int64, _ end: Int64) -> Bool {
            Decoder.shouldRejectSegment(noSpeech: noSpeech, confidence: confidence,
                                        t0: start, t1: end, samples: samples)
        }
        precondition(reject(0.84, 0.1, 0, 20))
        precondition(!reject(0.84, 0.5, 20, 40))
        precondition(!reject(0.85, 0.4, 20, 72))
        precondition(!reject(0.86, 0.8, 20, 30))
        precondition(reject(0.55, 0.05, 20, 40))
        precondition(reject(0.85, 0.39, 20, 40))
        precondition(reject(0.85, 0.9, -10, 20))
        precondition(reject(0.9, 0.9, 40, 72))
        precondition(reject(0.9, 0.9, Int64.max / 2, Int64.max))
    }

    static func main() async throws {
        try checkOfflineRender()
        try checkStreamHealth()
        checkInputResolution()
        checkSegmentFilter()
        let suite = "local.promptvoice.audio." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let vocabulary = VocabularyStore(defaults: defaults)
        let prompt = vocabulary.whisperPrompt
        let samples = try resample(CommandLine.arguments[1])
        let short = try resample(CommandLine.arguments[2])
        let echo = try resample(CommandLine.arguments[3])
        let paused = try resample(CommandLine.arguments[4])
        let multiPause = try microphoneSamples(CommandLine.arguments[5])
        let script = CommandLine.arguments[6].replacingOccurrences(of: "twenty five", with: "25")
        precondition(short.count < 24000 && echo.count < 24000)
        let decoder = Decoder()
        try await decoder.load()
        let silence = try await decoder.decode(Array(repeating: 0, count: 32000), prompt: prompt)
        var click = Array(repeating: Float.zero, count: 16000)
        for index in 315..<331 { click[index] = 0.4 }
        precondition(!Decoder.hasSustainedSpeech(click) && Decoder.speechWindowCount(click) == 2)
        let noise = try await decoder.decode(click, prompt: prompt)
        precondition(silence.isEmpty && noise.isEmpty)
        for index in 315..<395 { click[index] = 0.4 }
        let longerClick = try await decoder.decode(click, prompt: prompt)
        precondition(longerClick.isEmpty)
        var decayingClick = Array(repeating: Float.zero, count: 16000)
        for offset in 0..<330 { decayingClick[315 + offset] = 0.4 * (1 - Float(offset) / 330) }
        precondition(!Decoder.hasSustainedSpeech(decayingClick))
        let decayingText = try await decoder.decode(decayingClick, prompt: prompt)
        precondition(decayingText.isEmpty)
        var scatteredClicks = Array(repeating: Float.zero, count: 16000)
        for start in [100, 4000, 8000] {
            for offset in 0..<16 { scatteredClicks[start + offset] = 0.4 }
        }
        precondition(Decoder.speechWindowCount(scatteredClicks) == 3 && !Decoder.hasSustainedSpeech(scatteredClicks))
        let scatteredText = try await decoder.decode(scatteredClicks, prompt: prompt)
        precondition(scatteredText.isEmpty)
        precondition(!Decoder.hasSustainedSpeech(Array(repeating: 0.01, count: 3199)))
        precondition(!Decoder.hasSustainedSpeech(Array(repeating: 0.0015, count: 3200)))
        print("16 kHz resampling, buffer reset, silence and short click rejection passed")

        for term in ["GitHub", "API", "React", "Code", "Xcode", "SwiftUI"] {
            precondition(!Decoder.isPromptEcho(term, prompt: prompt))
        }
        precondition(Decoder.isPromptEcho("PromptVoice, SwiftUI.", prompt: prompt))
        precondition(Decoder.isPromptEcho("GitHub, TypeScript.", prompt: prompt))
        precondition(!Decoder.isPromptEcho("GitHub, TypeScript", prompt: "GitHub TypeScript, GitHub, TypeScript"))
        func reject(_ probability: Float, _ windows: Int, count: Int = 16000) -> Bool {
            Decoder.shouldRejectPromptEcho("GitHub, TypeScript", prompt: prompt, sampleCount: count,
                                            maxNoSpeechProb: probability, activeWindows: windows)
        }
        precondition(reject(0.65, 3) && reject(0.45, 20) && reject(0.1, 7))
        precondition(!reject(0.1, 20) && !reject(0.1, 8) && !reject(0.65, 3, count: 24000))
        let echoed = try await decoder.decode(echo, prompt: prompt)
        let spoken = try await decoder.decode(short, prompt: prompt)
        print("Short spoken terms: “\(echoed)” · Spoken term: “\(spoken)”")
        precondition(echoed.trimmingCharacters(in: .punctuationCharacters) == "GitHub, TypeScript")
        precondition(spoken.lowercased().filter(\.isLetter) == "github")

        let pipeline = TextCleanupPipeline()
        let available = LocalAICleaner.isAvailable
        if available { await pipeline.prewarm(vocabulary: vocabulary.entries, removeFillers: true) }
        // Limit the peaks so only sustained energy can open the gate.
        let gain = 0.008 / samples.map { abs($0) }.max()!
        let quiet = samples.map { min(0.003, max(-0.003, $0 * gain)) }
        print("Quiet windows", Decoder.speechWindowCount(quiet), "above", quiet.filter { abs($0) > 0.003 }.count)
        precondition(quiet.filter { abs($0) > 0.003 }.count < 16 && Decoder.hasSustainedSpeech(quiet))
        let quietRaw = try await decoder.decode(quiet, prompt: prompt)
        let quietClean = await pipeline.process(quietRaw, vocabulary: vocabulary.entries, removeFillers: true, useAI: false)
        print("Quiet speech:", quietClean)
        checkTranscript(quietClean)
        let raw = try await decoder.decode(samples, prompt: prompt)
        let pausedRaw = try await decoder.decode(paused, prompt: prompt)
        let multiPauseRaw = try await decoder.decode(multiPause, prompt: prompt)
        await decoder.unload()
        print("Whisper across 30 seconds:", multiPauseRaw)
        func words(_ text: String) -> [Substring] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }
        }
        precondition(words(multiPauseRaw) == words(script), multiPauseRaw)
        print("Whisper after 900 ms pause:", pausedRaw)
        let expected = "first check the logs second run the tests and verify the app"
        for useAI in [false, true] {
            let result = await pipeline.process(pausedRaw, vocabulary: vocabulary.entries,
                                                removeFillers: true, useAI: useAI)
            print("Paused cleanup (AI requested: \(useAI)):", result)
            precondition(result.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") == expected, result)
        }
        print("Whisper:", raw)
        let cleaned = await pipeline.process(raw, vocabulary: vocabulary.entries, removeFillers: true, useAI: false)
        print("Cleanup:", cleaned)
        checkTranscript(cleaned)
        if available {
            let edited = await pipeline.process(raw, vocabulary: vocabulary.entries, removeFillers: true, useAI: true)
            print("Local AI cleanup enabled:", edited)
            checkTranscript(edited)
        } else {
            print("Local AI cleanup skipped:", LocalAICleaner.statusLabel)
        }
    }
}
