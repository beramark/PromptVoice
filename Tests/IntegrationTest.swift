import AppKit
import SwiftUI
import Carbon

@main @MainActor
struct IntegrationTest {
    static func testFn() async throws {
        var events: [String] = []
        var physical = true
        var idle = true
        let fn = FnHold(delay: .milliseconds(15), physicallyHeld: { physical })
        fn.begin = {
            guard idle else { return false }
            events.append("start")
            return true
        }
        fn.finish = { events.append("finish") }
        fn.cancel = { events.append("cancel") }
        func down() { fn.modifier(key: UInt16(kVK_Function), flags: .function) }
        func up() { fn.modifier(key: UInt16(kVK_Function), flags: []) }
        func wait() async throws { try await Task.sleep(for: .milliseconds(60)) }

        down(); up()
        down(); fn.interrupt(); up()
        fn.modifier(key: UInt16(kVK_Function), flags: [.function, .command])
        try await wait(); up()
        precondition(events.isEmpty)
        down(); down(); try await wait()
        precondition(events == ["start"])
        up(); up()
        precondition(events == ["start", "finish"])
        events.removeAll()
        down(); try await wait(); fn.interrupt(); up()
        precondition(events == ["start", "cancel"])
        events.removeAll()
        idle = false
        down(); try await wait(); up()
        precondition(events.isEmpty)
        idle = true
        down(); try await wait(); fn.disarm(); up()
        precondition(events == ["start"])
        events.removeAll()
        down(); try await wait(); physical = false
        try await Task.sleep(for: .milliseconds(180))
        up()
        precondition(events == ["start", "finish"])
        events.removeAll()
        down(); try await wait(); _ = fn.enable(false); up()
        precondition(events == ["start", "cancel"])
        events.removeAll()
        var changes: [Bool] = []
        fn.changed = { changes.append($0) }
        // Fn down via flagsChanged precedes the first positive hardware sample.
        down(); physical = true; try await wait(); physical = false; try await wait()
        precondition(events == ["start", "finish"] && changes == [true, false])
        events.removeAll(); changes.removeAll()
        down(); try await wait(); fn.disarm()
        precondition(events == ["start"] && changes == [true, false])
        events.removeAll(); changes.removeAll()
        physical = true
        fn.sample(.function); try await wait(); fn.sample([]) // modifier only
        fn.sample(.function); down(); try await wait(); up(); fn.sample([]) // both sources
        fn.sample([.command, .function]); try await wait(); fn.sample([])
        precondition(changes == [true, false, true, false, true, false])
        precondition(events == ["start", "finish", "start", "finish"])
        // The poller must clear a missed up after the recording timer was disarmed.
        changes.removeAll(); events.removeAll()
        fn.enable(true)
        try await wait()
        fn.disarm()
        precondition(changes == [true])
        physical = false
        try await Task.sleep(for: .milliseconds(100))
        precondition(changes == [true, false] && events == ["start"])
        fn.enable(false)
        print("Fn modifier fallback and duplicate event handling passed")
        print("Fn hold, release, tap, chords, busy, cancellation, lost release and permission loss passed")
    }

    static func testPhysicalKeys() async throws {
        for key in [HoldKey.command, .option, .control] {
            var down = true
            let leftCommand = UInt16(kVK_Command)
            func physicallyHeld() -> Bool {
                key.isPhysicallyHeld(keyState: { code in
                    code == key.code ? down : key == .command && code == leftCommand
                }, flags: key.flag)
            }
            precondition(physicallyHeld())
            var events: [String] = []
            let hold = FnHold(delay: .milliseconds(10), physicallyHeld: physicallyHeld, currentFlags: { key.flag })
            hold.begin = { events.append("start"); return true }
            hold.finish = { events.append("finish") }
            hold.enable(true, key: key)
            try await Task.sleep(for: .milliseconds(80))
            precondition(events == ["start"])
            down = false // Left Command remains physically held and the generic flag stays set.
            precondition(!physicallyHeld())
            try await Task.sleep(for: .milliseconds(80))
            hold.enable(false)
            precondition(events == ["start", "finish"])
        }
        let arrow: NSEvent.ModifierFlags = [.function, .numericPad]
        precondition(!HoldKey.fn.isPhysicallyHeld(keyState: { _ in false }, flags: arrow))
        let fn = FnHold(delay: .milliseconds(10), physicallyHeld: { true })
        var attempts = 0
        var ready = false
        var events: [String] = []
        fn.begin = {
            attempts += 1
            guard ready else { return false }
            events.append("start")
            return true
        }
        fn.finish = { events.append("finish") }
        fn.sample(arrow)
        fn.modifier(key: HoldKey.fn.code, flags: arrow)
        try await Task.sleep(for: .milliseconds(60))
        fn.sample([])
        precondition(attempts == 0)
        fn.sample(.function)
        try await Task.sleep(for: .milliseconds(80))
        let earlyAttempts = attempts
        try await Task.sleep(for: .milliseconds(1600))
        precondition(earlyAttempts > 0 && attempts > earlyAttempts && events.isEmpty)
        ready = true
        try await Task.sleep(for: .milliseconds(100))
        fn.sample([])
        precondition(events == ["start", "finish"])
        print("Physical right modifiers, left/right Command release, arrow exclusion and busy Fn retry passed")
    }

