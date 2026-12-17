#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
frameworks="$PWD/.build/build-apple/whisper.xcframework/macos-arm64_x86_64"
common=(-swift-version 6 -target "$(uname -m)-apple-macos14.0" -F "$frameworks" -framework whisper
        -Xlinker -rpath -Xlinker "$frameworks" Sources/{Audio,Whisper,Vocabulary,TextCleanup}.swift)
swiftc -O "${common[@]}" Tests/AudioTest.swift -o .build/audio-test
say -o .build/sample.aiff "In Git Hub, um, add a button to the Swift U I settings page and run the tests."
say -o .build/term.aiff "GitHub"
say -r 225 -o .build/echo.aiff "GitHub, TypeScript"
say -o .build/paused.aiff "First check the logs. [[slnc 900]] Second run the tests and verify the app."
# Place the final clause across Whisper's 30-second boundary.
sentences=(
    "First, I want to check the microphone and make sure that every word is recorded."
    "Next, open the settings page and change the color of the button to blue."
    "After that, run all the tests and check the logs for any errors."
    "Please send the results to the team before the meeting tomorrow morning."
    "We also need to update the notes before we leave."
    "Remember to save a copy of the original file."
    "Finally, I want to make sure that the very last sentence at the end of a twenty five second recording actually shows up completely."
)
pauses=(600 800 700 600 800 900)
script="${sentences[0]}"
for i in "${!pauses[@]}"; do
    script+=" [[slnc ${pauses[i]}]] ${sentences[i+1]}"
done
say -o .build/multi-pause.aiff "$script"
afconvert -f WAVE -d LEI16@48000 .build/multi-pause.aiff .build/multi-pause.wav
.build/audio-test .build/sample.aiff .build/term.aiff .build/echo.aiff .build/paused.aiff \
    .build/multi-pause.wav "${sentences[*]}"
swiftc "${common[@]}" Sources/{FnHold,Shortcuts,Integration,Session,Views,Overlay}.swift Tests/IntegrationTest.swift -o .build/integration-test
.build/integration-test
