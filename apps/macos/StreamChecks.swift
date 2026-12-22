import AVFoundation

@MainActor
func checkQueue() async throws {
    let split = SpeechSegments.split
    precondition(split("Dr. Lee paid $3.14. Is that right? Yes!") ==
        ["Dr. Lee paid $3.14.", "Is that right?", "Yes!"])
    precondition(split("Try e.g. tea at 8:30 a.m. Then ask, “How much?”") ==
        ["Try e.g. tea at 8:30 a.m.", "Then ask, “How much?”"])
    let long = Array(repeating: "word", count: 47).joined(separator: " ")
    let pieces = split(long)
    precondition(pieces.joined(separator: " ") == long && pieces.allSatisfy { $0.split(separator:" ").count <= 14 })
    precondition(split("   ").isEmpty && split("Continue") == ["Continue"])

    let pcm = try NativeAudio.buffer([Float](repeating: 0.125, count: 2400).withUnsafeBytes { Data($0) })
    let text = "First sentence. Second sentence! Third sentence?"
    var rendered = [String]()
    var callbacks = [() -> Void]()
    var endings = [String?]()
    var broken = false
    func makeStream() -> KokoroStream {
        KokoroStream(text, synthesize: { part in
            rendered.append(part)
            if broken && rendered.count == 2 { throw VoiceError.failed }
            return pcm
        }, enqueue: { _, _, done in callbacks.append(done) },
           finished: { endings.append($0) })
    }
    func wait(_ ready: () -> Bool) async throws {
        for _ in 0..<500 {
            if ready() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw VoiceError.failed
    }
    let stream = makeStream()
    stream.pump()
    try await wait { callbacks.count >= 2 }
    precondition(rendered.count == 2 && endings.isEmpty)
    callbacks[0]()
    callbacks[0]() // A duplicate completion must not free another slot.
    try await wait { callbacks.count == 3 }
    precondition(rendered == split(text))
    callbacks[1]()
    precondition(endings.isEmpty)
    callbacks[2]()
    precondition(endings.count == 1 && endings[0] == nil)

    broken = true
    rendered.removeAll()
    callbacks.removeAll()
    endings.removeAll()
    let fallback = makeStream()
    fallback.pump()
    try await wait { rendered.count == 2 }
    precondition(endings.isEmpty)
    callbacks[0]()
    try await wait { endings.count == 1 }
    precondition(endings[0] == "Second sentence! Third sentence?")

    var resume: CheckedContinuation<AVAudioPCMBuffer, Never>?
    let cancelled = KokoroStream(text, synthesize: { _ in
        await withCheckedContinuation { resume = $0 }
    }, enqueue: { _, _, _ in preconditionFailure("cancelled PCM") },
       finished: { _ in preconditionFailure("cancelled completion") })
    cancelled.pump()
    try await wait { resume != nil }
    cancelled.stop()
    resume?.resume(returning: pcm)
    await Task.yield()
    broken = false
    callbacks.removeAll()
    rendered.removeAll()
    let late = makeStream()
    late.pump()
    try await wait { callbacks.count == 2 }
    late.stop()
    callbacks.forEach { $0() }
    precondition(endings.count == 1 && rendered.count == 2)
    var fast = PlaybackBudget()
    let immediate = fast.record(cost: 0.3, duration: 2, words: 6, now: 0, first: true, more: true)
    precondition(immediate == 0 && !fast.allows(count: 2, words: 6, now: 0))
    var single = PlaybackBudget()
    let solo = single.record(cost: 3, duration: 2, words: 6, now: 0, first: true, more: false)
    precondition(solo == 0)

    var time = 0.0
    var leads = [Double]()
    func delayed(fail: Bool, pause: Bool = false) -> KokoroStream {
        time = 0
        callbacks.removeAll()
        leads.removeAll()
        endings.removeAll()
        return KokoroStream(text + " Fourth sentence.", clock: { time }, synthesize: { _ in
            if pause && leads.count == 2 {
                return await withCheckedContinuation { resume = $0 }
            }
            time += 0.17
            if fail && leads.count == 1 { throw VoiceError.failed }
            return pcm
        }, enqueue: { _, lead, done in
            leads.append(lead)
            callbacks.append(done)
        }, finished: { endings.append($0) })
    }
    let slow = delayed(fail: false)
    slow.pump()
    try await wait { leads.count >= 3 }
    precondition(leads == [0.25, 0, 0])
    slow.stop()
    callbacks.forEach { $0() }
    precondition(endings.isEmpty)
    resume = nil
    let earlyStop = delayed(fail: false, pause: true)
    earlyStop.pump()
    try await wait { resume != nil }
    precondition(leads == [0.25, 0] && time < 0.17 + leads[0])
    earlyStop.stop()
    resume?.resume(returning: pcm)
    callbacks.forEach { $0() }
    await Task.yield()
    precondition(endings.isEmpty && leads.count == 2)
    let partial = delayed(fail: true)
    partial.pump()
    try await wait { time >= 0.33 }
    precondition(endings.isEmpty && leads == [0.25])
    callbacks[0]()
    precondition(endings == ["Second sentence! Third sentence? Fourth sentence."])
    print("PASS: adaptive limit, startup cap, single sentence, stop and fallback during lead")
    print("PASS: segmentation, bounded prefetch, drain, failure suffix, cancellation, late playback")
}

// Render silently through the same graph and verify the join with distinguishable buffers.
@MainActor
func checkOfflinePlayer() throws {
    let output = SentencePlayer(offline: true)
    defer { output.stop() }
    for value: Float in [0.125, -0.125] {
        let data = [Float](repeating: value, count: 1200).withUnsafeBytes { Data($0) }
        try output.enqueue(NativeAudio.buffer(data), played: {})
    }
    let pcm = AVAudioPCMBuffer(pcmFormat: output.engine.manualRenderingFormat, frameCapacity: 2400)!
    guard try output.engine.renderOffline(2400, to: pcm) == .success,
          pcm.frameLength == 2400, let mono = pcm.floatChannelData?[0],
          mono[1199] > 0.01, mono[1200] < -0.01 else { throw VoiceError.failed }
    print("PASS: offline AVAudioEngine rendered 2400 frames with adjacent segments")
}

@MainActor
func checkStreaming() async throws {
    try checkOfflinePlayer()
    guard let arg = CommandLine.arguments.last, arg.hasSuffix(".tbz") else { throw VoiceError.invalid }
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let dir = try Engine.kokoro.pack.install(URL(fileURLWithPath: arg), under: scratch)
    let pipe = VoicePipe(.kokoro, directory: dir)
    defer { pipe.cancel() }
    let text = "Let's practice ordering a cup of coffee. What kind of coffee would you like? Would you like some milk or sugar?"
    func synth(_ part: String) async throws -> AVAudioPCMBuffer {
        try NativeAudio.buffer(try await pipe.call(Data(part.utf8), voice: 3, speed: 98))
    }
    _ = try await synth("Ready to practice?")
    let now = { ProcessInfo.processInfo.systemUptime }
    for round in 1...3 {
        for adaptive in (round == 2 ? [true, false] : [false, true]) {
            let start = now()
            var queued = 0
            var peak = 0
            var onset = 0.0
            var due = 0.0
            var gap = 0.0
            var times = [Double]()
            var durations = [Double]()
            var finished = false
            var fallback = false
            let stream = KokoroStream(text, adaptive: adaptive, synthesize: synth, enqueue: { buffer, lead, played in
                let ready = now() - start
                let duration = Double(buffer.frameLength) / 24000
                if times.isEmpty {
                    onset = ready + lead
                    due = onset
                } else { gap += max(0, ready - due) }
                let bytes = Int(buffer.frameLength) * MemoryLayout<Float>.size
                queued += bytes
                peak = max(peak, queued)
                times.append(ready)
                durations.append(duration)
                due = max(due, ready) + duration
                let delay = due - ready
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
                    queued -= bytes
                    played()
                }
            }, finished: { suffix in
                fallback = suffix != nil
                finished = true
            })
            stream.pump()
            while !finished && now() - start < 90 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            guard finished, !fallback, times.count == 3 else {
                stream.stop()
                throw VoiceError.failed
            }
            print(adaptive ? "ADAPT" : "FIXED", round, "ready", times, "duration", durations,
                  "onset", onset, "predictedGap", gap, "peakBytes", peak)
        }
    }
}
