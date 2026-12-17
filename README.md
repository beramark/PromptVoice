# PromptVoice

Dictate English text into any Mac app. Hold a shortcut to speak, watch the waveform respond, then release to paste an editable draft at the cursor. PromptVoice runs Whisper Large v3 Turbo on your Mac with whisper.cpp and Metal. It works offline after setup and needs no API key or transcription subscription.

## Quick start

Use macOS 14 or later with Xcode and a Swift 6 toolchain. The first build downloads the model and framework and verifies their SHA-256 checksums. Allow about 4 GB of free disk space for the download, build, and app.

```sh
git clone https://github.com/beramark/PromptVoice.git
cd PromptVoice
./build.sh
./test.sh
open .build/PromptVoice.app
```

The default build uses your Apple Development certificate. For a local test without a certificate, replace `./build.sh` with `SIGNING_IDENTITY=- ./build.sh`. Ad hoc signatures can invalidate macOS permissions on the next rebuild.

For regular use, move the app to your user Applications folder before granting permissions. In Finder, press **Command + Shift + G** and enter `~/Applications` to open that folder.

## Change shortcuts

Click the pencil beside **Hold to dictate** or **Toggle dictation**. Press a combination with Command, Option or Control, or use a function key (F1–F20). For hold mode you can also click **Fn**, **Right ⌘**, **Right ⌥** or **Right ⌃**. Select **Save** to apply the change immediately. The choice is remembered on this Mac.

**Default** restores the original binding and **Turn Off** disables one action. Click **Save** to confirm either choice. **Escape** cancels editing. If macOS rejects a registration, the previous shortcut stays active. Choose combinations you do not already use in other apps, since a global shortcut can take priority over their commands.

## Dictate in any app (default shortcuts)

1. Open PromptVoice. Enable Microphone for Fn dictation. Enable Accessibility for automatic paste. Without it, use Copy last transcript in the waveform menu. macOS may also ask for pasteboard access so PromptVoice can restore what you copied.
2. Use Practice to check recognition. Click Finish to see the transcript in the window.
3. Click in any text field. Hold **Fn / 🌐** by itself and speak when the floating pill appears. It shows a live waveform, elapsed time, the destination app and a release hint.
4. Release **Fn** to finish and paste. Keep the text field focused. Review the draft before sending it. Press **Escape** during recording to discard it.

Choose a microphone from **Input** in the dashboard or **Microphone** in the waveform menu. If your preferred microphone is unavailable, PromptVoice falls back to the system default and remembers your choice for when it reconnects.

After microphone access is granted, PromptVoice prepares the audio engine while idle. Audio input starts only when you dictate. Releasing the shortcut keeps the microphone open for another 120 ms to catch your final syllable. Escape stops capture immediately. Whisper transcribes once after recording ends. The pill shows **Transcribing…**, optionally **Cleaning up…**, then a brief status message.

Single modifier shortcuts such as Fn require a 100 ms hold. With Accessibility enabled, other key presses during a hold cancel Fn dictation so you can use Fn combinations. If the Globe key brings up emoji or switches input languages, select **Do Nothing** for **Press 🌐 key to** in System Settings → Keyboard. PromptVoice leaves that setting alone.

**Control + Option + Space** is still available as a hands-free toggle. Press once to start and again to finish. Use this if your external keyboard handles Fn internally and macOS does not report the key.

Works in any Mac app that accepts pasted text. Dictations finish automatically at two minutes. Closing the setup window leaves the app running. The waveform menu provides start, finish, cancel, copy, setup, and quit controls. If another program has claimed the toggle shortcut, use the menu.

## Text Cleanup

Open PromptVoice from the waveform menu to adjust **Text Cleanup**. The settings and vocabulary are saved on this Mac.

- **Remove filler words** is on by default. It removes hesitations such as “um” and “uh” and common stutters such as “the the”. Turn it off to keep those words.
- **Local AI cleanup** uses the on-device Apple Intelligence model on macOS 26 or later when available. It can fix punctuation, grammar and spoken corrections. It defaults on when supported. If the model is unavailable or an edit fails validation, you still get the transcript with your vocabulary and filler preference applied. Review the result before sending.
- **Custom vocabulary** helps Whisper recognize names and technical terms. Choose **Edit…**, enter a preferred spelling such as `SwiftUI`, or add alternate pronunciations with `FastAPI = fast a p i, fast api`. Press Return or click **Add**. Adding a term again merges its aliases. Use the trash button to remove a term. **Reset Defaults** replaces the entire list with the built-in terms.

