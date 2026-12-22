import AVFoundation
import CryptoKit

// The CLI replaces only the two hardware edges. The input goes through the
// production tap; completion is delivered after the last frame is rendered.
@MainActor
final class DigitalRun {
    let store: UserDefaults
    let model: URL
    let start = ProcessInfo.processInfo.systemUptime
    var inputs = [URL]()
    var opens = 0
    var originals = [[Data]]()
    var replies = [Data]()
    var failure: String?
    var events = [[String: Double]]()
    var onPreview: (() -> Void)?
    var onOpening: (() -> Void)?

    init(store: UserDefaults, model: URL) {
        self.store = store
        self.model = model
    }
    func hit() {
        guard !events.isEmpty else { return }
        events[events.count - 1]["cacheHits", default: 0] += 1
    }
    func mark(_ key: String) {
        guard !events.isEmpty else { return }
        events[events.count - 1][key] = ProcessInfo.processInfo.systemUptime - start
    }
    func nextInput() throws -> AVAudioFile? {
        opens += 1
        if opens > 1 { mark("reopened"); onOpening?() }
        guard opens <= inputs.count else { return nil }
        events.append([:])
        mark("listen")
        return try AVAudioFile(forReading: inputs[opens - 1])
    }
    func feed(_ file: AVAudioFile, into tap: AVAudioNodeTapBlock) throws {
        let format = file.processingFormat
        guard format.sampleRate == 24000, format.channelCount == 1, file.length < 24000 * 25,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480) else { throw VoiceError.invalid }
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: 480)
            guard buffer.frameLength > 0 else { throw VoiceError.invalid }
            tap(buffer, AVAudioTime(sampleTime: file.framePosition, atRate: format.sampleRate))
        }
    }
    func beginReply() {
        mark("llm")
        originals.append([])
        replies.append(Data())
    }
    func render(_ pcm: AVAudioPCMBuffer, lead: Double,
                played: @escaping () -> Void) throws {
        let index = replies.count - 1
        if replies[index].isEmpty {
            mark("firstPCM")
            events[index]["plannedLead"] = lead
        }
        guard let x = pcm.floatChannelData?[0] else { throw VoiceError.failed }
        let input = Data(bytesNoCopy: x, count: Int(pcm.frameLength)*4, deallocator: .none)
        originals[index].append(Data(SHA256.hash(data: input)))
        // Manual rendering consumes each segment completely. Reusing a drained
        // node can insert read-ahead silence when the next segment is cached.
        let player = SentencePlayer(offline: true)
        defer { player.stop() }
        let startOffset = replies[index].count
        try player.enqueue(pcm, played: {})
        guard let buffer = AVAudioPCMBuffer(pcmFormat: player.engine.manualRenderingFormat,
                                            frameCapacity: 4096) else { throw VoiceError.failed }
        var left = pcm.frameLength
        while left > 0 {
            let n = min(left, 4096)
            guard try player.engine.renderOffline(n, to: buffer) == .success,
                  buffer.frameLength == n, let x = buffer.floatChannelData?[0] else { throw VoiceError.failed }
            replies[index].append(Data(bytes: x, count: Int(n) * 4))
            left -= n
        }
        guard replies[index][startOffset...].elementsEqual(input) else {
            failure = "Offline render changed PCM samples"
            throw VoiceError.failed
        }
        mark("rendered")
        events[index]["segments", default: 0] += 1
        Task { @MainActor in played() }
    }

    static func save(_ pcm: AVAudioPCMBuffer, to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 24000.0,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ])
        try file.write(from: pcm)
    }
}