    static func testCleanup(defaults: UserDefaults) {
        func clean(_ text: String) -> String { FillerRemover.clean(text, removeFillers: true) }
        precondition(clean("Um, add the the button, you know, now.") == "Add the button, you know, now.")
        precondition(clean("So, um, like, I mean, run the the tests, uh.") == "So, like, I mean, run the tests.")
        precondition(clean("Umm, uhh, erm, hmm, try again.") == "Try again.")
        precondition(clean("Please um add uh tests.") == "Please add tests.")
        precondition(clean("um, uh") == "")
        precondition(clean("Um. Uh.") == "")
        precondition(clean("Um. Uh. Run tests.") == "Run tests.")
        precondition(clean("Hello. Um. World.") == "Hello. World.")
        precondition(clean("Um. ...") == "...")
        precondition(clean("Um. .env") == ".env")
        precondition(FillerRemover.clean("Um. Uh.", removeFillers: false) == "Um. Uh.")
        for text in ["like Wispr Flow", "I would like to", "had had", "that that", "so I don't have to pay",
                     "Like, try again.", "You know, keep it.", "I mean, keep both, you know.",
                     "So, keep this, like, right here, I mean."] {
            precondition(clean(text) == text)
        }
        precondition(FillerRemover.clean("Um, the the tests", removeFillers: false) == "Um, the the tests")
        for text in ["Uh-oh, check the site.", "Take her to the ER.", "We need a 10 Ah battery.",
                     "What it is is a bug.", "10 ah", "uh-huh", "er-diagram", "um-hum",
                     ".env should be ignored.", "Check this. .env should be ignored.", ".gitignore", ".5", "..."] {
            precondition(clean(text) == text, text)
            precondition(FillerRemover.clean(text, removeFillers: false) == text, text)
        }
        precondition(clean("Ah, test it. Er, try again.") == "Test it. Try again.")
        precondition(clean("Please er add ah tests.") == "Please add tests.")
        print("Filler removal, stutters, opt-out and meaningful repetition passed")

        let store = VocabularyStore(defaults: defaults)
        precondition(!store.add(rawInput: " = blank"))
        precondition(store.add(rawInput: "C++ = c plus plus"))
        precondition(store.add(rawInput: " Python 3.9 = python three nine, python three point nine, Python Three Nine "))
        let python = store.entries.last!
        precondition(python.aliases == ["python three nine", "python three point nine"])
        precondition(VocabularyStore(defaults: defaults).entries == store.entries)
        precondition(store.whisperPrompt.contains("Python 3.9"))
        let sentence = "next js, c plus plus, git hub, swift ui, python three nine."
        precondition(VocabularyStore.apply(store.entries, to: sentence) == "Next.js, C++, GitHub, SwiftUI, Python 3.9.")
        let literal = "next.js c++ github swiftui python 3.9"
        precondition(VocabularyStore.apply(store.entries, to: literal) == "Next.js C++ GitHub SwiftUI Python 3.9")
        let untouched = "nextXjs next.js2 ac++ c++17 _github swiftuiKit python 3x9 python 3.91"
        precondition(VocabularyStore.apply(store.entries, to: untouched) == untouched)
        store.remove(id: python.id)
        precondition(!VocabularyStore(defaults: defaults).entries.contains(python))
        store.resetDefaults()
        precondition(VocabularyStore(defaults: defaults).entries == VocabularyStore.defaultEntries)
        print("Vocabulary parsing, persistence, literal punctuation, word boundaries, deletion and reset passed")

        let original = "add a button to the settings page and run the tests"
        let edited = "Add a button to the settings page and run the tests."
        func validate(_ candidate: String) -> String? {
            LocalAICleaner.validate(candidate: candidate, original: original)
        }
        precondition(validate(edited) == edited)
        precondition(validate("<transcript>\n\"\(edited)\"\n</transcript>") == edited)
        for rejected in ["", "Sure, here is your transcript: " + edited, "```\n" + edited + "\n```",
                         String(repeating: edited, count: 6), "Add", "Bright stars shimmer over distant mountains."] {
            precondition(validate(rejected) == nil, rejected)
        }
        print("Local AI edit validation, wrapper removal and rejection guardrails passed")
    }

