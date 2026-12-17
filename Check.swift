import AppKit
import AVFoundation

// Exercise the real UI, photo capture, and video writer without opening a camera or microphone.
func runCheck(_ app: App) {
    let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".check")
    app.folder = base.appendingPathComponent("output")
    app.settings.quality = .balanced
    app.mode = .video
    app.applyModeUI()

    let mic = !CommandLine.arguments.contains("--silent")
    let testPhoto = CommandLine.arguments.contains("--photo")
    let scene = app.scene
    scene.preview.contents = NSImage(contentsOf: base.appendingPathComponent("frame.png"))?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    app.recorder.simulateMic(mic)
    app.recorder.onReady(mic)
    print("Preview", scene.bounds, app.window.backingScaleFactor, app.window.windowNumber)
    fflush(stdout)

    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
        if testPhoto {
            app.selectPhotoMode()
            app.recorder.queue.async {
                do {
                    let source = AVURLAsset(url: base.appendingPathComponent("source.mp4"))
                    let reader = try AVAssetReader(asset: source)
                    let v = AVAssetReaderTrackOutput(track: source.tracks(withMediaType: .video)[0], outputSettings: [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    ])
                    reader.add(v)
                    guard reader.startReading() else { throw reader.error! }
                    if let frame = v.copyNextSampleBuffer() {
                        app.recorder.accept(frame, videoFrame: true)
                    }
                    DispatchQueue.main.async {
                        guard scene.shutter.sendAction(scene.shutter.action, to: scene.shutter.target) else {
                            print("Photo shutter failed"); exit(1)
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                            print(scene.clock.stringValue)
                            NSApp.terminate(nil)
                        }
                    }
                } catch { print(error); exit(1) }
            }
            return
        }

        guard scene.shutter.sendAction(scene.shutter.action, to: scene.shutter.target), app.started != nil else {
            print("Record unavailable"); exit(1)
        }
        app.recorder.queue.async {
            do {
                let source = AVURLAsset(url: base.appendingPathComponent("source.mp4"))
                let reader = try AVAssetReader(asset: source)
                let v = AVAssetReaderTrackOutput(track: source.tracks(withMediaType: .video)[0], outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                ])
                let a = AVAssetReaderTrackOutput(track: source.tracks(withMediaType: .audio)[0], outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM
                ])
                reader.add(v)
                reader.add(a)
                guard reader.startReading() else { throw reader.error! }
                var sample = a.copyNextSampleBuffer()
                let t = ProcessInfo.processInfo.systemUptime
                while let frame = v.copyNextSampleBuffer() {
                    let deadline = t + frame.presentationTimeStamp.seconds
                    Thread.sleep(forTimeInterval: max(0, deadline - ProcessInfo.processInfo.systemUptime))
                    autoreleasepool {
                        app.recorder.accept(frame, videoFrame: true)
                        while let sound = sample, sound.presentationTimeStamp <= frame.presentationTimeStamp {
                            if mic { app.recorder.accept(sound, videoFrame: false) }
                            sample = a.copyNextSampleBuffer()
                        }
                    }
                }
                if let error = reader.error { throw error }
                DispatchQueue.main.async {
                    if CommandLine.arguments.contains("--quit") {
                        NSApp.terminate(nil)
                    } else {
                        guard app.started != nil, scene.shutter.sendAction(scene.shutter.action, to: scene.shutter.target), app.saving else {
                            print("Stop unavailable"); exit(1)
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                            print(scene.clock.stringValue)
                            NSApp.terminate(nil)
                        }
                    }
                }
            } catch { print(error); exit(1) }
        }
    }
}
