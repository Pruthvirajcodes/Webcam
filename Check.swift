import AppKit
import AVFoundation

/// Whoever had the keyboard before the check launched.
private var appInFront: NSRunningApplication?

/// Checks run on a Mac someone may be typing on. Give the keyboard back whenever the check does not need it.
private func handBackFocus() {
    guard let appInFront, appInFront.processIdentifier != ProcessInfo.processInfo.processIdentifier, !appInFront.isTerminated else { return }
    NSApp.yieldActivation(to: appInFront)
    appInFront.activate(from: .current, options: [])
}

// Exercise the real UI, photo capture, and video writer without opening a camera or microphone.
func runCheck(_ app: App) {
    appInFront = NSWorkspace.shared.frontmostApplication
    // Only the check's own key events count (they carry timestamp 0). A stray real keystroke
    // while the check has focus would otherwise press the shutter or type into the script.
    NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { $0.timestamp == 0 ? $0 : nil }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { handBackFocus() }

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

private func snapshotView(_ view: NSView, scale: CGFloat, _ name: String, backdrop: NSColor? = nil) {
    guard let dir = ProcessInfo.processInfo.environment["WEBCAM_SHOTS"] else { return }
    view.wantsLayer = true
    view.layoutSubtreeIfNeeded()
    view.displayIfNeeded()
    let w = max(1, Int((view.bounds.width * scale).rounded()))
    let h = max(1, Int((view.bounds.height * scale).rounded()))
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fail("snapshot context") }
    ctx.scaleBy(x: scale, y: scale)
    if let backdrop {
        ctx.setFillColor(backdrop.cgColor)
        ctx.fill(CGRect(origin: .zero, size: view.bounds.size))
    }
    view.layer?.render(in: ctx)
    guard let image = ctx.makeImage(),
          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { fail("snapshot") }
    let url = URL(fileURLWithPath: dir).appendingPathComponent(name + ".png")
    try? png.write(to: url)
    print("Snapshot", url.path)
}

private func snapshot(_ app: App, _ name: String) {
    snapshotView(app.scene, scale: app.window.backingScaleFactor, name)
}