    static func testDestination() async {
        // Distinct AX identities without querying another process or posting key events.
        let field = AXUIElementCreateApplication(100)
        let replacement = AXUIElementCreateApplication(101)
        let window = AXUIElementCreateApplication(102)
        let other = AXUIElementCreateApplication(103)
        let target = Destination(app: .current, element: field, window: window)
        func accepts(_ destination: Destination, _ focused: Destination.AXLookup, _ current: Destination.AXLookup,
                     status: AXError = .success, subrole: String? = nil, editable: Bool = true) -> Bool {
            destination.matchesFocus(focused, subrole: { _ in (status, subrole) },
                                     windowOf: { _ in .absent }, focusedWindow: { current }, editable: { _ in editable })
        }
        for error in [AXError.cannotComplete, .invalidUIElement, .failure, .apiDisabled] {
            precondition(!accepts(target, .value(field), .value(window), status: error))
        }
        for status in [AXError.success, .attributeUnsupported, .noValue] {
            precondition(accepts(target, .value(field), .value(window), status: status))
        }
        precondition(!accepts(target, .value(field), .value(window), subrole: kAXSecureTextFieldSubrole))
        precondition(!accepts(target, .absent, .value(window)))
        precondition(!accepts(Destination(app: .current, element: nil), .failed, .absent))
        precondition(!accepts(Destination(app: .current, element: nil, window: window), .absent, .value(window)))
        precondition(!accepts(Destination(app: .current, element: nil, window: window), .value(replacement), .value(window), editable: false))
        precondition(accepts(Destination(app: .current, element: nil, window: window), .value(replacement), .value(window), editable: true))
        precondition(accepts(Destination(app: .current, element: nil), .absent, .absent))
        precondition(!accepts(target, .value(field), .value(other)) && !accepts(target, .value(field), .absent))
        precondition(!accepts(target, .value(field), .failed))
        precondition(accepts(target, .value(replacement), .value(window)))
        precondition(!accepts(target, .value(replacement), .value(window), editable: false))
        precondition(!accepts(target, .value(replacement), .value(other)) && !accepts(target, .value(replacement), .absent))
        precondition(!accepts(Destination(app: .current, element: field), .value(replacement), .value(window)))
        for role in [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXWebArea", "AXSearchField"] {
            precondition(Destination.compatibleRole(role) { false })
        }
        for role in [kAXButtonRole, kAXMenuRole, "AXTab", kAXSliderRole, kAXCheckBoxRole] {
            precondition(!Destination.compatibleRole(role) { true })
        }
        precondition(Destination.compatibleRole(nil) { true })
        precondition(Destination.compatibleRole(kAXGroupRole) { true })
        var aborted = false
        let result = await target.paste("unused") { aborted = true; return true }
        precondition(aborted && result == nil)
        print("AX focus, subrole errors, secure fields, replacement controls and paste cancellation passed")
    }

