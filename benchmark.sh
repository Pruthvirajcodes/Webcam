#!/bin/zsh
# Compare the checked-out recorder with the original on one local 1080p30 file.
set -euo pipefail
[[ $# == 1 ]] || { echo "Usage: ./benchmark.sh INPUT.mp4" >&2; exit 2; }
input=${1:A}
cd "${0:A:h}"
umask 077
work=$(mktemp -d "$PWD/.bench.XXXXXX")
trap 'rm -rf "$work"' EXIT
git show 9b49a1f:Recorder.swift > "$work/Original.swift"
probe() {
  ffprobe -v error -show_entries stream=codec_type,codec_name,profile,width,height,nb_frames,duration,avg_frame_rate -show_entries format=size,duration -of json "$1"
}
sourceInfo=$(probe "$input")
jq -e 'any(.streams[]; .codec_type == "video" and .width == 1920 and .height == 1080 and .avg_frame_rate == "30/1")' <<< "$sourceInfo" >/dev/null || {
  echo "Expected a 1920x1080 MP4 at 30 fps." >&2; exit 2
}
for variant in original current; do
  recorder=Recorder.swift
  if [[ $variant == original ]]; then recorder="$work/Original.swift"; fi
  nice -n 12 swiftc -j 1 -suppress-warnings -D CHECK -target arm64-apple-macos14 "$recorder" Settings.swift Benchmark.swift -o "$work/replay"
  nice -n 12 "$work/replay" "$input" "$work/$variant"
  outputs=("$work/$variant"/*.mp4)
  [[ ${#outputs} == 1 ]]
  info=$(probe "$outputs[1]")
  jq -e --argjson src "$sourceInfo" '
    def picture: .streams[] | select(.codec_type == "video");
    def sound: [.streams[] | select(.codec_type == "audio")];
    (picture.nb_frames == ($src | picture.nb_frames)) and
    (picture.width == 1920 and picture.height == 1080 and picture.codec_name == "hevc") and
    ((sound | length) == ($src | sound | length)) and
    (((sound[0].duration // "0" | tonumber) - ($src | sound[0].duration // "0" | tonumber)) | fabs < 0.15)
  ' <<< "$info" >/dev/null || { echo "Stream or frame count mismatch" >&2; echo "$info" >&2; exit 1; }
  (
    cd "$work"
    nice -n 12 ffmpeg -nostdin -v error -xerror -filter_complex_threads 1 -threads 1 -i "$outputs[1]" -threads 1 -i "$input" \
      -filter_complex "[0:v]format=yuv420p,settb=AVTB,setpts=PTS-STARTPTS[d];[1:v]format=yuv420p,settb=AVTB,setpts=PTS-STARTPTS[r];[d][r]libvmaf=log_fmt=json:log_path=$variant.json:n_threads=1:n_subsample=${STEP:-5}:feature=name=float_ssim:shortest=1" -an -f null -
    jq --arg name "$variant" --argjson output "$info" '{
      name: $name, bytes: ($output.format.size | tonumber),
      MB_per_min: (($output.format.size | tonumber) * 60 / 1000000 / ($output.format.duration | tonumber)),
      frames: ($output.streams[] | select(.codec_type == "video") | .nb_frames | tonumber),
      scored: (.frames | length), VMAF: .pooled_metrics.vmaf.mean,
      p05_VMAF: ([.frames[].metrics.vmaf] | sort | .[length * 0.05 | floor]),
      SSIM: .pooled_metrics.float_ssim.mean
    }' "$variant.json"
  )
done
