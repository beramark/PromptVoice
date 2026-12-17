#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
fetch() {
    if ! test -f "$1" || ! echo "$2  $1" | shasum -a 256 -c -; then
        curl -fL --retry 3 "$3" -o "$1.part"
        echo "$2  $1.part" | shasum -a 256 -c -
        mv "$1.part" "$1"
    fi
}
fetch .build/ggml-large-v3-turbo.bin 1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69 https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin
fetch .build/whisper.zip af74fed13ea7f2d5ca2a39d9f58ec177713fafd7cab63aef4e27b79f3ceca80b https://github.com/ggml-org/whisper.cpp/releases/download/v1.9.2/whisper-v1.9.2-xcframework.zip
frameworks=.build/build-apple/whisper.xcframework/macos-arm64_x86_64
unzip -qo .build/whisper.zip 'build-apple/whisper.xcframework/macos-*/whisper.framework/*' -d .build
app=.build/PromptVoice.app
mkdir -p "$app/Contents/"{MacOS,Resources,Frameworks}
swiftc -O -swift-version 6 -target "$(uname -m)-apple-macos14.0" -F "$frameworks" -framework whisper -Xlinker -rpath -Xlinker @executable_path/../Frameworks Sources/*.swift -o "$app/Contents/MacOS/PromptVoice"
# Swift automatically weak-links the newer SDK framework for the macOS 14 target.
if otool -L "$app/Contents/MacOS/PromptVoice" | grep FoundationModels.framework | grep -v 'weak)'; then
    echo "FoundationModels must be weak-linked for macOS 14." >&2
    exit 1
fi
cp Info.plist "$app/Contents/"
rm -f "$app/Contents/Resources/ggml-"*.bin
cp -c .build/ggml-large-v3-turbo.bin "$app/Contents/Resources/"
cp Notices/* "$app/Contents/Resources/"
ditto "$frameworks/whisper.framework" "$app/Contents/Frameworks/whisper.framework"
swift Icon.swift
iconutil -c icns .build/PromptVoice.iconset -o "$app/Contents/Resources/PromptVoice.icns"
# A per-build ad hoc signature makes macOS forget Accessibility access.
# Use the same development identity across builds, including nested code.
identity="${SIGNING_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    identity="$(security find-identity -v -p codesigning | awk '/"Apple Development:/{print $2}')"
    if [[ -z "$identity" || "$identity" == *$'\n'* ]]; then
        echo 'Set SIGNING_IDENTITY to your development certificate fingerprint, or - for an ad hoc test build.' >&2
        exit 1
    fi
fi
codesign --force --sign "$identity" "$app/Contents/Frameworks/whisper.framework"
codesign --force --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
echo "Built $app"