private func resizeWindow(_ app: App, width: CGFloat, height: CGFloat) {
    let target = NSSize(width: width, height: height)
    for _ in 0..<3 {
        app.window.setContentSize(target)
        app.window.layoutIfNeeded()
        app.scene.layoutSubtreeIfNeeded()
        wait(0.18)
        if abs(app.scene.bounds.width - width) < 2 { break }
    }
    guard abs(app.scene.bounds.width - width) < 2 else {
        fail("window resize to \(width)x\(height) stuck at \(app.scene.bounds.size)")
    }
    app.scene.layoutSubtreeIfNeeded()
    app.speech.render()
    wait(0.08)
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

/// Bounding box, in view points with a top-left origin, of everything the view's layer drew.
private func inkBounds(_ view: NSView) -> CGRect? {
    view.layoutSubtreeIfNeeded()
    view.displayIfNeeded()
    let w = Int(view.bounds.width.rounded()), h = Int(view.bounds.height.rounded())
    guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let layer = view.layer else { fail("ink context") }
    layer.render(in: ctx)
    guard let data = ctx.data else { fail("ink data") }
    let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
    var minX = w, maxX = -1, minY = h, maxY = -1
    for y in 0..<h {
        for x in 0..<w where px[(y * w + x) * 4 + 3] > 20 {
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
        }
    }
    guard maxX >= 0 else { return nil }
    return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
}

/// The script must sit in a narrow centered column with every line whole and nothing cut off.
private func checkPrompter(_ view: SpeechOverlayView, _ label: String) {
    guard let state = view.teleprompter, !view.promptLines.isEmpty else { fail("\(label): no script laid out") }
    let column = view.columnRect
    let lines = view.promptLines
    guard abs(column.midX - view.bounds.midX) <= 1 else { fail("\(label): column off center \(column) in \(view.bounds)") }
    guard column.minX >= view.sideInset - 0.5, column.maxX <= view.bounds.width - view.sideInset + 0.5 else {
        fail("\(label): column \(column) leaves the safe width of \(view.bounds.width)")
    }
    guard column.width <= view.fontSize * SpeechOverlayView.columnEms + 1 else { fail("\(label): column too wide \(column.width)") }
    guard column.maxY + 7 <= view.bounds.height + 0.5 else { fail("\(label): rows run past the bottom \(column) in \(view.bounds)") }
    var next = 0
    for line in lines {
        guard line.range.lowerBound == next, !line.range.isEmpty else { fail("\(label): lines skip words at \(next)") }
        guard line.width <= column.width + 0.5 else { fail("\(label): line wider than the column: \(state.words[line.range])") }
        next = line.range.upperBound
    }
    guard next == state.words.count else { fail("\(label): lines cover \(next) of \(state.words.count) words") }
    guard let ink = inkBounds(view) else { fail("\(label): nothing drawn") }
    // Text shadows in the window spread a few points past the glyphs.
    guard ink.minX >= column.minX - 9, ink.maxX <= column.maxX + 9, ink.minX > 0, ink.maxX < view.bounds.width - 1,
          ink.maxY < view.bounds.height else { fail("\(label): drawing \(ink) spills out of column \(column) in \(view.bounds)") }
}

private func promptText(_ view: SpeechOverlayView) -> String {
    guard let state = view.teleprompter else { return "" }
    return view.promptLines.map { state.words[$0.range].joined(separator: " ") }.joined(separator: " / ")
}

/// A real screen capture of a region, the way a recorder or a shared screen gets it.
private func captureScreen(_ rect: NSRect, _ name: String) -> CGImage? {
    guard let primary = NSScreen.screens.first else { return nil }
    let dir = ProcessInfo.processInfo.environment["WEBCAM_SHOTS"] ?? NSTemporaryDirectory()
    let url = URL(fileURLWithPath: dir).appendingPathComponent(name + ".png")
    try? FileManager.default.removeItem(at: url)
    let tool = Process()
    tool.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    let top = primary.frame.maxY - rect.maxY
    tool.arguments = ["-x", "-R", "\(Int(rect.minX)),\(Int(top)),\(Int(rect.width)),\(Int(rect.height))", url.path]
    do { try tool.run() } catch { return nil }
    tool.waitUntilExit()
    guard tool.terminationStatus == 0, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    if ProcessInfo.processInfo.environment["WEBCAM_SHOTS"] == nil { try? FileManager.default.removeItem(at: url) } else { print("Snapshot", url.path) }
    return image
}

/// Mean per-channel difference between two captures, 0 to 255.
private func difference(_ a: CGImage, _ b: CGImage) -> Double {
    func bytes(_ image: CGImage) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: image.width * image.height * 4)
        out.withUnsafeMutableBytes { buf in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: buf.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: image.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return out
    }
    guard a.width == b.width, a.height == b.height else { return 255 }
    let x = bytes(a), y = bytes(b)
    var total = 0
    for i in 0..<x.count where i % 4 != 3 { total += abs(Int(x[i]) - Int(y[i])) }
    return Double(total) / Double(max(1, x.count / 4 * 3))
}

