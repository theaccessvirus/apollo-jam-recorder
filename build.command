#!/bin/zsh
set -eu
cd "${0:A:h}"
app="Distribution/Jam Recorder.app"
mkdir -p "$app/Contents/MacOS"
swift build -c release --arch arm64 --arch x86_64
cp "$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/JamRecorder" "$app/Contents/MacOS/JamRecorder"
cp Info.plist "$app/Contents/"
codesign --force -s - "$app"
