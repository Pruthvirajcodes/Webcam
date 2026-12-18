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
  trap "rm -rf '$tmp'" RETURN
  curl -fL --retry 3 -o "$tmp/$SHERPA_TAR" "$SHERPA_URL"
  local got=$(shasum -a 256 "$tmp/$SHERPA_TAR" | awk '{print $1}')
  [[ "$got" == "$SHERPA_SHA" ]] || { echo "SHA-256 mismatch for $SHERPA_TAR" >&2; exit 1; }
  tar -xjf "$tmp/$SHERPA_TAR" -C "$tmp"
  local src="$tmp/sherpa-onnx-v${SHERPA_VER}-osx-arm64-shared-no-tts-lib/lib"
  cp "$src/libsherpa-onnx-c-api.dylib" "$SHERPA_LIB/"
  cp "$src/libonnxruntime.dylib" "$SHERPA_LIB/"
}

work=$(mktemp -d "$PWD/.test.XXXXXX")
trap 'rm -rf "$work"' EXIT
if [[ ${1:-} == --mode ]]; then
  swiftc -j 1 -target arm64-apple-macos14 Settings.swift Recorder.swift CheckMode.swift -o "$work/Mode"
  "$work/Mode"
  exit
fi

ensure_sherpa_libs

# Test binaries get their own bundle ID so permissions and defaults never touch the app's.
sed 's/local.codetorso.Webcam/local.codetorso.Webcam.check/' Info.plist > "$work/Info.plist"
if [[ ${1:-} == --speech ]]; then
  # Aligner, AudioConditioner, HotwordEncoder, and on-device transcription checks.
  swiftc -j 1 -swift-version 5 -target arm64-apple-macos14 \
    -import-objc-header third_party/sherpa-onnx/c-api.h \
    -L "$SHERPA_LIB" -lsherpa-onnx-c-api \
    -Xlinker -rpath -Xlinker "$SHERPA_LIB" \
    ScriptAligner.swift AudioConditioner.swift SherpaBackend.swift SpeechEngine.swift CheckSpeech.swift \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$work/Info.plist" -o "$work/SpeechCheck"
  phrase="Today we are testing live captions on a quiet Mac mini, and the teleprompter follows every word."
  say -o "$work/phrase.aiff" "$phrase"
  afconvert -f WAVE -d LEF32@48000 -c 1 "$work/phrase.aiff" "$work/mono48k-float.wav"
  afconvert -f WAVE -d LEI16@44100 -c 2 "$work/phrase.aiff" "$work/stereo44k-int16.wav"
  "$work/SpeechCheck" "$phrase" "$work/mono48k-float.wav" "$work/stereo44k-int16.wav" "${@:2}"
  exit
fi
swiftc -j 1 -swift-version 5 -target arm64-apple-macos14 -D CHECK -suppress-warnings \
  -import-objc-header third_party/sherpa-onnx/c-api.h \
  -L "$SHERPA_LIB" -lsherpa-onnx-c-api \
  -Xlinker -rpath -Xlinker "$SHERPA_LIB" \
  main.swift Settings.swift Recorder.swift Shrinker.swift CLI.swift \
  ScriptAligner.swift AudioConditioner.swift SherpaBackend.swift SpeechEngine.swift SpeechOverlay.swift PrompterPanel.swift Check.swift \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$work/Info.plist" -o "$work/Test"
cd "$work"
mkdir .check
ffmpeg -hide_banner -loglevel error -filter_threads 1 -f lavfi -i "testsrc2=size=1920x1080:rate=30:duration=12" -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=12" -c:v h264_videotoolbox -b:v 10M -c:a aac -threads 1 .check/source.mp4
ffmpeg -v error -i .check/source.mp4 -frames:v 1 -vf scale=720:-1 -threads 1 .check/frame.png
if [[ " $* " == *" --overlay "* ]]; then
  phrase="Today we are testing live captions on a quiet Mac mini, and the teleprompter follows every word."
  print -r -- "$phrase" > .check/phrase.txt
  # Trailing silence lets the recognizer finalize the last words, like a live mic would.
  say -o .check/phrase.aiff "$phrase [[slnc 2500]]"
  afconvert -f WAVE -d LEF32@48000 -c 1 .check/phrase.aiff .check/speech.wav
fi
./Test "$@"
if [[ " $* " == *" --overlay "* ]]; then exit 0; fi
if [[ " $* " == *" --photo "* ]]; then
  photos=(.check/output/*.jpg(N))
  [[ ${#photos} == 1 ]]
  probe=$(ffprobe -v error -show_entries stream=codec_name,width,height -show_entries format=size -of json "$photos[1]")
  echo "$probe"
  jq -e '(.streams[0] | .codec_name == "mjpeg" and .width == 1920 and .height == 1080) and (.format.size | tonumber) > 10000' <<< "$probe"
  exit 0
fi
movies=(.check/output/*.mp4(N))
[[ ${#movies} == 1 ]]
probe=$(ffprobe -v error -show_entries stream=codec_name,codec_tag_string,profile,width,height,duration,nb_frames,bit_rate -show_entries format=size -of json "$movies[1]")
echo "$probe"
audio=1
if [[ " $* " == *" --silent "* ]]; then audio=0; fi
jq -e --argjson audio "$audio" '
  (.streams[0] | .codec_tag_string == "hvc1" and .profile == "Main 10" and .width == 1920 and .height == 1080 and .nb_frames == "360")
  and ([.streams[] | select(.codec_name == "aac" and (.duration | tonumber) > 11.9)] | length == $audio)
  and (.format.size | tonumber) < 1900000' <<< "$probe"
ffmpeg -v error -xerror -threads 1 -i "$movies[1]" -f null -
