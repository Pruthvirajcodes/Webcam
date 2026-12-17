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
    if CommandLine.arguments.contains("--overlay") {
        // A timer, not a main-queue block, so nested run loops still drain the main queue.
        Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { _ in checkOverlay(app, base: base) }
        return
    }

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

// MARK: - Speech overlay

private func fail(_ message: String) -> Never {
    print("FAIL", message)
    exit(1)
}

private func wait(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end && !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
}

private func snapshot(_ app: App, _ name: String) {
    guard let dir = ProcessInfo.processInfo.environment["WEBCAM_SHOTS"] else { return }
    let scene = app.scene
    scene.layoutSubtreeIfNeeded()
    scene.displayIfNeeded()
    let scale = app.window.backingScaleFactor
    let w = Int(scene.bounds.width * scale), h = Int(scene.bounds.height * scale)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fail("snapshot context") }
    ctx.scaleBy(x: scale, y: scale)
    scene.layer?.render(in: ctx)
    guard let image = ctx.makeImage(),
          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { fail("snapshot") }
    let url = URL(fileURLWithPath: dir).appendingPathComponent(name + ".png")
    try? png.write(to: url)
    print("Snapshot", url.path)
}

private func feedSpeech(_ app: App, _ url: URL) {
    var finished = false
    app.recorder.queue.async {
        do {
            let asset = AVURLAsset(url: url)
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: asset.tracks(withMediaType: .audio)[0], outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            reader.add(out)
            guard reader.startReading() else { throw reader.error! }
            let t = ProcessInfo.processInfo.systemUptime
            while let sample = out.copyNextSampleBuffer() {
                Thread.sleep(forTimeInterval: max(0, t + sample.presentationTimeStamp.seconds - ProcessInfo.processInfo.systemUptime))
                app.recorder.accept(sample, videoFrame: false)
            }
        } catch { print(error); exit(1) }
        DispatchQueue.main.async { finished = true }
    }
    wait(30) { finished }
}

private func tapInstalled(_ app: App) -> Bool {
    app.recorder.queue.sync { app.recorder.audioTap != nil }
}

