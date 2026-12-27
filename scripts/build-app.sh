#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
root="$(pwd -P)"
app="$root/build/Agent Watch.app"
contents="$app/Contents"
icons="$root/.build/AgentWatch.iconset"

swift build -c release --product AgentWatch -j 4
bin="$(swift build -c release --show-bin-path)"
mkdir -p "$contents/MacOS" "$contents/Resources" "$icons"
swift scripts/MakeIcon.swift "$icons"
iconutil --convert icns --output "$contents/Resources/AgentWatch.icns" "$icons"
plutil -lint Resources/Info.plist
cp Resources/Info.plist "$contents/Info.plist"
cp LICENSE "$contents/Resources/LICENSE"
# Release builds can still carry absolute source paths in the debug map.
# Strip the bundle copy before signing, leaving SwiftPM's binary untouched.
xcrun strip -S -no_code_signature_warning -o "$contents/MacOS/AgentWatch.new" "$bin/AgentWatch"
mv -f "$contents/MacOS/AgentWatch.new" "$contents/MacOS/AgentWatch"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"
printf '\nReady: %s\n' "$app"
