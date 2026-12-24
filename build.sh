#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"

SHERPA_VER="2.0.4"
SHERPA_TAR="sherpa-onnx-v${SHERPA_VER}-osx-arm64-shared-no-tts-lib.tar.bz2"
SHERPA_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/v${SHERPA_VER}/${SHERPA_TAR}"
SHERPA_SHA="2862e2cbd00c5a94e1a939b48f56b9d15f3a7361535e63deb92937d1928539b5"
SHERPA_LIB="$PWD/.cache/sherpa-onnx-v${SHERPA_VER}/lib"

ensure_sherpa_libs() {
  if [[ -f "$SHERPA_LIB/libsherpa-onnx-c-api.dylib" && -f "$SHERPA_LIB/libonnxruntime.dylib" ]]; then
    return 0
  fi
  mkdir -p "$SHERPA_LIB"
  local tmp=$(mktemp -d "$PWD/.cache/.dl.XXXXXX")
  trap "rm -rf '$tmp'" EXIT
  echo "Downloading sherpa-onnx v${SHERPA_VER} arm64 libraries..."
  curl -fL --retry 3 -o "$tmp/$SHERPA_TAR" "$SHERPA_URL"
  local got=$(shasum -a 256 "$tmp/$SHERPA_TAR" | awk '{print $1}')
  if [[ "$got" != "$SHERPA_SHA" ]]; then
    echo "SHA-256 mismatch for $SHERPA_TAR: expected $SHERPA_SHA, got $got" >&2
    exit 1
  fi
  tar -xjf "$tmp/$SHERPA_TAR" -C "$tmp"
  local src="$tmp/sherpa-onnx-v${SHERPA_VER}-osx-arm64-shared-no-tts-lib/lib"
  cp "$src/libsherpa-onnx-c-api.dylib" "$SHERPA_LIB/"
  cp "$src/libonnxruntime.dylib" "$SHERPA_LIB/"
}

ZIP_OUT=""
if [[ ${1:-} == --zip && -n ${2:-} ]]; then
  ZIP_OUT="$2"
fi

ensure_sherpa_libs

work=$(mktemp -d "$PWD/.build.XXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/Webcam.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks" "$work/Webcam.iconset"
cp Info.plist "$app/Contents/"

swiftc -j 1 -swift-version 5 -target arm64-apple-macos14 -Osize -whole-module-optimization \
  -import-objc-header third_party/sherpa-onnx/c-api.h \
  -L "$SHERPA_LIB" -lsherpa-onnx-c-api \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist \
  main.swift Settings.swift Recorder.swift Shrinker.swift CLI.swift \
  ScriptAligner.swift AudioConditioner.swift SherpaBackend.swift SpeechEngine.swift SpeechOverlay.swift PrompterPanel.swift \
  -o "$app/Contents/MacOS/Webcam"
strip -x "$app/Contents/MacOS/Webcam"

cp "$SHERPA_LIB/libonnxruntime.dylib" "$app/Contents/Frameworks/"
cp "$SHERPA_LIB/libsherpa-onnx-c-api.dylib" "$app/Contents/Frameworks/"

swift Icon.swift "$work/Webcam.iconset"
iconutil -c icns "$work/Webcam.iconset" -o "$app/Contents/Resources/Webcam.icns"

# Inside-out code signing: embedded Frameworks first, then the app bundle.
codesign --force --sign - "$app/Contents/Frameworks/libonnxruntime.dylib"
codesign --force --sign - "$app/Contents/Frameworks/libsherpa-onnx-c-api.dylib"
codesign --force --sign - --identifier local.codetorso.Webcam "$app"
codesign --verify --deep --strict "$app"

if [[ -n "$ZIP_OUT" ]]; then
  # A symlinked CLI reads the embedded plist, outside the app bundle.
  ln -s "$app/Contents/MacOS/Webcam" "$work/webcam"
  version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
  [[ $("$work/webcam" --version) == "webcam $version" ]] || { echo "CLI version mismatch" >&2; exit 1; }
  ditto -c -k --sequesterRsrc --keepParent "$app" "$ZIP_OUT"
  ls -lh "$ZIP_OUT"
  shasum -a 256 "$ZIP_OUT"
  exit 0
fi

dest="$HOME/Applications/Webcam.app"
if [[ -e "$dest" ]]; then
  [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$dest/Contents/Info.plist")" == local.codetorso.Webcam ]] || exit 1
  if pgrep -x Webcam >/dev/null; then echo "Quit Webcam before rebuilding."; exit 1; fi
fi
mkdir -p "$HOME/Applications"
rm -rf "$dest"
ditto "$app" "$dest"
codesign --verify --deep --strict "$dest"
du -sh "$dest"