func checkOverlay(_ app: App, base: URL) {
    let speech = app.speech
    let view = speech.view
    app.setOverlay(.off)
    guard view.isHidden, !tapInstalled(app) else { fail("off should hide the overlay and leave no audio tap") }

    // Captions from synthetic events.
    app.setOverlay(.captions)
    guard app.scene.overlayButton.contentTintColor == .white, app.scene.scriptButton.isHidden else { fail("captions buttons") }
    speech.handle(.final("Hello everyone, welcome to the"))
    speech.handle(.volatile("live captions demo on this Mac"))
    wait(0.4)
    guard view.lines.count == 2 || view.lines.count == 1, let lastRun = view.lines.last?.last,
          lastRun.text == "Mac", lastRun.alpha < 1, view.lines.first?.first?.alpha == 1 else { fail("caption runs \(view.lines)") }
    snapshot(app, "captions")
    speech.handle(.final(Array(repeating: "rolling caption words keep only the newest two lines visible", count: 6).joined(separator: " ")))
    wait(0.3)
    guard view.lines.count == 2, speech.captions.finals.count < 40 else { fail("roll-up \(view.lines.count) \(speech.captions.finals.count)") }
    wait(SpeechOverlayController.captionHold + 1) { speech.captions.isEmpty && view.alphaValue == 0 }
    guard speech.captions.isEmpty, view.alphaValue == 0 else { fail("captions should fade after silence: \(speech.captions.words.count) words, alpha \(view.alphaValue), lines \(view.lines.count)") }
    print("Captions ok")

    // Teleprompter from synthetic events and keys.
    app.setOverlay(.teleprompter)
    guard !app.scene.scriptButton.isHidden else { fail("script button") }
    speech.setScript(AppSettings.sampleScript)
    speech.handle(.volatile("Hi I'm recording this with Webcam the next"))
    wait(0.4)
    guard speech.aligner.words[speech.aligner.nextWord] == "word", view.lines.first?.contains(where: { $0.cursor && $0.text == "word" }) == true
    else { fail("teleprompter cursor \(speech.aligner.nextWord) \(view.lines)") }
    snapshot(app, "teleprompter")
    func key(_ code: UInt16, _ chars: String) {
        guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: app.window.windowNumber,
                                       context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { fail("key") }
        app.window.sendEvent(e)
    }
    app.window.makeFirstResponder(app.scene)
    key(15, "r")
    guard speech.aligner.nextWord == 0 else { fail("R should restart, at \(speech.aligner.nextWord)") }
    key(124, String(UnicodeScalar(NSRightArrowFunctionKey)!))
    key(124, String(UnicodeScalar(NSRightArrowFunctionKey)!))
    key(123, String(UnicodeScalar(NSLeftArrowFunctionKey)!))
    guard speech.aligner.nextWord == 1 else { fail("arrows should step, at \(speech.aligner.nextWord)") }
    print("Teleprompter ok")

    // Space typed into the script editor must not press the shutter.
    app.editScript()
    wait(0.6)
    guard let pop = app.scene.window?.childWindows?.first ?? NSApp.windows.first(where: { $0.className.contains("Popover") }),
          let editor = pop.firstResponder as? NSTextView else { fail("script editor did not take focus") }
    editor.setSelectedRange(NSRange(location: 0, length: 0))
    let before = editor.string
    NSApp.activate(ignoringOtherApps: true)
    pop.makeKeyAndOrderFront(nil)
    wait(0.2)
    guard let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: pop.windowNumber,
                                       context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49) else { fail("space") }
    NSApp.sendEvent(space)
    wait(0.3)
    print("Editor window key:", pop.isKeyWindow, "canBecomeKey:", pop.canBecomeKey, "app active:", NSApp.isActive, "main key:", app.window.isKeyWindow)
    guard app.started == nil, !app.saving else { fail("Space in the script editor started a recording") }
    guard editor.string == " " + before else { fail("Space did not reach the script editor") }
    guard speech.script.hasPrefix(" Hi") else { fail("script edits should save as you type") }
    app.editScript()
    wait(0.4)
    print("Editor ok")

    // Real speech through Recorder.accept → audio tap → SpeechEngine → overlay.
    let phrase = (try? String(contentsOf: base.appendingPathComponent("phrase.txt"), encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let audio = base.appendingPathComponent("speech.wav")
    guard !phrase.isEmpty, FileManager.default.fileExists(atPath: audio.path) else {
        print("Live speech skipped: no .check/speech.wav")
        NSApp.terminate(nil)
        return
    }
    speech.engineEnabled = true
    app.setOverlay(.captions)
    guard tapInstalled(app) else { fail("captions should install the audio tap") }
    wait(30) { speech.isListening }
    guard speech.isListening else { fail("speech engine did not start") }
    var transcript = CaptionBuffer()
    speech.onEvent = { transcript.apply($0) }
    let start = ProcessInfo.processInfo.systemUptime
    var snapped = false
    let shoot = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
        // Capture once the overlay shows the end of the phrase, before it fades.
        if !snapped, speech.view.lines.last?.last?.text.lowercased().hasPrefix("word") == true {
            snapped = true
            snapshot(app, "captions-live")
        }
    }
    feedSpeech(app, audio)
    let heard = { transcript.words.map(\.text).joined(separator: " ") }
    wait(6) { transcript.volatile.isEmpty && heard().lowercased().contains("every word") }
    shoot.invalidate()
    print(String(format: "Live captions after %.1fs: %@", ProcessInfo.processInfo.systemUptime - start, heard()))
    if !snapped { snapshot(app, "captions-live") }
    let expected = Set(SpeechText.spokenTokens(phrase))
    let got = Set(SpeechText.spokenTokens(heard()))
    guard Double(expected.intersection(got).count) >= 0.9 * Double(expected.count) else { fail("live captions missed words") }

    app.setOverlay(.teleprompter)
    speech.setScript(phrase + "\nThanks for watching.")
    guard tapInstalled(app) else { fail("teleprompter should keep the audio tap") }
    wait(30) { speech.isListening }
    feedSpeech(app, audio)
    wait(4) { speech.aligner.words[safe: speech.aligner.nextWord] == "Thanks" }
    print("Live teleprompter at word \(speech.aligner.nextWord)/\(speech.aligner.words.count)")
    snapshot(app, "teleprompter-live")
    guard speech.aligner.words[safe: speech.aligner.nextWord] == "Thanks" else { fail("live teleprompter did not follow the phrase") }

    app.setOverlay(.off)
    guard !tapInstalled(app), view.isHidden else { fail("off should remove the audio tap") }
    print("Live speech ok")
    NSApp.terminate(nil)
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