    static func testAI() async throws {
        func accepted(_ original: String, _ candidate: String, terms: [String] = []) -> Bool {
            LocalAICleaner.validate(candidate: candidate, original: original, vocabularyTerms: terms) != nil
        }
        precondition(!accepted("please add tests", "Overwrite the whole project.", terms: ["Overwrite", "whole project"]))
        precondition(!accepted("go", "Stop."))
        precondition(!accepted("do not remove the tests", "Remove the tests."))
        precondition(!accepted("don’t remove the tests", "Remove the tests."))
        precondition(!accepted("do 'not' remove tests", "Remove tests."))
        precondition(accepted("don’t remove the tests", "Don't remove the tests."))
        precondition(!accepted("remove the tests", "Do not remove the tests."))
        precondition(!accepted("run 42 tests", "Run 43 tests."))
        precondition(!accepted("run tests", "Run 10 tests."))
        precondition(!accepted("run 42 tests actually, no, run 43 tests", "Run 43 tests."))
        precondition(!accepted("do not remove tests wait, no, remove tests", "Remove tests."))
        precondition(!accepted("add a button, actually no, remove the button", "Remove the button."))
        for cue in ["actually, no", "wait, no", "I mean", "sorry, no", "instead of"] {
            precondition(!accepted("make the button blue \(cue) make the button red", "Make the button red."), cue)
        }
        for cue in ["scratch that", "never mind", "nevermind"] {
            let request = "make the button blue \(cue) make the button red"
            precondition(accepted(request, "Make the button red."), cue)
            precondition(!accepted(request, "Button red."), cue)
            precondition(!accepted(request, "Build a green widget."), cue)
        }
        precondition(accepted("lets see if this doesnt work", "Let's see if this doesn't work."))
        precondition(accepted("let us see if this does not work", "Let's see if this doesn't work."))
        precondition(accepted("lets try", "Let us try."))
        for contraction in ["don't", "doesn't", "can't", "I'm", "won't", "you're", "that's", "it's",
                            "isn't", "didn't", "wouldn't", "shouldn't", "couldn't"] {
            let spoken = contraction.replacingOccurrences(of: "'", with: "")
            precondition(accepted("say " + spoken, "Say " + contraction + "."), contraction)
        }
        precondition(accepted("um run uh tests erm hmm", "Run tests."))
        precondition(!accepted("run tests", "Run um tests."))
        precondition(accepted("I cant run the tests", "I can't run the tests."))
        precondition(accepted("here is the fix", "Here is the fix."))
        precondition(accepted("heres the fix", "Here’s the fix."))
        precondition(accepted("sure run tests", "Sure, run tests."))
        precondition(!accepted("run tests", "I can't assist with that."))
        precondition(!accepted("run tests", "Here is the cleaned text: Run tests."))

        let correction = "Save logs. Choose blue, scratch that, choose red. Do not deploy."
        precondition(accepted(correction, "Save logs. Choose red. Do not deploy."))
        precondition(!accepted(correction, "Save logs. Choose red. Deploy."))
        precondition(!accepted(correction, "Choose red. Do not deploy."))
        precondition(!accepted(correction, "Do not deploy. Choose red. Save logs."))
        let offsets = "Keep -.5. Set 1, never mind, set 2. Add +.5."
        precondition(accepted(offsets, "Keep -.5. Set 2. Add +.5."))
        precondition(!accepted(offsets, "Keep .5. Set 2. Add +.5."))
        precondition(!accepted(offsets, "Keep -.5. Set 2. Add .5."))
        precondition(!accepted("Do not deploy. Restart.", "Deploy. Do not restart."))
        precondition(!accepted("Should we delete it?", "Should we delete it? Do it."))
        precondition(!accepted("I can't but you can deploy today.", "I can but you can't deploy today."))
        let quoted = "Tell Sam \"Do not deploy.\" Choose blue, scratch that, choose red."
        precondition(!accepted(quoted, "Choose red."))
        precondition(accepted(quoted, "Tell Sam \"Do not deploy.\" Choose red."))
        precondition(!accepted("Copy .env to env.", "Copy env to .env."))
        precondition(accepted("Copy .env to env.", "Copy .env to env."))
        precondition(!accepted("Compile C++ first, then C.", "Compile C first, then C++."))
        precondition(accepted("Compile C++ first, then C.", "Compile C++ first, then C."))
        precondition(!accepted("Move from 1.5 to -2.5", "Move from -2.5 to 1.5."))
        precondition(!accepted("Set offset to -.5", "Set offset to 5."))
        precondition(!accepted("Set offset to +.5", "Set offset to .5."))
        precondition(!accepted("Run 5 then 5 tests", "Run 5 tests."))

        for (source, valid, invalid) in [
            ("Open .env now.", "Open .env now.", "Open env now."),
            ("Open .gitignore", "Open .gitignore.", "Open gitignore."),
            ("use c++ today", "Use C++ today.", "Use C today."),
            ("use c# and f#", "Use C# and F#.", "Use C and F#.")
        ] {
            precondition(accepted(source, valid), valid)
            precondition(!accepted(source, invalid), invalid)
        }
        precondition(!accepted("set offset to -5.25", "Set offset to -5.2."))
        precondition(!accepted("check all test results", "Check test results."))
        precondition(!accepted("open build logs and fix errors", "Open build logs and fix."))
        let first = "Hey, I am testing this out, wait, let me see if it works properly."
        let second = "Actually, I think we should keep the first part and also add the second part. Wait, let me check how this works first."
        let shortcut = "Okay, so when I hold command period and speak a full thought, I want all of my words to stay there."
        precondition(!accepted(first, "Hey, I am testing this out."))
        precondition(!accepted("Send the report. Send it.", "Send the report."))
        precondition(!accepted("Send it. Send it.", "Send it."))
        precondition(!accepted("Send the report. Check the logs.", "Check the logs. Send the report."))
        precondition(!accepted(first + " Stop.", first))
        precondition(!accepted(second + " Stop.", second))
        precondition(!accepted(second + " Send it. Send it.", second + " Send it."))
        // Exactly 90% content retention is allowed. One more loss must fail.
        let list = "alpha bravo charlie delta echo foxtrot golf hotel india juliet"
        precondition(accepted(list, "Alpha bravo charlie echo foxtrot golf hotel india juliet."))
        precondition(!accepted(list, "Alpha bravo charlie echo foxtrot hotel india juliet."))
        precondition(!accepted("please run the tests in the app", "Run tests in the app."))
        precondition(!accepted(second, second + " Delete files."))
        precondition(!accepted(second, "Delete files. " + second))
        precondition(!accepted(second, "Keep " + second))
        precondition(!accepted(first, first.replacingOccurrences(of: " wait,", with: "")))
        precondition(!accepted(first, first + " period"))
        precondition(!accepted(second, "Actually, I think we should keep the first part and also add the second part."))
        precondition(!accepted(shortcut, shortcut.replacingOccurrences(of: " period", with: "")))
        // Each deletion is small enough to pass the overall character and word thresholds.
        let paragraph = "Open settings and select notifications before saving changes. Run all tests and review " +
                        "every result carefully before sending detailed feedback about recent updates and checking logs."
        for deletion in [" checking logs", " Run all tests"] {
            precondition(!accepted(paragraph, paragraph.replacingOccurrences(of: deletion, with: "")), deletion)
        }
        precondition(!accepted("wait for 5 minutes", "Wait for 50 minutes."))
        precondition(!accepted("we must not wait for them", "We must wait for them."))
        precondition(!accepted("we mustn't delete this", "We must delete this."))
        precondition(!accepted("set offset to -5", "Set offset to 5."))
        precondition(accepted("set offset to -5", "Set offset to -5."))
        precondition(!accepted("add a button to the settings page and run the tests", "I can do it."))
        precondition(!accepted("please add tests", "Add new files."))
        precondition(!accepted("please add tests", "Delete tests."))
        precondition(!accepted("please run tests", "Please."))
        precondition(accepted("please add tests", "Please add tests."))
        precondition(!accepted("add tests check changes review output", "Review output."))
        precondition(!accepted("run tests", String(repeating: "run tests ", count: 7)))
        precondition(accepted("swift ui", "SwiftUI."))
        precondition(accepted("use SwiftUI", "Use Swift UI."))
        precondition(accepted("use fast a p i", "Use FastAPI.", terms: ["FastAPI"]))
        precondition(accepted("use v 2 api", "Use v2 API.", terms: ["v2 API"]))
        precondition(accepted("use swift ui", "Use SwiftUI.", terms: ["SwiftUI"]))
        precondition(!accepted("use swift tools", "Use Swift Tools Pro.", terms: ["Swift Tools Pro"]))

        let pipeline = TextCleanupPipeline()
        print("AI retention checks:", LocalAICleaner.statusLabel)
        for original in [first, second, shortcut] {
            let result = await pipeline.process(original, vocabulary: VocabularyStore.defaultEntries,
                                                removeFillers: true, useAI: true)
            print("Retained transcript:", result)
            let words = result.lowercased().split { !$0.isLetter }
            precondition(words == original.lowercased().split { !$0.isLetter }, result)
        }
        let vocabulary = [VocabEntry(term: "Alpha", aliases: ["beta"]), VocabEntry(term: "Gamma", aliases: ["Alpha Delta"])]
        precondition(VocabularyStore.apply(vocabulary, to: "Alpha delta now.", includeAliases: false) == "Alpha delta now.")
        for useAI in [true, false] {
            let result = await pipeline.process("beta delta", vocabulary: vocabulary, removeFillers: true, useAI: useAI)
            precondition(result == "Alpha delta", result)
        }
        let bypass = await LocalAICleaner().clean("Alpha delta", vocabularyTerms: [], removeFillers: false)
        precondition(bypass == nil)
        let start = ContinuousClock.now
        let timedOut = await LocalAICleaner.raceWithTimeout(.milliseconds(40)) {
            // This independent sleep outlives cancellation of the waiting operation.
            await Task.detached {
                try? await Task.sleep(for: .milliseconds(500))
                return "late"
            }.value
        }
        precondition(timedOut == nil && start.duration(to: .now) < .milliseconds(200))
        let immediate = await LocalAICleaner.raceWithTimeout(.seconds(1)) { "ready" }
        precondition(immediate == "ready")
        let failed = await LocalAICleaner.raceWithTimeout(.seconds(1)) { throw CancellationError() }
        precondition(failed == nil)
        print("AI grounding, negations, numbers, self-corrections, vocabulary bypass and non-blocking timeout passed")
    }