## Privacy and limitations

- PromptVoice checks the selected modifier state for single-key holds. With Accessibility granted, it also observes key presses in other apps to cancel Fn combinations. The shortcut editor reads a key combination while its sheet is open. PromptVoice saves the chosen shortcuts and does not log keystrokes.
- PromptVoice buffers audio in memory and reuses the buffer on the next recording. It keeps one finished transcript in memory until you clear it, replace it or quit.
- For automatic insertion it checks the frontmost app and, when available, the focused accessibility element. A replacement field in the same window can receive the paste. If the app exposes neither a window nor a field at capture time, PromptVoice relies on the frontmost app and checks for a secure field when available. Keep the intended field selected. The app sends Command-V and never Return. A paste event cannot confirm the receiving app actually inserted the text.
- The transcript briefly goes through the system clipboard. Clipboard managers and Universal Clipboard may retain it. PromptVoice attempts to restore the original clipboard unless another copy happened meanwhile. If paste fails, use **Copy last transcript** from the waveform menu, then paste manually.
- Accessibility is optional for practice and manual copy. On macOS 27, the Accessibility permission for apps appears in Device Control and Data Access.

## Troubleshooting

1. Check the **Microphone** row in PromptVoice. Click **Enable** and allow microphone access if prompted.
2. Hold your shortcut and check whether its badge changes color. If it does, wait for the microphone panel. If your keyboard handles Fn internally, use the toggle shortcut instead.
3. If **Accessibility** still says **Enable** while the macOS switch is on, macOS may have an entry for an older signature. In System Settings → Privacy & Security → Device Control and Data Access (Accessibility on earlier systems), select the old PromptVoice entry and remove it with the minus button. Use the plus button to choose the installed version at `~/Applications/PromptVoice.app` and switch it on. The app checks every two seconds while either permission is missing and every 15 seconds once both are granted.
4. Wait for both rows to show **Ready**. Test in a text field and keep it focused through the paste.
5. If no speech is detected, compare **Practice** with a held shortcut using the same sentence. Check whether the waveform moves as you speak. If the transcript is visible but the field is empty, use **Copy last transcript**.

Whisper can make mistakes on names and short phrases, especially with background noise. Review important text before sending or running it.

## Development

The build uses your local Apple Development identity to keep the permission identity stable across updates. If you have multiple identities, set `SIGNING_IDENTITY` to the fingerprint of the same one each time. Ad hoc builds with `SIGNING_IDENTITY=-` are suitable for testing only and may invalidate existing grants.

Run `./test.sh` after building. Tests synthesize English speech with macOS `say` and check resampling, silence, short vocabulary terms, prompt echoes, filler removal, vocabulary persistence and AI output validation. The suite also runs the local AI pipeline when available. Integration tests exercise modifier holds, missed releases, shortcut conflicts, and clipboard restoration on a private pasteboard. They render the dashboard and recording pill to `.build/setup.png` and `.build/hud.png`. Tests use isolated preferences and do not record live microphone audio or type into other apps.

The decoder is in `Sources/Whisper.swift`. Transcript cleanup and vocabulary matching live in `Sources/TextCleanup.swift` and `Sources/Vocabulary.swift`. The audio input and 16 kHz resampler are in `Sources/Audio.swift`. The Fn gesture is in `Sources/FnHold.swift`. The shortcut recorder and global keyboard registrations are in `Sources/Shortcuts.swift`. Focus checks and paste logic are in `Sources/Integration.swift`.

PromptVoice is licensed under the [MIT License](LICENSE). [Whisper](https://github.com/openai/whisper), [whisper.cpp](https://github.com/ggml-org/whisper.cpp/releases/tag/v1.9.2) and the [converted model](https://huggingface.co/ggerganov/whisper.cpp/blob/main/ggml-large-v3-turbo.bin) are distributed under MIT licenses. See [Notices](Notices/).
