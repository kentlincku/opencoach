import Foundation

@MainActor
func selfTest(_ data: Catalog) async {
    let suite = "OpenCoach.Test." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    for host in QwenHost.allCases {
        func accepted(_ model: String, _ reason: String, _ content: String) -> Bool {
            let response: [String: Any] = ["model": model, "choices": [
                ["finish_reason": reason, "message": ["role": "assistant", "content": content]]
            ]]
            let bytes = try! JSONSerialization.data(withJSONObject: response)
            return (try? host.validate(bytes)) != nil
        }
        precondition(accepted(host.model, "stop", "Hi!"))
        precondition(accepted(QwenHost.canonical, "stop", "Hi!"))
        precondition(!accepted("other", "stop", "Hi!"))
        precondition(!accepted(host.model, "length", "Truncated"))
        for text in ["  ", "<think>hidden</think>Hi", String(repeating: "x", count: 2401)] {
            precondition(!accepted(host.model, "stop", text))
        }
    }
    print("PASS: Qwen4 response identity, completion, content and bounds")
    precondition(SpeechSegments.confirmed("Hello Dr. B", after: 0) == nil)
    precondition(SpeechSegments.confirmed("I paid 3.50 today! N", after: 0) == "I paid 3.50 today!")
    precondition(SpeechSegments.confirmed("Hi! N", after: 1) == nil)
    func event(_ delta: String, _ reason: String = "null", _ id: String = "one") -> String {
        "data: {\"id\":\"\(id)\",\"model\":\"\(QwenHost.canonical)\",\"choices\":[{\"index\":0,\"delta\":{\(delta)},\"finish_reason\":\(reason)}]}\r\n\r\n"
    }
    let begin = event(#""role":"assistant","content":"Hello!""#)
    let next = event(#""content":" Nice to meet you.""#)
    let finish = event("", #""stop""#) + "data: [DONE]\n\n"
    func replay(_ source: String) throws -> [String] {
        var stream = QwenEvents(host: .splash)
        var emitted = [String]()
        for b in source.utf8 {
            if let prefix = try stream.push(b) { emitted.append(prefix) }
        }
        _ = try stream.result()
        return emitted
    }
    precondition((try? replay(begin + next + finish)) == ["Hello!"])
    for invalid in [begin + next, begin + "data: [DONE]\n", begin + next + event("", #""length""#) + finish,
                    begin + event("", "null", "two") + finish, begin + next + finish + next,
                    begin + event(#""content":"<thi""#) + event(#""content":"nk>""#) + finish,
                    begin.replacingOccurrences(of: QwenHost.canonical, with: "wrong") + finish] {
        precondition((try? replay(invalid)) == nil)
    }
    print("PASS: streamed boundaries, identity, truncation, completion and split think tags")
    precondition(SpeechSegments.confirmed("Really? I", after: 0) == "Really?")
    precondition(SpeechSegments.confirmed("Really?", after: 0) == nil)
    precondition(SpeechSegments.confirmed("Dr.", after: 0) == nil)
    let cache = VoiceCache(limit: 8)
    let a = VoiceCache.Key("Hello!", 3, 100)
    let b = VoiceCache.Key("Hello!", 2, 100)
    let c = VoiceCache.Key("Hello!", 3, 95)
    let pcm = Data([1,2,3,4])
    cache.insert(pcm, for: a, generation: 0)
    precondition(cache.lookup(b) == nil && cache.lookup(c) == nil)
    precondition(cache.lookup(.init("Hello?", 3, 100)) == nil)
    cache.insert(pcm, for: b, generation: 0)
    precondition(cache.lookup(a) == pcm)
    cache.insert(pcm, for: c, generation: 0)
    precondition(cache.lookup(b) == nil && cache.bytes == 8)
    cache.setPressure(true)
    cache.insert(pcm, for: a, generation: cache.generation)
    precondition(cache.bytes == 0)
    cache.setPressure(false)
    cache.insert(pcm, for: a, generation: 0)
    cache.insert(Data(count: 9), for: a, generation: cache.generation)
    precondition(cache.bytes == 0)
    print("PASS: sentence confirmation, voice cache identity, LRU, pressure, stale writes and size cap")
    var attempts = 0
    let p = Practice(data, store: store) { instructions, prompt in
        precondition(instructions.contains(data.coaches[1].name))
        precondition(prompt.contains("Hello"))
        attempts += 1
        return attempts == 1 ? "中文" : "How are you?"
    }
    precondition(data.coaches.count == 8 && data.lessons.count == 7)
    precondition(!p.unlocked(data.lessons[1]))
    p.draft = p.target
    p.submit()
    precondition(p.score == 100)
    p.complete()
    precondition(p.unlocked(data.lessons[1]))
    let restored = Practice(data, store: store)
    precondition(restored.lesson.id == data.lessons[1].id)
    p.reset(data.lessons[1], data.coaches[1], .chat)
    p.readAloud = false
    p.draft = "Hello"
    p.submit()
    await p.waitForTurn()
    precondition(attempts == 2 && p.lines.count == 3 && p.target == "How are you?")
    p.draft = "Hello"
    p.submit()
    p.reset(data.lessons[0], data.coaches[0], .repeatLine)
    await Task.yield()
    precondition(p.lines.count == 1 && !p.busy)
    var detector = Endpoint()
    for _ in 0..<25 { precondition(!detector.push(rms: 0.001, seconds: 0.1)) }
    for _ in 0..<3 { precondition(!detector.push(rms: 0.03, seconds: 0.1)) }
    for _ in 0..<11 { precondition(!detector.push(rms: 0.001, seconds: 0.1)) }
    precondition(!detector.push(rms: 0.05, seconds: 0.1))
    precondition(detector.push(rms: 0.001, seconds: 1.21))
    precondition(!detector.push(rms: 0.001, seconds: 1.21))
    for _ in 0..<100 {
        var copy = Library(catalog: data, completed: [data.lessons[0].id])
        copy.catalog.coaches[0].name = "New coach"
        copy.catalog.lessons[1].title = "Updated"
        guard let encoded = try? JSONEncoder().encode(copy),
              let saved = try? JSONDecoder().decode(Library.self, from: encoded) else { fatalError("encoding") }
        do { try p.apply(saved) } catch { fatalError("backup validation") }
        copy.catalog.lessons.append(data.lessons[0])
        precondition((try? p.apply(copy)) == nil && p.catalog.coaches[0].name == "New coach")
        copy = saved
        copy.version = 99
        precondition((try? p.apply(copy)) == nil)
    }
    let reopened = Practice(data, store: store)
    precondition(reopened.catalog.lessons[1].title == "Updated" && reopened.done.count == 1)
    precondition(!reopened.continuous)
    precondition(VoicePipe.retention(0) < VoicePipe.retention(1) && VoicePipe.retention(2) < 60)
    let models = Engines(store: store)
    models.ready = [.base, .small, .kokoro]
    models.choose(.base, true)
    models.choose(.kokoro, true)
    models.choose(.turbo, true)
    precondition(models.active == [.base, .kokoro] && models.mode == .original)
    models.choose(.small, true)
    precondition(models.active == [.small, .kokoro] && !store.bool(forKey: "base"))
    models.choose(.small, false)
    precondition(models.active == [.kokoro])
    print("PASS: exclusive ASR, unavailable model refused, independent TTS")
    let probe = TurnProbe()
    let loop = Practice(data, store: store, audio: probe) { _, _ in "Tell me more." }
    loop.hasModel = true
    loop.reset(data.lessons[0], data.coaches[0], .chat)
    loop.startContinuous()
    for turn in 1...100 {
        precondition(loop.recording && probe.starts == turn)
        probe.input?("Hello", true, nil)
        await loop.waitForTurn()
        precondition(loop.playing && !loop.recording && probe.starts == turn && probe.warms == turn)
        let played = probe.output
        if turn == 100 { loop.stop() }
        played?()
        played?()
    }
    precondition(!loop.continuous && !loop.recording && probe.starts == 100)
    loop.startContinuous()
    probe.input?("", true, "denied")
    precondition(!loop.continuous && !loop.recording && loop.warning == "denied")
    loop.shadowReply()
    precondition(loop.mode == .repeatLine && loop.target == "Tell me more.")
    print("PASS: 100 simulated hands-free turns, playback barrier, stop, error and shadowing")
    print("PASS: endpoint, backup replay, invalid backup, reopen and idle policy")
    print("PASS: packaged catalog, Rust scoring, unlock, persistence, language repair, cancellation")
}

@MainActor
func checkModel(_ data: Catalog) async throws {
    guard LocalModel.available else { print("SKIP: Apple Foundation Models unavailable"); return }
    let suite = "OpenCoach.ModelTest." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    let p = Practice(data, store: store)
    p.reset(data.lessons[0], data.coaches[0], .chat)
    p.readAloud = false
    p.draft = "Hello, I am Alex. I enjoy swimming."
    p.submit()
    await p.waitForTurn()
    guard p.lines.count == 3, p.warning.isEmpty, coach_v1_english(p.target) else {
        throw CocoaError(.featureUnsupported)
    }
    print("PASS: local Apple model returned an English turn")
}

import AVFoundation

@MainActor
func checkVoice(_ data: Catalog) async throws {
    guard let index = CommandLine.arguments.firstIndex(of: "--check-voice"),
          CommandLine.arguments.count == index + 3 else { throw VoiceError.invalid }
    let folder = URL(fileURLWithPath: CommandLine.arguments[index + 1])
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let asr = Engine.whisper.pack, tts = Engine.kokoro.pack
    let a = try asr.install(folder.appendingPathComponent(asr.folder + ".tbz"), under: scratch)
    let b = try tts.install(folder.appendingPathComponent(tts.folder + ".tbz"), under: scratch)
    let w = VoicePipe(.whisper, directory: a), k = VoicePipe(.kokoro, directory: b)
    defer { w.cancel(); k.cancel() }
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: CommandLine.arguments[index + 2]))
    let sample = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: sample)
    let capture = Capture(rate: sample.format.sampleRate)!
    capture.append(sample)
    let speech = Speech(whisper: w)
    speech.beginCapture(capture)
    guard let abandoned = await w.statusForCheck() else { throw VoiceError.failed }
    speech.stop()
    guard await w.statusForCheck() == nil else { throw VoiceError.failed }
    let known = String(decoding: try await w.call(capture.input()), as: UTF8.self)
    guard known.lowercased().contains("after early nightfall") else { throw VoiceError.failed }
    guard let replacement = await w.statusForCheck(), replacement != abandoned else { throw VoiceError.failed }
    print("PASS: capture stop reaped prewarm; new Whisper process recognized reference audio")
    for e in [Engine.base, .small, .turbo] {
        let archive = folder.appendingPathComponent(e.pack.folder + ".tbz")
        if !FileManager.default.fileExists(atPath: archive.path) {
            print("SKIP: missing", e.label)
            continue
        }
        let path = try e.pack.install(archive, under: scratch)
        let pipe = VoicePipe(e, directory: path)
        defer { pipe.cancel() }
        let result = String(decoding: try await pipe.call(capture.input()), as: UTF8.self)
        let score = coach_v1_score(known, result)
        print("Whisper", e.label, "match", score, result)
        guard score >= 75 else { throw VoiceError.failed }
        pipe.releaseIdle()
        guard await pipe.statusForCheck() == nil else { throw VoiceError.failed }
    }
    if WhisperMode.available {
        for mode in WhisperMode.allCases where mode != .original {
            let pipe = VoicePipe(.whisper, mode: mode)
            defer { pipe.cancel() }
            pipe.prepare()
            for _ in 0..<2 {
                let value = try await pipe.call(capture.input())
                let text = String(decoding: value, as: UTF8.self)
                guard text.lowercased().contains("after early nightfall") else { throw VoiceError.failed }
            }
            print("PASS: bundled Whisper", mode.rawValue)
        }
    }
    k.prepare()
    guard let warm = await k.statusForCheck() else { throw VoiceError.failed }
    let sampleText = Data("Hello there.".utf8)
    _ = try NativeAudio.buffer(try await k.call(sampleText, voice: 3))
    guard await k.statusForCheck() == warm else { throw VoiceError.failed }
    guard await k.statusForCheck(pressure: true) == nil else { throw VoiceError.failed }
    k.prepare()
    guard await k.statusForCheck() == nil else { throw VoiceError.failed }
    _ = await k.statusForCheck(pressure: false)
    k.prepare()
    k.cancel()
    guard await k.statusForCheck() == nil else { throw VoiceError.failed }
    k.prepare()
    guard await k.statusForCheck() != nil else { throw VoiceError.failed }
    try await Task.sleep(nanoseconds: 16_000_000_000)
    guard await k.statusForCheck() == nil else { throw VoiceError.failed }
    print("PASS: prewarm, same process reuse, pressure, cancellation and idle exit")
    let sentence = "Hello, my name is Alex. I would like a cup of coffee please."
    for coach in data.coaches {
        let voice = NativeAudio.ids[coach.id]!
        let buffer = try NativeAudio.buffer(try await k.call(Data(sentence.utf8), voice: voice,
                                                              speed: UInt32((coach.rate * 100).rounded())))
        let audio = Capture(rate: buffer.format.sampleRate)!
        audio.append(buffer)
        let result = String(decoding: try await w.call(audio.input()), as: UTF8.self)
        let score = coach_v1_score(sentence, result)
        print("Round trip", coach.name, score, result)
        guard score >= 75 else { throw VoiceError.failed }
    }
    try Data("broken".utf8).write(to: b.appendingPathComponent("voices.bin"))
    do {
        try tts.verify(b)
        throw VoiceError.failed
    } catch VoiceError.invalid { print("PASS: rejects altered voices.bin") }
}

@MainActor
private final class TurnProbe: PracticeAudio {
    let engines = Engines()
    var capturing = false
    var starts = 0
    var warms = 0
    var input: ((String, Bool, String?) -> Void)?
    var output: (() -> Void)?
    func stop() { capturing = false }
    func finish() {}
    func releaseModels() {}
    func warmVoice() { warms += 1 }
    func discardWarmup() {}
    func listen(autoFinish: Bool, prepareReply: Bool, _ callback: @escaping (String, Bool, String?) -> Void) {
        precondition(autoFinish)
        starts += 1
        capturing = true
        input = callback
    }
    func play(_ text: String, coach: Coach, ended: @escaping () -> Void) {
        precondition(!capturing)
        output = ended
    }
}