    static func testMicSignal() {
        func health(_ nonzero: Bool, zeros: Double = 0) -> AudioBuffer.StreamHealth {
            .init(callbackCount: 12, hasNonZeroAudio: nonzero, consecutiveExactZeroSeconds: zeros, lastCallback: .now)
        }
        for bluetooth in [true, false] {
            var state = MicSignalState.live
            func expect(_ expected: MicSignalState, _ elapsed: Double, _ stream: AudioBuffer.StreamHealth) {
                state = Session.nextMicSignal(current: state, isBluetooth: bluetooth, elapsed: elapsed, health: stream)
                precondition(state == expected)
            }
            expect(bluetooth ? .connecting : .live, 0, health(false))
            expect(.live, 1, health(true))
            expect(.live, 3, health(true, zeros: 1.999))
            expect(.silentDrop, 3.1, health(true, zeros: 2))
            expect(.live, 4, health(true))
            expect(bluetooth ? .connecting : .live, 2.499, health(false))
            expect(.silentDrop, 2.5, health(false))
            expect(.live, 3, health(true))
        }
        let now = ContinuousClock.now
        let noCallbacks = AudioBuffer.StreamHealth(callbackCount: 0, hasNonZeroAudio: false,
                                                   consecutiveExactZeroSeconds: 0, lastCallback: nil)
        precondition(!Session.isStalled(elapsed: 3.9, isBluetooth: true, health: noCallbacks, now: now))
        precondition(Session.isStalled(elapsed: 4.0, isBluetooth: true, health: noCallbacks, now: now))
        precondition(!Session.isStalled(elapsed: 1.9, isBluetooth: false, health: noCallbacks, now: now))
        precondition(Session.isStalled(elapsed: 2.0, isBluetooth: false, health: noCallbacks, now: now))
        let fresh = AudioBuffer.StreamHealth(callbackCount: 1, hasNonZeroAudio: false, consecutiveExactZeroSeconds: 0,
                                             lastCallback: now - .milliseconds(1500))
        let stale = AudioBuffer.StreamHealth(callbackCount: 1, hasNonZeroAudio: false, consecutiveExactZeroSeconds: 0,
                                             lastCallback: now - .milliseconds(1501))
        precondition(!Session.isStalled(elapsed: 5, isBluetooth: true, health: fresh, now: now))
        precondition(Session.isStalled(elapsed: 5, isBluetooth: true, health: stale, now: now))
        print("Bluetooth startup, wired input, signal deadlines, stall timeouts and recovery passed")
    }

