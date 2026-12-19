import Foundation

@MainActor
func selfTest(_ data: Catalog) async {
    let suite = "OpenCoach.Test." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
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
    print("PASS: packaged catalog, Rust scoring, unlock, persistence, language repair, cancellation")
}

@MainActor
func checkModel(_ data: Catalog) async throws {
    guard LocalModel.available else { print("SKIP: Apple Foundation Models unavailable"); return }
    let p = Practice(data)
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
    let known = String(decoding: try await w.call(capture.input()), as: UTF8.self)
    guard known.lowercased().contains("after early nightfall") else { throw VoiceError.failed }
    print("PASS: Whisper reference audio")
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