@MainActor
func checkQwen(_ catalog: Catalog) async throws {
    let args = CommandLine.arguments
    guard args.count >= 4, args[1] == "--e2e-qwen", WhisperMode.available else { throw VoiceError.invalid }
    var options = Array(args.dropFirst(4))
    let comparison = ["--serial", "--stream", "--previous", "--tuned"].contains(options.last ?? "") ? options.removeLast() : nil
    var mode = WhisperMode.cpu
    var fixtures: URL?
    if options.first == "--whisper" {
        guard (2...3).contains(options.count), let selected = WhisperMode(rawValue: options[1]),
              selected != .original else { throw VoiceError.invalid }
        mode = selected
        if options.count == 3 { fixtures = URL(fileURLWithPath: options[2], isDirectory: true) }
    } else if !options.isEmpty && options != ["--omlx"] && options != ["--expect-unavailable"] {
        throw VoiceError.invalid
    }
    let fm = FileManager.default
    let output = URL(fileURLWithPath: args[3], isDirectory: true)
    try fm.createDirectory(at: output, withIntermediateDirectories: false)
    let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "OpenCoach.Digital." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer {
        store.removePersistentDomain(forName: suite)
        try? fm.removeItem(at: scratch)
    }
    let model = try Engine.kokoro.pack.install(URL(fileURLWithPath: args[2]), under: scratch)
    let run = DigitalRun(store: store, model: model)
    let fixture = VoicePipe(.kokoro, directory: model)
    defer { fixture.cancel() }
    let scripts = ["Hello, my name is Alex. I love playing tennis.", "What sport did I tell you I love playing?"]
    for (i, script) in scripts.enumerated() {
        let url = output.appendingPathComponent("student-\(i+1).wav")
        if let fixtures {
            let source = fixtures.appendingPathComponent(url.lastPathComponent)
            let info = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink == false,
                  let size = info.fileSize, size < 2_000_000 else { throw VoiceError.invalid }
            try fm.copyItem(at: source, to: url)
        } else {
            var data = try await fixture.call(Data(script.utf8), voice: 11, speed: 98)
            data.append(Data(count: 2 * 24000 * 4))
            try DigitalRun.save(NativeAudio.buffer(data), to: url)
        }
        run.inputs.append(url)
    }
    fixture.cancel()
    let asr = VoicePipe(.whisper, mode: mode, traceBackend: true)
    let audio = Speech(whisper: asr, digital: run)
    audio.engines.active = [.kokoro]
    let p = Practice(catalog, store: store, audio: audio) { _,_ in throw VoiceError.invalid }
    if let comparison {
        p.useStreaming = comparison != "--serial"
        audio.cache.enabled = comparison != "--previous"
        p.qwenTemperature = 0
    }
    defer { p.stop(); audio.releaseModels() }
    p.reset(catalog.lessons[0], catalog.coaches[0], .qwen)
    if options == ["--omlx"] { p.switchHost(.omlx) }
    if options == ["--expect-unavailable"] {
        p.startContinuous()
        let limit = ProcessInfo.processInfo.systemUptime + 150
        while p.warning.isEmpty && ProcessInfo.processInfo.systemUptime < limit {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard p.warning.contains("Qwen4"), p.draft.lowercased().contains("tennis"),
              p.lines.count == 1, run.replies.isEmpty, run.opens == 1, !p.busy,
              !p.continuous, !p.recording, !p.playing, run.failure == nil else { throw VoiceError.failed }
        print("PASS: unavailable Qwen4 stops continuous mode, retains transcript, no playback")
        return
    }
    var models = [String]()
    run.onOpening = { [weak p] in models.append(p?.replyModel ?? "") }
    p.startContinuous()
    let deadline = ProcessInfo.processInfo.systemUptime + 230
    while run.opens < 3 && p.warning.isEmpty && run.failure == nil && ProcessInfo.processInfo.systemUptime < deadline {
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    print("DIGITAL", run.opens, p.lines.count, p.warning, run.failure ?? "")
    for line in p.lines { print(line.user ? "Student" : "Coach", line.text) }
    guard run.opens == 3, p.recording, !p.playing, p.continuous, p.lines.count == 5,
          models.count == 2, models.allSatisfy({ [QwenHost.canonical, p.host.model].contains($0) }),
          p.warning.isEmpty, run.failure == nil, run.replies.count == 2,
          p.lines[1].text.lowercased().contains("tennis"), p.lines[3].text.lowercased().contains("sport"),
          !p.lines[3].text.lowercased().contains("tennis"), p.target.lowercased().contains("tennis")
    else { throw VoiceError.failed }
    p.stop()
    var turns = [[String: Any]]()
    for i in 0..<2 {
        let reply = p.lines[2*i+2].text
        let user = p.lines[2*i+1].text
        let pcm = try NativeAudio.buffer(run.replies[i])
        try DigitalRun.save(pcm, to: output.appendingPathComponent("coach-\(i+1).wav"))
        let capture = Capture(rate: 24000)!
        capture.append(pcm)
        let heard = String(decoding: try await asr.call(capture.input()), as: UTF8.self)
        let score = coach_v1_score(reply, heard)
        let inputScore = coach_v1_score(scripts[i], user)
        print("TURN", i+1, models[i], inputScore, score, heard)
        guard inputScore >= 75, score >= 65, coach_v1_english(reply),
              let rendered = run.events[i]["rendered"], let reopened = run.events[i]["reopened"],
              rendered <= reopened else { throw VoiceError.failed }
        turns.append(["input": scripts[i], "transcript": user, "model": models[i], "answer": reply,
                      "readback": heard, "inputMatch": inputScore, "outputMatch": score,
                      "audioSeconds": Double(pcm.frameLength)/24000, "events": run.events[i]])
    }
    var replay = [String: Double]()
    var control = [String: Double]()
    let compareCache = comparison == "--previous" || comparison == "--tuned"
    if compareCache {
        func measureReplay() async throws -> [String: Double] {
            run.events.append([:])
            p.play(p.target)
            let limit = ProcessInfo.processInfo.systemUptime + 60
            while p.playing && run.failure == nil && ProcessInfo.processInfo.systemUptime < limit {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            guard !p.playing, run.failure == nil, run.replies.count == 3, run.opens == 3 else {
                print("Replay failed", run.failure ?? "", run.replies.count, run.opens)
                throw VoiceError.failed
            }
            let rendered = run.replies.removeLast()
            let raw = run.originals.removeLast()
            var result = run.events.removeLast()
            result["cacheBytes"] = Double(audio.cache.bytes)
            result["identicalPCM"] = raw == run.originals[1] ? 1 : 0
            result["identicalRender"] = rendered == run.replies[1] ? 1 : 0
            if audio.cache.enabled {
                let source = run.replies[1]
                result["renderByteDelta"] = Double(rendered.count - source.count)
                var peak = 0.0, energy = 0.0
                var differing = 0
                let length = min(source.count, rendered.count) / 4
                source.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
                    rendered.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                        for i in 0..<length {
                            let delta = Double(a.loadUnaligned(fromByteOffset: 4*i, as: Float.self))
                                - Double(b.loadUnaligned(fromByteOffset: 4*i, as: Float.self))
                            if delta != 0 { differing += 1 }
                            peak = max(peak, abs(delta))
                            energy += delta * delta
                        }
                    }
                }
                result["peakDifference"] = peak
                result["differentSamples"] = Double(differing)
                result["rmsDifference"] = sqrt(energy / Double(max(1, length)))
                try DigitalRun.save(NativeAudio.buffer(rendered), to: output.appendingPathComponent("replay.wav"))
            }
            let capture = Capture(rate: 24000)!
            capture.append(try NativeAudio.buffer(rendered))
            let heard = String(decoding: try await asr.call(capture.input()), as: UTF8.self)
            let score = coach_v1_score(p.target, heard)
            result["match"] = Double(score)
            print("REPLAY", result, heard)
            guard score >= 65, let total = result["segments"], total > 0 else { throw VoiceError.failed }
            if !audio.cache.enabled {
                guard result["cacheHits"] == nil else { throw VoiceError.failed }
            } else if result["cacheHits"] == total {
                guard raw == run.originals[1], rendered == run.replies[1] else { throw VoiceError.failed }
            }
            return result
        }
        replay = try await measureReplay()
        if comparison == "--tuned" {
            audio.cache.enabled = false
            control = try await measureReplay()
            audio.cache.enabled = true
        }
    }
    p.complete()
    let restored = Practice(catalog, store: store)
    guard restored.done.contains(catalog.lessons[0].id), restored.unlocked(catalog.lessons[1]) else { throw VoiceError.failed }
    p.draft = "Please teach me how to introduce myself in English."
    p.submit()
    try await Task.sleep(nanoseconds: 30_000_000)
    guard p.busy else { throw VoiceError.failed }
    p.stop()
    try await Task.sleep(nanoseconds: 1_000_000_000)
    guard !p.playing, !p.busy, !p.recording, run.opens == 3, run.replies.count == 2,
          p.lines.count == 5 else { throw VoiceError.failed }
    var cancelledPreview = false
    if comparison == "--stream" || compareCache {
        p.reset(catalog.lessons[0], catalog.coaches[0], .qwen)
        guard audio.cache.bytes == 0 else { throw VoiceError.failed }
        p.draft = turns[0]["transcript"] as? String ?? ""
        run.onPreview = { [weak p] in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 10_000_000)
                guard let p, p.busy else { return }
                p.stop()
                cancelledPreview = true
            }
        }
        p.submit()
        let limit = ProcessInfo.processInfo.systemUptime + 30
        while p.busy && ProcessInfo.processInfo.systemUptime < limit {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        guard cancelledPreview, audio.cache.bytes == 0, !p.playing, !p.busy, !p.recording, p.lines.count == 1,
              run.replies.count == 2, run.opens == 3 else { throw VoiceError.failed }
    }
    let report: [String: Any] = ["replay": replay, "sameTextControl": control, "cancelledPreview": cancelledPreview, "turns": turns, "input": fixtures == nil ? "Kokoro Adam WAV" : "fixed WAV",
        "pipeline": comparison ?? "default", "uptimeOrigin": run.start, "backend": mode.rawValue, "asr": "Whisper Tiny.en Q8 " + mode.title,
        "tts": "Kokoro Heart", "render": "AVAudioEngine offline", "opens": run.opens,
        "cancelledWithoutPlayback": true, "restoredProgress": true]
    try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        .write(to: output.appendingPathComponent("report.json"), options: .atomic)
    print("PASS: digital Qwen4 conversation, context, rendered audio, reopen, progress, cancellation")
}