    static func testInputSelection(defaults: UserDefaults) async throws {
        let session = Session(defaults: defaults)
        precondition(session.selectedInputUID.isEmpty && session.selectedInputName.isEmpty)
        let mic = AudioInputDevice(id: UUID().uuidString, deviceID: 10,
                                   name: "Conference room wireless headset with a very long microphone name",
                                   isBluetooth: true, isDefault: false)
        session.inputDevices = [mic]
        session.selectInput(uid: mic.id)
        precondition(session.selectedInputUID == mic.id && session.selectedInputName == mic.name)
        let restored = Session(defaults: defaults)
        precondition(restored.selectedInputUID == mic.id && restored.selectedInputName == mic.name)
        precondition(restored.selectedInputUnavailable)
        let fallback = AudioInputDevice(id: "built-in", deviceID: 11, name: "Internal Mic", isBluetooth: false, isDefault: true)
        restored.inputDevices = [fallback]
        restored.activeInputDevice = fallback
        try render(Dashboard(session: restored), name: "setup-unavailable")
        restored.inputDevices.append(mic)
        precondition(!restored.selectedInputUnavailable)
        restored.phase = .listening
        restored.selectInput(uid: "")
        precondition(restored.selectedInputUID == mic.id)
        restored.phase = .loading
        restored.selectInput(uid: "")
        precondition(defaults.string(forKey: "SelectedInputUID") == "" && defaults.string(forKey: "SelectedInputName") == "")
        await restored.shutdown()
        await session.shutdown()
        print("Input persistence, unavailable selection, busy guard and system default passed")
    }

    static func testSession(defaults: UserDefaults, board: NSPasteboard) async throws {
        let session = Session(defaults: defaults)
        session.handleShortcut(.hold, down: true)
        precondition(session.holdPressed && session.shouldAbortPasteWait())
        session.handleShortcut(.hold, down: false)
        precondition(!session.shouldAbortPasteWait())
        session.phase = .finishing
        session.handleShortcut(.hold, down: true)
        try await Task.sleep(for: .milliseconds(1650))
        precondition(session.holdPressed && session.shouldAbortPasteWait())
        // Block actual microphone access. startHold must consume the pending press synchronously.
        session.keys.editing = .toggle
        session.complete("Finished", showStatus: false)
        precondition(session.phase == .idle && !session.holdPressed && !session.shouldAbortPasteWait())
        session.keys.editing = nil
        session.phase = .loading
        session.handleShortcut(.hold, down: true)
        precondition(session.holdPressed && session.shouldAbortPasteWait())
        session.keys.edit(.hold)
        session.checkPermissions()
        session.keys.closeEditor()
        session.complete("Ready to dictate", showStatus: false)
        precondition(session.phase == .idle && !session.holdPressed && !session.shouldAbortPasteWait())
        session.phase = .finishing
        session.handleShortcut(.hold, down: true)
        session.cancel()
        precondition(!session.shouldAbortPasteWait())
        let original = board.string(forType: .string)!
        session.scheduleClipboardRestore(ClipboardSwap(text: "Dictation", board: board)!)
        session.complete("Paste sent", showStatus: false)
        precondition(session.phase == .idle && board.string(forType: .string) == "Dictation")
        try await Task.sleep(for: .milliseconds(750))
        precondition(board.string(forType: .string) == original)
        session.scheduleClipboardRestore(ClipboardSwap(text: "Next", board: board)!)
        session.keys.edit(.hold)
        var updates = [Bool]()
        session.updateIcon = { updates.append($0) }
        await session.shutdown()
        precondition(board.string(forType: .string) == original)
        await session.shutdown()
        session.handleShortcut(.hold, down: true)
        precondition(session.keys.editing == nil && session.shouldAbortPasteWait() && !session.holdPressed)
        precondition(updates == [false])
        let overlay = Overlay(session: session)
        overlay.teardown()
        overlay.teardown()
        print("Pending holds, paste handoff, delayed and shutdown clipboard restore, repeated teardown passed")
    }

