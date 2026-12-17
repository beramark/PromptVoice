import Foundation
import whisper

enum VoiceError: LocalizedError {
    case model, inference, input
    var errorDescription: String? {
        switch self {
        case .model: "Couldn’t load Whisper. Rebuild PromptVoice."
        case .inference: "Whisper couldn’t transcribe this recording."
        case .input: "Check your microphone in Sound settings and try again."
        }
    }
}

// All access to the C context stays on the decoder actor.
private final class Model {
    let pointer: OpaquePointer
    init(path: String) throws {
        let params = whisper_context_default_params()
        guard let context = whisper_init_from_file_with_params(path, params) else { throw VoiceError.model }
        pointer = context
    }
    deinit { whisper_free(pointer) }
}

actor Decoder {
    private var model: Model?
    func unload() { model = nil }

    func load() throws {
        guard let path = Bundle.main.path(forResource: "ggml-large-v3-turbo", ofType: "bin") else {
            throw VoiceError.model
        }
        model = try Model(path: path)
    }

    private static func energy(_ samples: some Collection<Float>) -> (peak: Float, active: Int, maxRun: Int) {
        var peak: Float = 0
        var active = 0
        var run = 0
        var maxRun = 0
        var sum: Float = 0
        for (index, sample) in samples.enumerated() {
            peak = max(peak, abs(sample))
            sum += sample * sample
            if (index + 1).isMultiple(of: 320) {
                if (sum / 320).squareRoot() >= 0.0012 {
                    active += 1
                    run += 1
                    maxRun = max(maxRun, run)
                } else {
                    run = 0
                }
                sum = 0
            }
        }
        return (peak, active, maxRun)
    }

    static func speechWindowCount(_ samples: [Float]) -> Int { energy(samples).active }

    static func hasSustainedSpeech(_ samples: some Collection<Float>) -> Bool {
        guard samples.count >= 3200 else { return false }
        let speech = energy(samples)
        return speech.peak >= 0.002 && speech.maxRun >= 4
    }

    private static func tokenConfidence(_ ctx: OpaquePointer, segment i: Int32) -> Float {
        let eot = whisper_token_eot(ctx)
        var total: Float = 0
        var count = 0
        for j in 0..<whisper_full_n_tokens(ctx, i) where whisper_full_get_token_id(ctx, i, j) < eot {
            total += whisper_full_get_token_p(ctx, i, j)
            count += 1
        }
        return count > 0 ? total / Float(count) : 0
    }

    private static func hasSegmentEnergy(_ slice: ArraySlice<Float>) -> Bool {
        guard slice.count >= 320 else { return false }
        let speech = energy(slice)
        return speech.peak >= 0.002 && speech.active >= 1
    }

    static func shouldRejectSegment(noSpeech: Float, confidence: Float, t0: Int64, t1: Int64,
                                    samples: [Float]) -> Bool {
        // Whisper timestamps are in centiseconds. Ignore any overlap with the trailing padding.
        let maxCenti = Int64(samples.count / 160 + 1)
        let start = min(samples.count, Int(min(maxCenti, max(0, t0))) * 160)
        let end = min(samples.count, max(start, Int(min(maxCenti, max(0, t1))) * 160))
        let hasEnergy = hasSegmentEnergy(samples[start..<end])
        if !hasEnergy && noSpeech >= 0.6 { return true }
        if confidence < 0.15 && noSpeech >= 0.5 { return true }
        return noSpeech >= 0.85 && (confidence < 0.4 || !hasEnergy)
    }

    func decode(_ samples: [Float], prompt: String = "") throws -> String {
        try Task.checkCancellation()
        guard let ctx = model?.pointer else { throw VoiceError.model }
        // An isolated click can otherwise produce an unrelated sentence on a short clip.
        guard Self.hasSustainedSpeech(samples) else { return "" }
        // Provide 320 ms of silence after a final word that ends at key release.
        let padded = samples + repeatElement(Float.zero, count: 5120)
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.print_special = false
        params.no_context = true // Keep previous dictations out of short clips.
        // Use predicted segment boundaries to seek across pauses and 30-second windows.
        params.no_timestamps = false
        params.suppress_nst = true
        params.temperature_inc = 0.2
        params.n_threads = Int32(min(8, max(4, ProcessInfo.processInfo.activeProcessorCount / 2)))
        params.greedy.best_of = 1
        params.detect_language = false
        params.translate = false
        let result = "en".withCString { language in
            params.language = language
            return prompt.withCString { hint in
                if !prompt.isEmpty { params.initial_prompt = hint }
                return padded.withUnsafeBufferPointer { audio in
                    whisper_full(ctx, params, audio.baseAddress, Int32(audio.count))
                }
            }
        }
        guard result == 0 else { throw VoiceError.inference }
        var words = ""
        var maxNoSpeech: Float = 0
        for i in 0..<whisper_full_n_segments(ctx) {
            let probability = whisper_full_get_segment_no_speech_prob(ctx, i)
            if Self.shouldRejectSegment(noSpeech: probability, confidence: Self.tokenConfidence(ctx, segment: i),
                                        t0: whisper_full_get_segment_t0(ctx, i), t1: whisper_full_get_segment_t1(ctx, i),
                                        samples: samples) { continue }
            maxNoSpeech = max(maxNoSpeech, probability)
            words += String(cString: whisper_full_get_segment_text(ctx, i))
        }
        let decoded = words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if samples.count < 24000, Self.shouldRejectPromptEcho(decoded, prompt: prompt, sampleCount: samples.count,
            maxNoSpeechProb: maxNoSpeech, activeWindows: Self.speechWindowCount(samples)) { return "" }
        return decoded
    }

    static func shouldRejectPromptEcho(_ decoded: String, prompt: String, sampleCount: Int,
                                       maxNoSpeechProb: Float, activeWindows: Int) -> Bool {
        sampleCount < 24000 && !prompt.isEmpty && isPromptEcho(decoded, prompt: prompt)
            && (maxNoSpeechProb >= 0.45 || activeWindows < 8)
    }

    // Whisper sometimes recites a run of hints over noise. A single term is valid speech.
    static func isPromptEcho(_ decoded: String, prompt: String) -> Bool {
        let speech = normalized(decoded)
        guard !speech.isEmpty else { return true }
        let terms = prompt.split(separator: ",").map { normalized(String($0)) }.filter { !$0.isEmpty }
        guard !terms.contains(speech) else { return false }
        for start in terms.indices {
            var chunk = terms[start]
            for term in terms.dropFirst(start + 1) {
                chunk += " " + term
                if chunk == speech { return true }
                if !speech.hasPrefix(chunk) { break }
            }
        }
        return false
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber || $0.isWhitespace }
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
