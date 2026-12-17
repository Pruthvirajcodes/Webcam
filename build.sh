#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
work=$(mktemp -d "$PWD/.build.XXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/Webcam.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$work/Webcam.iconset"
cp Info.plist "$app/Contents/"
swiftc -j 1 -swift-version 5 -target arm64-apple-macos14 -Osize -whole-module-optimization \
  main.swift Settings.swift Recorder.swift Shrinker.swift CLI.swift ScriptAligner.swift SpeechEngine.swift SpeechOverlay.swift \
  -o "$app/Contents/MacOS/Webcam"
strip -x "$app/Contents/MacOS/Webcam"
swift Icon.swift "$work/Webcam.iconset"
iconutil -c icns "$work/Webcam.iconset" -o "$app/Contents/Resources/Webcam.icns"
codesign --force --sign - --identifier local.codetorso.Webcam "$app"
codesign --verify --strict "$app"
dest="$HOME/Applications/Webcam.app"
if [[ -e "$dest" ]]; then
  [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$dest/Contents/Info.plist")" == local.codetorso.Webcam ]] || exit 1
  if pgrep -x Webcam >/dev/null; then echo "Quit Webcam before rebuilding."; exit 1; fi
fi
mkdir -p "$HOME/Applications"
ditto "$app" "$dest"
codesign --verify --strict "$dest"
du -sh "$dest"
