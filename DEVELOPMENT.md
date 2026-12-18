# Building Webcam

On an Apple silicon Mac running macOS 14 or later, install the Xcode command line tools, then run

```sh
git clone https://github.com/Pruthvirajcodes/Webcam.git
cd Webcam
./build.sh
open ~/Applications/Webcam.app
```

Quit Webcam before rebuilding. The script signs the app locally, so macOS may ask for permissions again after a rebuild. The app uses only Apple frameworks.

## Recording

On an M2 Mac mini, a 73-second Brio 100 clip went from **28.57 MB to 11.14 MB** when replayed through the original and current encoders. Both kept all 2,197 frames and the audio. The smaller file trades some detail for space. Mean VMAF fell from 94.8 to 91.8 against the same input. The installed app took 296 KB on that Mac.

Webcam requests 1920 × 1080 at 30 fps when the camera offers it. It writes HEVC Main 10 video and mono AAC audio directly to MP4. At 1080p the targets are 1.1 Mbps for video and 96 kbps for sound, about 9 MB per minute together. Simple scenes can use considerably less. The bitrate target is an average, so a busy scene can exceed it. QuickTime Player can play these files. Other players need HEVC Main 10 support.

## Checks

Run `./check.sh --mode` to check the default camera's 1080p30 format without opening a recording session.

The following checks use FFmpeg, ffprobe and jq. They feed synthetic footage through the app and remove the test files afterward.

```sh
./check.sh
./check.sh --silent --quit
```

## Speech

Live Captions (⌘3) and Teleprompter (⌘4) transcribe the microphone on the Mac. Nothing leaves it. On macOS 26 and later Webcam uses SpeechAnalyzer. Earlier systems, or a failed SpeechAnalyzer start, use SFSpeechRecognizer with on-device recognition. With both modes off, no speech engine runs.

The teleprompter follows your voice through the script in `ScriptAligner.swift`. It is pure and deterministic, so it is tested without audio.

The script shows as a narrow column of short lines, broken at phrase boundaries (`PhraseWrap` in `SpeechOverlay.swift`). The line you are saying stays in the top row and the rows below move up as you speak, so your eyes rest in one spot under the camera. R restarts, P pauses, and the arrow keys step a word.

Pin to Top of Screen (⇧⌘P) moves the script into a small panel that hangs from the top edge of the display (`PrompterPanel.swift`). It floats over other apps, takes no focus, and has `sharingType = .none`, so screen sharing and recordings leave it out. Drag it sideways to sit under an off-center camera. Hover for pause, restart, edit and unpin.

```sh
./check.sh --speech     # aligner cases, then `say` audio through both engines
./check.sh --overlay    # the overlay and the pinned panel in the real app, with synthetic events and `say` audio
```

Set `WEBCAM_SHOTS=/some/dir` to save overlay screenshots from `--overlay`. The check also takes real screen captures of the pinned panel to prove captures leave it out. It hands keyboard focus back to the app you were in, except for a moment while it types into the script editor.

To compare the current writer with the original, use a local 1080p30 MP4 and an FFmpeg build with libvmaf. The original source comes from commit `9b49a1f`, so use a full clone.

```sh
./benchmark.sh /path/to/sample.mp4
```

The benchmark checks frame count and audio duration, then reports file size, VMAF and SSIM against the input. It scores every fifth frame by default. Set `STEP=1` to score every frame. It deletes both encodes on exit. A previously compressed input measures the cost of another encode. A live camera can produce different results.