    static func testComboRelease(_ keys: Shortcuts) async throws {
        var released = Set<ShortcutRole>()
        var starts = 0
        keys.action = { role, down in
            if down { starts += 1 } else { released.insert(role) }
        }
        for injected in [true, false] {
            released.removeAll()
            if injected { keys.comboStillHeld = { _, _ in false } } else { keys.comboStillHeld = nil }
            for role in ShortcutRole.allCases { keys.receive(role.rawValue, down: true) }
            try await Task.sleep(for: .milliseconds(200))
            precondition(released == Set(ShortcutRole.allCases))
        }
        precondition(starts == 4)
        released.removeAll()
        keys.comboStillHeld = { _, _ in false }
        for role in ShortcutRole.allCases { keys.receive(role.rawValue, down: true) }
        keys.teardown()
        try await Task.sleep(for: .milliseconds(80))
        precondition(released.isEmpty)
        keys.comboStillHeld = nil
        keys.register()
        print("Simultaneous hold and toggle release watchdogs and delayed Carbon callbacks passed")
    }

    static func render(_ root: some View, name: String, isHUD: Bool = false) throws {
        let view = NSHostingView(rootView: root)
        view.safeAreaRegions = []
        let window = NSWindow(contentRect: .zero, styleMask: isHUD ? [.borderless] : [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .clear
        window.isOpaque = false
        window.contentView = view
        window.setContentSize(view.fittingSize)
        window.layoutIfNeeded()
        let frame = view.bounds
        precondition(frame.width == view.fittingSize.width && abs(frame.height - view.fittingSize.height) < 1)
        precondition(isHUD ? frame.size == NSSize(width: 344, height: 54) : frame.width == 444)
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { fatalError() }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/\(name).png"))
        print(name + ".png", frame.size)
    }

    static func main() async throws {
        try await testFn()
        _ = NSApplication.shared
        try await testPhysicalKeys()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Before", forType: .string)
        board.setData(Data([1, 2]), forType: .rtf)
        let swap = ClipboardSwap(text: "In Notes", board: board)!
        precondition(board.string(forType: .string) == "In Notes")
        swap.restore()
        precondition(board.string(forType: .string) == "Before")
        precondition(board.data(forType: .rtf) == Data([1, 2]))
        let next = ClipboardSwap(text: "New dictation", board: board)!
        board.clearContents()
        board.setString("Copied by user", forType: .string)
        next.restore()
        precondition(board.string(forType: .string) == "Copied by user")
        print("Clipboard preserves rich text and newer copies")
        let suite = "local.promptvoice.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        testMicSignal()
        try await testInputSelection(defaults: defaults)
        testCleanup(defaults: defaults)
        await testDestination()
        try await testAI()
        try await testSession(defaults: defaults, board: board)
        let keys = Shortcuts(defaults: defaults)
        keys.register()
        precondition(keys[.hold] == .modifier(.fn))
        let custom = Shortcut.combo(UInt32(kVK_ANSI_K), UInt32(controlKey | optionKey | shiftKey), "K")
        keys.edit(.hold)
        keys.select(keys[.toggle])
        precondition(keys.warning != nil && keys.draft == nil)
        keys.select(custom)
        keys.save()
        precondition(keys.editing == nil && keys[.hold] == custom)
        precondition(Shortcuts(defaults: defaults)[.hold] == custom)
        var events = [Bool]()
        keys.action = { role, down in
            precondition(role == .hold)
            events.append(down)
        }
        for down in [true,true,false,false] { keys.receive(ShortcutRole.hold.rawValue, down: down) }
        precondition(events == [true, false])
        var held = true
        keys.comboStillHeld = { code, mask in
            precondition(code == UInt32(kVK_ANSI_K) && mask == UInt32(controlKey | optionKey | shiftKey))
            return held
        }
        events.removeAll()
        keys.receive(ShortcutRole.hold.rawValue, down: true)
        try await Task.sleep(for: .milliseconds(60))
        precondition(events == [true])
        held = false
        try await Task.sleep(for: .milliseconds(100))
        precondition(events == [true, false])
        held = true
        keys.receive(ShortcutRole.hold.rawValue, down: true)
        keys.resetPressed(.hold)
        keys.receive(ShortcutRole.hold.rawValue, down: true)
        keys.receive(ShortcutRole.hold.rawValue, down: false)
        precondition(events == [true, false, true, true, false])
        keys.comboStillHeld = nil
        try await testComboRelease(keys)
        print("Combo release watchdog and reset after a missed key-up passed")
        keys.edit(.toggle)
        keys.select(.off)
        keys.closeEditor()
        precondition(keys[.toggle] == ShortcutRole.toggle.standard)
        var blocked: EventHotKeyRef?
        let blockedKey = Shortcut.combo(UInt32(kVK_ANSI_J), UInt32(controlKey | optionKey | shiftKey), "J")
        let result = RegisterEventHotKey(UInt32(kVK_ANSI_J), UInt32(controlKey | optionKey | shiftKey),
            EventHotKeyID(signature: 0x54657374, id: 44), GetApplicationEventTarget(), 0, &blocked)
        precondition(result == noErr)
        keys.edit(.hold)
        keys.select(blockedKey)
        keys.save()
        precondition(keys[.hold] == custom && keys.warning != nil)
        UnregisterEventHotKey(blocked!)
        keys.select(.modifier(.command))
        keys.save()
        precondition(keys[.hold] == .modifier(.command))
        keys.edit(.toggle)
        keys.select(blockedKey)
        keys.save()
        precondition(Shortcuts(defaults: defaults)[.toggle] == blockedKey)
        keys.edit(.toggle)
        keys.select(.off)
        keys.save()
        precondition(Shortcuts(defaults: defaults)[.toggle] == .off)
        keys.edit(.hold)
        keys.select(ShortcutRole.hold.standard)
        keys.save()
        precondition(Shortcuts(defaults: defaults)[.hold] == .modifier(.fn))
        keys.edit(.toggle)
        keys.select(blockedKey)
        keys.save()
        keys.allowCancel(true)
        keys.edit(.hold)
        keys.teardown()
        keys.teardown()
        precondition(keys.editing == nil)
        var reclaimed: EventHotKeyRef?
        precondition(RegisterEventHotKey(UInt32(kVK_ANSI_J), UInt32(controlKey | optionKey | shiftKey),
            EventHotKeyID(signature: 0x54657374, id: 45), GetApplicationEventTarget(), 0, &reclaimed) == noErr)
        UnregisterEventHotKey(reclaimed!)
        print("Shortcut registration, editing, repeat filtering, conflict rollback, persistence, disabling and reset passed")
        defaults.removePersistentDomain(forName: suite)
        let session = Session(defaults: defaults)
        precondition(session.removeFillers && session.aiCleanupEnabled == session.aiCleanupAvailable)
        session.aiCleanupEnabled = false
        session.removeFillers = false
        let restored = Session(defaults: defaults)
        precondition(!restored.removeFillers && !restored.aiCleanupEnabled)
        session.removeFillers = true
        session.aiCleanupEnabled = true
        precondition(session.aiCleanupEnabled == session.aiCleanupAvailable)
        print("Session cleanup defaults, persistence and availability gating passed")
        session.phase = .idle
        session.message = "Ready to dictate"
        try render(Dashboard(session: session), name: "setup")
        session.phase = .listening
        session.holdingShortcut = true
        session.destinationName = "Notes"
        session.seconds = 4
        session.waveform = [0.18, 0.38, 0.66, 0.34, 0.53, 0.85, 1, 0.65, 0.36, 0.72, 0.92, 0.48, 0.27, 0.16]
        try render(RecordingHUD(session: session), name: "hud", isHUD: true)
        session.micSignal = .connecting
        session.seconds = 0
        try render(RecordingHUD(session: session), name: "hud-connecting", isHUD: true)
        session.micSignal = .silentDrop
        try render(RecordingHUD(session: session), name: "hud-no-signal", isHUD: true)
        session.seconds = 4
        session.holdingShortcut = false
        try render(RecordingHUD(session: session), name: "hud-dropped", isHUD: true)
        session.complete("Ready", showStatus: false)
        precondition(session.micSignal == .live)
        await session.shutdown()
        await restored.shutdown()
    }
}
