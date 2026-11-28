#!/bin/zsh
set -eu
cd "${0:A:h}"
app="Distribution/Jam Recorder.app"
mkdir -p "$app/Contents/MacOS"
swift build -c release --arch arm64 --arch x86_64
cp "$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/JamRecorder" "$app/Contents/MacOS/JamRecorder"
cp Info.plist "$app/Contents/"
if [[ -z "${JAM_SIGN_IDENTITY:-}" && -z "${JAM_NOTARY_PROFILE:-}" ]]; then
    codesign --force -s - "$app"
    exit 0
fi
: "${JAM_SIGN_IDENTITY:?Set the Developer ID Application identity}"
: "${JAM_NOTARY_PROFILE:?Set the notarytool Keychain profile}"
codesign --force --options runtime --timestamp --entitlements Release.entitlements --sign "$JAM_SIGN_IDENTITY" "$app"
work=$(mktemp -d)
ditto -c -k --keepParent "$app" "$work/notary.zip"
xcrun notarytool submit "$work/notary.zip" --keychain-profile "$JAM_NOTARY_PROFILE" --wait
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose "$app"