/// The pinned island: top-center of the screen, above everything, absent from captures.
private func checkIsland(_ app: App) {
    let speech = app.speech
    let view = speech.view
    let island = speech.islandView
    let prompter = app.prompter
    let panel = prompter.panel
    prompter.animates = false
    app.settings.pinOffsetX = 0
    let gold = NSColor(srgbRed: 1.0, green: 0.84, blue: 0.38, alpha: 1.0)
    let desk = NSColor(srgbRed: 0.30, green: 0.38, blue: 0.52, alpha: 1)

    func place(_ label: String) {
        guard let screen = prompter.screen else { fail("\(label): no screen") }
        let frame = panel.frame
        let size = SpeechOverlayView.islandSize(textSize: island.textSize, topInset: screen.safeAreaInsets.top)
        let height = size.height + (prompter.isExpanded ? PrompterIslandView.controlsHeight : 0)
        guard panel.isVisible, abs(frame.maxY - screen.frame.maxY) < 0.5 else { fail("\(label): not flush with the top of the screen \(frame) on \(screen.frame)") }
        guard abs(frame.width - size.width) < 0.5, abs(frame.height - height) < 0.5 else { fail("\(label): size \(frame.size), expected \(size.width)x\(height)") }
        guard frame.minX >= screen.frame.minX - 0.5, frame.maxX <= screen.frame.maxX + 0.5 else { fail("\(label): off the screen \(frame)") }
        guard abs(frame.midX - (screen.frame.midX + prompter.offsetX)) <= 1 else { fail("\(label): midX \(frame.midX), offset \(prompter.offsetX)") }
        prompter.island.layoutSubtreeIfNeeded()
        guard abs(island.frame.width - frame.width) < 0.5, abs(island.frame.maxY - prompter.island.bounds.maxY) < 0.5 else {
            fail("\(label): script area \(island.frame) in \(prompter.island.bounds)")
        }
    }

    app.togglePin()
    wait(0.4)
    guard speech.showsIsland, app.settings.teleprompterPinned else { fail("pin did not take") }
    guard panel.sharingType == .none else { fail("the island must be invisible to screen capture") }
    guard panel.level == .statusBar, panel.styleMask.contains(.nonactivatingPanel), panel.isFloatingPanel, !panel.hidesOnDeactivate,
          !panel.canBecomeMain, panel.collectionBehavior.contains(.canJoinAllSpaces), panel.collectionBehavior.contains(.fullScreenAuxiliary) else {
        fail("the island must float over every app and space without taking focus")
    }
    guard !panel.isKeyWindow else { fail("the island took focus") }
    guard view.teleprompter == nil, view.alphaValue == 0, view.scrim.opacity == 0 else { fail("the window should hand the script to the island") }
    guard app.scene.pinButton.contentTintColor == gold, !app.scene.pinButton.isHidden else { fail("pin button should show the pin is on") }
    guard prompter.offsetX == 0, let screen = prompter.screen, abs(panel.frame.midX - screen.frame.midX) <= 0.5 else { fail("the island should start top-center") }
    place("island")
    print("Island", panel.frame, "on", screen.frame, "menu bar", screen.frame.maxY - screen.visibleFrame.maxY, "notch", screen.safeAreaInsets.top)

    // Same script, same place in it.
    speech.resetScript()
    wait(0.3)
    checkPrompter(island, "island start")
    snapshotView(prompter.island, scale: 2, "island-start", backdrop: desk)
    speech.handle(.volatile("Hi I'm recording this with Webcam the script follows my voice in short"))
    wait(0.6)
    guard island.lines.first?.contains(where: { $0.cursor && $0.text == "lines" }) == true else { fail("island cursor \(island.lines)") }
    checkPrompter(island, "island mid")
    snapshotView(prompter.island, scale: 2, "island-mid", backdrop: desk)

    // Controls open under the pointer, below the script, without moving the first row.
    guard !prompter.isExpanded || panel.frame.contains(NSEvent.mouseLocation) else { fail("controls should start tucked away") }
    prompter.island.onHover(true)
    wait(0.2)
    guard prompter.isExpanded else { fail("pointer over the island should open the controls") }
    place("island controls")
    let controls = prompter.island.controls
    let buttons = [prompter.island.pauseButton, prompter.island.restartButton, prompter.island.editButton, prompter.island.unpinButton]
    guard !controls.isHidden, controls.alphaValue == 1 else { fail("island controls hidden") }
    var lastMaxX = -CGFloat.infinity
    for button in buttons {
        let frame = button.convert(button.bounds, to: prompter.island)
        guard frame.minX >= lastMaxX, frame.minX >= 8, frame.maxX <= prompter.island.bounds.width - 8,
              frame.minY >= 3, frame.maxY <= prompter.island.bounds.height - island.frame.height + 0.5,
              button.image != nil, button.target === app, button.action != nil else { fail("island control \(button.toolTip ?? "") at \(frame)") }
        lastMaxX = frame.maxX
    }
    checkPrompter(island, "island controls")
    snapshotView(prompter.island, scale: 2, "island-controls", backdrop: desk)

    // Pause holds the place while speech goes on, resume follows again.
    let held = speech.aligner.nextWord
    prompter.island.pauseButton.performClick(nil)
    speech.handle(.volatile("Hi I'm recording this with Webcam the script follows my voice in short lines right"))
    wait(0.5)
    guard speech.isPaused, speech.aligner.nextWord == held, island.status == "Paused" else { fail("pause should hold word \(held), at \(speech.aligner.nextWord)") }
    snapshotView(prompter.island, scale: 2, "island-paused", backdrop: desk)
    prompter.island.pauseButton.performClick(nil)
    speech.handle(.volatile("Hi I'm recording this with Webcam the script follows my voice in short lines right"))
    wait(0.5)
    guard !speech.isPaused, island.status == nil, speech.aligner.words[speech.aligner.nextWord] == "under" else { fail("resume should follow, at \(speech.aligner.nextWord)") }
    prompter.setExpanded(false)
    wait(0.2)
    place("island collapsed")

    // Drag sideways to line up with an off-center camera. It stays on the top edge and on the screen.
    prompter.setOffset(180)
    place("island +180")
    guard abs(panel.frame.midX - (screen.frame.midX + 180)) <= 1 else { fail("offset +180 gave \(panel.frame)") }
    prompter.setOffset(-100_000)
    place("island far left")
    guard abs(panel.frame.minX - screen.frame.minX) <= 1 else { fail("left clamp \(panel.frame)") }
    prompter.setOffset(100_000)
    place("island far right")
    guard abs(panel.frame.maxX - screen.frame.maxX) <= 1 else { fail("right clamp \(panel.frame)") }
    prompter.setOffset(6)
    guard prompter.offsetX == 0, abs(panel.frame.midX - screen.frame.midX) <= 0.5 else { fail("should snap back to center") }
    prompter.island.onDragStart()
    prompter.island.onDrag(-140)
    prompter.island.onDragEnd()
    place("island dragged")
    guard abs(panel.frame.midX - (screen.frame.midX - 140)) <= 1, app.settings.pinOffsetX == -140 else { fail("drag should move and remember: \(panel.frame) \(app.settings.pinOffsetX)") }
    prompter.island.onRecenter()
    guard prompter.offsetX == 0, app.settings.pinOffsetX == 0 else { fail("double-click should recenter") }

    // Every text size, with a long script and words wider than the column.
    let longScript = "Thanks for joining. Over the next ten minutes I want to walk you through what we shipped this quarter, "
        + "why it matters for our customers, and what we are going to build next.\n\n"
        + "Pneumonoultramicroscopicsilicovolcanoconiosis https://example.com/a/very/long/link/that/never/breaks ok."
    let sample = speech.script
    speech.setScript(longScript)
    for size in OverlayTextSize.allCases {
        app.applyTextSize(size)
        speech.resetScript()
        wait(0.3)
        guard prompter.offsetX == 0 else { fail("resizing should leave the island centered, offset \(prompter.offsetX)") }
        place("island \(size.rawValue)")
        checkPrompter(island, "island \(size.rawValue)")
        print("Island \(size.rawValue) \(Int(panel.frame.width))x\(Int(panel.frame.height)):", promptText(island))
        snapshotView(prompter.island, scale: 2, "island-\(size.rawValue)", backdrop: desk)
        for _ in 0..<33 { speech.step(1) }
        wait(0.6)
        checkPrompter(island, "island \(size.rawValue) long words")
        if size == .medium { snapshotView(prompter.island, scale: 2, "island-long-words", backdrop: desk) }
    }
    app.applyTextSize(.medium)
    speech.setScript(sample)
    speech.handle(.final(sample))
    wait(0.6)
    guard speech.aligner.isComplete else { fail("island should finish") }
    snapshotView(prompter.island, scale: 2, "island-done", backdrop: desk)
    prompter.setExpanded(true)
    prompter.island.restartButton.performClick(nil)
    wait(0.4)
    guard speech.aligner.nextWord == 0 else { fail("island restart, at \(speech.aligner.nextWord)") }
    prompter.setExpanded(false)
    speech.setScript("")
    wait(0.3)
    guard island.status == "Add a script" else { fail("empty island status \(String(describing: island.status))") }
    snapshotView(prompter.island, scale: 2, "island-empty", backdrop: desk)
    speech.setScript(sample)
    speech.handle(.volatile("Hi I'm recording this with Webcam the script follows my voice"))
    wait(0.5)

    // Ground truth: a real capture sees the desktop, and sees the island only when sharing is allowed.
    let region = NSRect(x: panel.frame.minX - 40, y: panel.frame.minY - 30, width: panel.frame.width + 80, height: panel.frame.height + 30)
        .intersection(screen.frame)
    let hidden = captureScreen(region, "island-screen-private")
    panel.sharingType = .readOnly
    wait(0.4)
    let shared = captureScreen(region, "island-screen-real")
    panel.orderOut(nil)
    wait(0.4)
    let bare = captureScreen(region, "island-screen-bare")
    panel.sharingType = .none
    panel.orderFrontRegardless()
    wait(0.2)
    if let hidden, let shared, let bare {
        // Whatever is on the desktop keeps changing under the captures, so compare against the capture that does show the island.
        let seen = difference(bare, shared), apart = difference(hidden, shared)
        print(String(format: "Screen capture: the island changes %.1f of 255 when shareable; with sharing off the capture is %.1f away from that", seen, apart))
        if seen < 3 {
            print("Screen capture cannot see this app's windows here, so capture privacy is unverified")
        } else if apart < seen * 0.6 {
            fail("the island shows up in a screen capture with sharingType none")
        } else {
            print("Island is absent from a real screen capture")
        }
    } else {
        print("Screen capture unavailable, so capture privacy is unverified")
    }

    // Captions belong to the window. The island comes back with the teleprompter.
    app.setOverlay(.captions)
    wait(0.2)
    guard !panel.isVisible, island.teleprompter == nil else { fail("captions should put the island away") }
    app.setOverlay(.teleprompter)
    wait(0.3)
    guard panel.isVisible, island.teleprompter != nil, view.teleprompter == nil else { fail("teleprompter should bring the island back") }
    place("island again")

    // The real, animated open lands on the same frame.
    prompter.animates = true
    prompter.setExpanded(true)
    wait(0.5)
    place("island animated open")
    guard prompter.isExpanded, !controls.isHidden, controls.alphaValue == 1 else { fail("animated open left the controls hidden") }
    prompter.setExpanded(false)
    wait(0.5)
    place("island animated close")
    guard controls.isHidden || panel.frame.contains(NSEvent.mouseLocation) else { fail("animated close left the controls showing") }
    prompter.animates = false

    // Unpin from the island puts the script back in the window.
    prompter.setExpanded(true)
    prompter.island.unpinButton.performClick(nil)
    wait(0.4)
    guard !speech.showsIsland, !panel.isVisible, !app.settings.teleprompterPinned, view.teleprompter != nil, island.teleprompter == nil,
          app.scene.pinButton.contentTintColor == .white else { fail("unpin should return the script to the window") }
    print("Island ok")
}

