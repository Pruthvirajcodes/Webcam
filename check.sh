#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
work=$(mktemp -d "$PWD/.test.XXXXXX")
trap 'rm -rf "$work"' EXIT
if [[ ${1:-} == --mode ]]; then
  swiftc -j 1 -target arm64-apple-macos14 Settings.swift Recorder.swift CheckMode.swift -o "$work/Mode"
  "$work/Mode"
  exit
fi
swiftc -j 1 -swift-version 5 -target arm64-apple-macos14 -D CHECK -suppress-warnings \
  main.swift Settings.swift Recorder.swift Shrinker.swift CLI.swift Check.swift -o "$work/Test"
cd "$work"
mkdir .check
ffmpeg -hide_banner -loglevel error -filter_threads 1 -f lavfi -i "testsrc2=size=1920x1080:rate=30:duration=12" -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=12" -c:v h264_videotoolbox -b:v 10M -c:a aac -threads 1 .check/source.mp4
ffmpeg -v error -i .check/source.mp4 -frames:v 1 -vf scale=720:-1 -threads 1 .check/frame.png
./Test "$@"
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