func checkOverlay(_ app: App, base: URL) {
    let speech = app.speech
    let view = speech.view
    app.applyTextSize(.medium)
    app.setOverlay(.off)
    guard view.isHidden, !tapInstalled(app) else { fail("off should hide the overlay and leave no audio tap") }

    // Captions from synthetic events at 720×405 and 460×259 compact.
    resizeWindow(app, width: 720, height: 405)
    app.setOverlay(.captions)
    guard app.scene.overlayButton.contentTintColor == .white, app.scene.scriptButton.isHidden, !app.scene.overlayDot.isHidden else {
        fail("captions buttons")
    }
    speech.handle(.final("Hello everyone, welcome to the"))
    speech.handle(.volatile("live captions demo on this Mac"))
    wait(0.45)
    guard view.lines.count == 2 || view.lines.count == 1, let lastRun = view.lines.last?.last,
          lastRun.text == "Mac", lastRun.alpha < 1, view.lines.first?.first?.alpha == 1 else { fail("caption runs \(view.lines)") }
    guard view.sideInset >= 88 else { fail("traffic-light safe inset at 720: \(view.sideInset)") }
    snapshot(app, "captions-720")

    resizeWindow(app, width: 460, height: 259)
    guard view.sideInset >= 88 else { fail("traffic-light safe inset at 460: \(view.sideInset)") }
    snapshot(app, "captions-compact")
    resizeWindow(app, width: 720, height: 405)

    // Text size shortcuts (⌘+ / ⌘-).
    let medSize = view.fontSize
    app.increaseTextSize()
    guard app.settings.overlayTextSize == .large, view.fontSize > medSize else { fail("text size larger") }
    app.decreaseTextSize()
    app.decreaseTextSize()
    guard app.settings.overlayTextSize == .small, view.fontSize < medSize else { fail("text size smaller") }
    app.applyTextSize(.medium)

    speech.handle(.final(Array(repeating: "rolling caption words keep only the newest two lines visible", count: 6).joined(separator: " ")))
    wait(0.3)
    guard view.lines.count == 2, speech.captions.finals.count < 40 else { fail("roll-up \(view.lines.count) \(speech.captions.finals.count)") }
    wait(SpeechOverlayController.captionHold + 1) { speech.captions.isEmpty && view.alphaValue == 0 }
    guard speech.captions.isEmpty, view.alphaValue == 0 else { fail("captions should fade after silence: \(speech.captions.words.count) words, alpha \(view.alphaValue), lines \(view.lines.count)") }
    print("Captions ok")

    // Teleprompter in the window: first word, mid-script, paused, finished — at 720×405, 460×259 and the 420 minimum.
    app.settings.pinOffsetX = 0
    speech.setPinned(false)
    resizeWindow(app, width: 720, height: 405)
    app.setOverlay(.teleprompter)
    guard !app.scene.scriptButton.isHidden, !app.scene.pinButton.isHidden, !app.scene.overlayDot.isHidden,
          app.scene.pinButton.contentTintColor == .white, !app.prompter.isVisible else { fail("teleprompter buttons") }
    speech.setScript(AppSettings.sampleScript)
    wait(0.35)
    guard speech.aligner.nextWord == 0, view.currentLine == 0 else { fail("teleprompter start \(speech.aligner.nextWord)") }
    guard view.promptLines.count >= 5, view.lines.count == 3, view.lines.first?.first?.cursor == true else { fail("teleprompter rows \(view.lines)") }
    checkPrompter(view, "start 720")
    print("Window 720:", promptText(view))
    snapshot(app, "teleprompter-start-720")
    resizeWindow(app, width: 460, height: 259)
    checkPrompter(view, "start 460")
    let videoMin = app.scene.videoModeButton.frame.minX
    guard app.scene.pinButton.frame.midX + 10 < videoMin + 6 else { fail("pin button runs into the mode switch at 460") }
    snapshot(app, "teleprompter-start-compact")
    resizeWindow(app, width: 420, height: 236)
    checkPrompter(view, "start 420")
    guard app.scene.pinButton.frame.midX + 10 < app.scene.videoModeButton.frame.midX - 11 else { fail("pin button runs into the mode switch at 420") }
    snapshot(app, "teleprompter-start-min")
    resizeWindow(app, width: 720, height: 405)

    speech.handle(.volatile("Hi I'm recording this with Webcam the script follows my voice in short"))
    wait(0.6)
    guard speech.aligner.words[speech.aligner.nextWord] == "lines", view.lines.first?.contains(where: { $0.cursor && $0.text == "lines" }) == true,
          view.currentLine > 0 else { fail("teleprompter cursor \(speech.aligner.nextWord) \(view.lines)") }
    // The row being spoken always sits in the first slot, right under the lens.
    guard view.promptLines[view.currentLine].range.contains(speech.aligner.nextWord) else { fail("current row does not hold the next word") }
    checkPrompter(view, "mid 720")
    snapshot(app, "teleprompter-mid-720")
    resizeWindow(app, width: 460, height: 259)
    checkPrompter(view, "mid 460")
    snapshot(app, "teleprompter-mid-compact")
    resizeWindow(app, width: 720, height: 405)

    // Every text size keeps whole lines inside the column, up to a wide window.
    for size in OverlayTextSize.allCases {
        app.applyTextSize(size)
        wait(0.2)
        checkPrompter(view, "mid 720 \(size.rawValue)")
        if size == .large { snapshot(app, "teleprompter-mid-large") }
    }
    resizeWindow(app, width: 1280, height: 720)
    checkPrompter(view, "mid 1280 large")
    snapshot(app, "teleprompter-mid-1280-large")
    app.applyTextSize(.medium)
    resizeWindow(app, width: 720, height: 405)

    // P pauses: speech goes on, the script holds its place.
    func key(_ code: UInt16, _ chars: String) {
        guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: app.window.windowNumber,
                                       context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { fail("key") }
        app.window.sendEvent(e)
    }
    app.window.makeFirstResponder(app.scene)
    let held = speech.aligner.nextWord
    key(35, "p")
    speech.handle(.volatile("Hi I'm recording this with Webcam the script follows my voice in short lines"))
    wait(0.5)
    guard speech.isPaused, speech.aligner.nextWord == held, view.status?.hasPrefix("Paused") == true else { fail("P should pause at \(held), at \(speech.aligner.nextWord)") }
    snapshot(app, "teleprompter-paused-720")
    key(35, "p")
    guard !speech.isPaused, view.status == nil else { fail("P should resume") }

    // Finished state.
    speech.handle(.final(AppSettings.sampleScript))
    wait(0.6)
    guard speech.aligner.isComplete else { fail("teleprompter should complete") }
    snapshot(app, "teleprompter-done-720")
    resizeWindow(app, width: 460, height: 259)
    snapshot(app, "teleprompter-done-compact")
    resizeWindow(app, width: 720, height: 405)

    app.window.makeFirstResponder(app.scene)
    key(15, "r")
    guard speech.aligner.nextWord == 0 else { fail("R should restart, at \(speech.aligner.nextWord)") }
    key(124, String(UnicodeScalar(NSRightArrowFunctionKey)!))
    key(124, String(UnicodeScalar(NSRightArrowFunctionKey)!))
    key(123, String(UnicodeScalar(NSLeftArrowFunctionKey)!))
    guard speech.aligner.nextWord == 1 else { fail("arrows should step, at \(speech.aligner.nextWord)") }
    print("Teleprompter ok")

    checkIsland(app)
    handBackFocus()

    // Space typed into the script editor must not press the shutter; also test Clear and Paste & Start.
    app.editScript()
    wait(0.6)
    guard let pop = app.scene.window?.childWindows?.first ?? NSApp.windows.first(where: { $0.className.contains("Popover") }),
          let editor = pop.firstResponder as? NSTextView,
          let editorVC = app.scriptPopover?.contentViewController as? ScriptEditorViewController else { fail("script editor did not take focus") }
    snapshotView(editorVC.view, scale: pop.backingScaleFactor, "script-editor-popover", backdrop: NSColor(srgbRed: 0.14, green: 0.14, blue: 0.15, alpha: 1))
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

    // Clear button empties the script cleanly.
    editorVC.clearScript()
    wait(0.15)
    guard speech.aligner.isEmpty, editor.string.isEmpty else { fail("Clear should empty script") }

    // Paste & Start replaces script from clipboard, resets cursor, closes popover, keeps teleprompter active.
    let savedPasteboard = NSPasteboard.general.string(forType: .string)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString("Magnetic spotlight keeps my eyes locked on the lens.", forType: .string)
    editorVC.pasteAndStart()
    wait(0.3)
    if let savedPasteboard {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(savedPasteboard, forType: .string)
    }
    guard speech.mode == .teleprompter, speech.aligner.nextWord == 0,
          speech.aligner.words.first == "Magnetic" else { fail("Paste & Start failed") }

    // Edit from the island: the editor hangs from the island, takes typing, and holds the controls open.
    app.togglePin()
    wait(0.3)
    app.prompter.setExpanded(true)
    app.prompter.island.editButton.performClick(nil)
    wait(0.7)
    guard app.scriptPopover?.isShown == true, let islandPop = app.scriptPopover?.contentViewController?.view.window,
          islandPop.parent === app.prompter.panel, let islandEditor = islandPop.firstResponder as? NSTextView,
          app.prompter.isExpanded else { fail("island script editor did not open with focus") }
    guard islandPop.frame.maxY <= app.prompter.panel.frame.minY + 14, islandPop.sharingType == .none else {
        fail("island editor should hang below the island and stay out of captures: \(islandPop.frame)")
    }
    islandEditor.setSelectedRange(NSRange(location: 0, length: 0))
    NSApp.activate(ignoringOtherApps: true)
    islandPop.makeKeyAndOrderFront(nil)
    wait(0.2)
    guard let typed = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: islandPop.windowNumber,
                                       context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7) else { fail("x") }
    NSApp.sendEvent(typed)
    wait(0.3)
    guard speech.script.hasPrefix("xMagnetic"), speech.islandView.teleprompter?.words.first == "xMagnetic", app.started == nil else {
        fail("typing in the island editor should update the island: \(speech.script)")
    }
    app.scriptPopover?.performClose(nil)
    wait(0.9)
    print("Island editor closed, controls open:", app.prompter.isExpanded)
    speech.setScript("Magnetic spotlight keeps my eyes locked on the lens.")
    app.togglePin()
    wait(0.3)
    guard !app.prompter.isVisible, speech.view.teleprompter != nil else { fail("unpin after island edit") }
    handBackFocus()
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
    wait(0.45)
    snapshot(app, "teleprompter-live")
    guard speech.aligner.words[safe: speech.aligner.nextWord] == "Thanks" else { fail("live teleprompter did not follow the phrase") }

    // Pinned, the island shows the same live position and the window shows none.
    app.togglePin()
    wait(0.5)
    guard app.prompter.isVisible, app.prompter.panel.sharingType == .none,
          speech.islandView.lines.first?.contains(where: { $0.cursor && $0.text == "Thanks" }) == true else { fail("island did not pick up the live position") }
    snapshotView(app.prompter.island, scale: 2, "island-live", backdrop: NSColor(srgbRed: 0.30, green: 0.38, blue: 0.52, alpha: 1))
    app.togglePin()

    app.setOverlay(.off)
    guard !tapInstalled(app), view.isHidden else { fail("off should remove the audio tap") }
    print("Live speech ok")
    NSApp.terminate(nil)
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
