import AVFoundation
import Speech

private func monitoredTap(_ monitor: InputMonitor?, _ process: @escaping (AVAudioPCMBuffer) -> Void,
                          _ finish: @escaping () -> Void) -> AVAudioNodeTapBlock {
    { buffer, _ in
        process(buffer)
        if monitor?.ended(buffer) == true { DispatchQueue.main.async(execute: finish) }
    }
}
private func feed(_ request: SFSpeechAudioBufferRecognitionRequest, _ monitor: InputMonitor?,
                  _ finish: @escaping () -> Void) -> AVAudioNodeTapBlock {
    monitoredTap(monitor, { request.append($0) }, finish)
}
private func captureTap(_ capture: Capture, _ monitor: InputMonitor?,
                        _ finish: @escaping () -> Void) -> AVAudioNodeTapBlock {
    monitoredTap(monitor, { capture.append($0) }, finish)
}

// One turn only. VoicePipe serializes inference; at most two segments can be
// speculative. No buffer reaches a player before the final response is accepted.
@MainActor
private final class Preview {
    let voice, speed: UInt32
    var parts = [String]()
    var jobs = [Task<Data, Error>]()
    init(_ voice: UInt32, _ speed: UInt32) { self.voice = voice; self.speed = speed }
    func cancel() { for job in jobs { job.cancel() } }
}

@MainActor
final class Speech: NSObject, AVSpeechSynthesizerDelegate {
    let engines: Engines
    private let digital: DigitalRun?
    private var whisper: VoicePipe
    private var currentEngine = Engine.whisper
    private var currentMode = WhisperMode.original
    private let kokoro: VoicePipe
    private var monitor: InputMonitor?
    private var capture: Capture?
    private var prepareAtEndpoint = false
    private var warmingDuringASR = false
    let cache = VoiceCache()
    private var preview: Preview?
    private var playingPreview: Preview?
    func previewVoice(_ text: String, coach: Coach) {
        guard engines.active.contains(.kokoro),
              let sid = NativeAudio.ids[coach.voiceID ?? coach.id] else { return }
        let batch = preview ?? Preview(sid, UInt32((coach.rate * 100).rounded()))
        preview = batch
        let parts = SpeechSegments.split(text)
        guard parts.starts(with: batch.parts) else { return }
        for part in parts.prefix(2).dropFirst(batch.parts.count) {
            let first = batch.parts.isEmpty
            let prior = batch.jobs.last
            let speed = batch.speed
            batch.parts.append(part)
            batch.jobs.append(Task { [kokoro, digital, cache] in
                if let prior { _ = try await prior.value }
                try Task.checkCancellation()
                if first {
                    digital?.mark("previewStart")
                    digital?.onPreview?()
                }
                let key = VoiceCache.Key(part, sid, speed)
                let pcm: Data
                if let hit = cache.lookup(key) {
                    pcm = hit
                    digital?.hit()
                } else {
                    pcm = try await kokoro.call(key.text, voice: sid, speed: speed)
                }
                try Task.checkCancellation()
                if first { digital?.mark("previewPCM") }
                return pcm
            })
        }
    }
    private func dropPreview() {
        guard let batch = preview else { return }
        preview = nil
        batch.cancel()
        kokoro.cancel()
    }
    func warmVoice() {
        if engines.active.contains(.kokoro) { kokoro.prepare() }
    }
    func releaseModels() {
        cache.clear()
        whisper.cancel()
        kokoro.cancel()
    }
    func discardWarmup() { dropPreview(); kokoro.releaseIdle() }
    init(whisper: VoicePipe = VoicePipe(.whisper), digital: DigitalRun? = nil) {
        self.digital = digital
        engines = Engines(store: digital?.store ?? .standard)
        kokoro = VoicePipe(.kokoro, directory: digital?.model, traceBackend: digital != nil)
        self.whisper = whisper
        super.init()
        engines.onChange = { [weak self] engine in
            guard let self else { return }
            if engine == .kokoro { self.cache.clear() }
            if engine == .kokoro && self.stream == nil { self.dropPreview(); self.kokoro.cancel() }
            if engine != .kokoro && self.work == nil && !self.capturing { self.whisper.cancel() }
        }
    }
    private var work: Task<Void, Never>?
    private var playback: SentencePlayer?
    private var stream: KokoroStream?
    var capturing: Bool { engine != nil }
    private var engine: AVAudioEngine?
    private var recognizer: SFSpeechRecognizer?
    private var recognition: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var timeout: Task<Void, Never>?
    private var epoch = UUID()
    private var received: ((String, Bool, String?) -> Void)?
    private lazy var synth: AVSpeechSynthesizer = {
        let s = AVSpeechSynthesizer()
        s.delegate = self
        return s
    }()
    private var utterance: AVSpeechUtterance?
    private var ended: (() -> Void)?

    func play(_ text: String, coach: Coach, ended: @escaping () -> Void) {
        let prepared = preview
        preview = nil
        stop()
        self.ended = ended
        guard coach_v1_english(text) else {
            self.ended = nil
            ended()
            return
        }
        guard engines.active.contains(.kokoro), let sid = NativeAudio.ids[coach.voiceID ?? coach.id] else {
            systemPlay(text, coach)
            return
        }
        let id = epoch
        let digital = self.digital
        digital?.beginReply()
        let player = digital == nil ? SentencePlayer() : nil
        playback = player
        let speed = UInt32((coach.rate * 100).rounded())
        var jobs = [Task<Data, Error>]()
        if let prepared, prepared.voice == sid, prepared.speed == speed,
           SpeechSegments.split(text).starts(with: prepared.parts) {
            playingPreview = prepared
            jobs = prepared.jobs
            digital?.mark("previewAccepted")
        } else { prepared?.cancel() }
        var firstJob = true
        let generation = cache.generation
        stream = KokoroStream(text, synthesize: { [kokoro, cache] part in
            let key = VoiceCache.Key(part, sid, speed)
            if !jobs.isEmpty {
                let job = jobs.removeFirst()
                let first = firstJob
                firstJob = false
                if let pcm = try? await job.value {
                    try Task.checkCancellation()
                    let audio = try NativeAudio.buffer(pcm)
                    cache.insert(pcm, for: key, generation: generation)
                    if first { digital?.mark("previewUsed") }
                    return audio
                }
            }
            try Task.checkCancellation()
            if let hit = cache.lookup(key) {
                digital?.hit()
                return try NativeAudio.buffer(hit)
            }
            let data = try await kokoro.call(key.text, voice: sid, speed: speed)
            try Task.checkCancellation()
            let audio = try NativeAudio.buffer(data)
            cache.insert(data, for: key, generation: generation)
            return audio
        }, enqueue: { pcm, lead, played in
            if let digital {
                try digital.render(pcm, lead: lead, played: played)
            } else {
                guard let player else { throw VoiceError.failed }
                try player.enqueue(pcm, lead: lead, played: played)
            }
        }, finished: { [weak self] remaining in
            guard let self, self.epoch == id else { return }
            self.playback?.stop()
            self.playback = nil
            self.stream = nil
            self.playingPreview = nil
            if let remaining {
                self.engines.message = "Kokoro 合成中斷，剩餘內容改用系統語音。"
                self.systemPlay(remaining, coach)
            } else {
                let notify = self.ended
                self.ended = nil
                notify?()
            }
        })
        stream?.pump()
    }

    private func systemPlay(_ text: String, _ coach: Coach) {
        if let digital { digital.failure = "unexpected system voice fallback"; return }
        let u = AVSpeechUtterance(string: text)
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        u.voice = coach.names.lazy.compactMap { name in voices.first { $0.name == name } }.first
            ?? AVSpeechSynthesisVoice(language: "en-US")
        u.rate = AVSpeechUtteranceDefaultSpeechRate * coach.rate
        u.pitchMultiplier = coach.pitch
        utterance = u
        synth.speak(u)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish item: AVSpeechUtterance) {
        Task { @MainActor in
            guard item === self.utterance else { return }
            self.utterance = nil
            let callback = self.ended
            self.ended = nil
            callback?()
        }
    }

    func beginCapture(_ capture: Capture) {
        self.capture = capture
        whisper.prepare()
    }

    func listen(autoFinish: Bool, prepareReply: Bool, _ callback: @escaping (String, Bool, String?) -> Void) {
        stop()
        prepareAtEndpoint = prepareReply
        received = callback
        let id = epoch
        let detector = autoFinish ? InputMonitor() : nil
        monitor = detector
        let endpoint: () -> Void = { [weak self] in
            guard let self, self.epoch == id else { return }
            self.finish()
        }
        if let digital {
            do {
                guard let file = try digital.nextInput() else { return }
                guard let capture = Capture(rate: file.processingFormat.sampleRate), let detector else {
                    throw VoiceError.invalid
                }
                beginCapture(capture)
                let tap = captureTap(capture, detector, endpoint)
                try digital.feed(file, into: tap)
            } catch { fail("數位測試輸入失敗") }
            return
        }
        Task { [self] in
            let mode = engines.mode
            let selected = mode == .original ? engines.recognizer : .whisper
            if let selected {
                let mic = await AVCaptureDevice.requestAccess(for: .audio)
                guard id == epoch else { return }
                guard mic else { fail("請允許麥克風或改用文字。"); return }
                if currentMode != mode || currentEngine != selected {
                    whisper.cancel()
                    currentMode = mode
                    currentEngine = selected
                    whisper = VoicePipe(selected, mode: mode)
                }
                let engine = AVAudioEngine()
                let node = engine.inputNode
                let f = node.outputFormat(forBus: 0)
                guard f.channelCount > 0, let capture = Capture(rate: f.sampleRate) else {
                    fail("沒有可用的輸入裝置。"); return
                }
                beginCapture(capture)
                self.engine = engine
                node.installTap(onBus: 0, bufferSize: 1024, format: f, block: captureTap(capture, detector, endpoint))
                do { try engine.start() } catch { fail("無法開始錄音。"); return }
                timeout = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
                    self?.finish()
                }
                return
            }
            let allowed = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
            }
            guard id == epoch else { return }
            guard allowed else { fail("請在系統設定允許語音辨識，或改用文字。"); return }
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
                  recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
                fail("此裝置暫時無法離線辨識美式英文，請改用文字。"); return
            }
            let mic = await AVCaptureDevice.requestAccess(for: .audio)
            guard id == epoch else { return }
            guard mic else { fail("請在系統設定允許麥克風，或改用文字。"); return }
            self.recognizer = recognizer
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else { fail("沒有可用的麥克風。"); return }
            let r = SFSpeechAudioBufferRecognitionRequest()
            r.requiresOnDeviceRecognition = true
            r.shouldReportPartialResults = true
            request = r
            self.engine = engine
            input.installTap(onBus: 0, bufferSize: 1024, format: format, block: feed(r, detector, endpoint))
            recognition = recognizer.recognitionTask(with: r) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString ?? ""
                let final = result?.isFinal == true
                DispatchQueue.main.async {
                    guard let self, self.epoch == id else { return }
                    if final && self.monitor?.heard == false {
                        self.fail("未偵測到說話，請重新錄音或改用文字。")
                    } else if final && !text.isEmpty {
                        let send = self.received
                        self.stop()
                        send?(text, true, nil)
                    } else if error != nil || final {
                        self.fail("未取得完整的裝置端辨識結果，可修正文字後送出。")
                    } else {
                        self.received?(text, false, nil)
                    }
                }
            }
            do { try engine.start() } catch { fail("無法啟動錄音，請確認輸入裝置。"); return }
            timeout = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
                self?.finish()
            }
        }
    }

    func finish() {
        guard engine != nil || (digital != nil && capture != nil) else { return }
        digital?.mark("endpoint")
        closeInput()
        if let monitor, !monitor.heard { fail("未偵測到說話，請重新錄音或改用文字。"); return }
        timeout?.cancel()
        if let capture {
            // Wait for a completed utterance. Start no model while the user
            // is silent or still deciding whether to grant microphone access.
            if prepareAtEndpoint && engines.active.contains(.kokoro) {
                warmingDuringASR = true
                digital?.mark("warmup")
                warmVoice()
            }
            self.capture = nil
            let id = epoch
            work = Task {
                do {
                    let input = try await Task.detached { try capture.input() }.value
                    guard epoch == id else { return }
                    let output: Data
                    do {
                        output = try await whisper.call(input)
                    } catch {
                        guard digital == nil, epoch == id, !Task.isCancelled,
                              currentMode != .original, currentMode != .cpu else { throw error }
                        // Keep PCM in memory. Only retry the same utterance once.
                        currentMode = .cpu
                        engines.mode = .cpu
                        engines.message = "加速失敗，已切換至本機 Q8 CPU。可手動重新選擇。"
                        whisper = VoicePipe(.whisper, mode: .cpu)
                        output = try await whisper.call(input)
                    }
                    guard epoch == id else { return }
                    let text = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { throw VoiceError.silence }
                    let send = received
                    received = nil
                    work = nil
                    warmingDuringASR = false
                    digital?.mark("asr")
                    send?(text, true, nil)
                } catch {
                    guard epoch == id else { return }
                    fail("Whisper 未取得文字，請重錄、切換系統辨識或輸入文字。")
                }
            }
            return
        }
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            self?.fail("辨識逾時，請確認文字後重送。")
        }
    }

    private func fail(_ message: String) {
        let send = received
        stop()
        send?("", true, message)
    }

    private func closeInput() {
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        request?.endAudio()
        request = nil
    }

    func stop() {
        prepareAtEndpoint = false
        if warmingDuringASR {
            warmingDuringASR = false
            kokoro.cancel()
        }
        dropPreview()
        playingPreview?.cancel()
        playingPreview = nil
        epoch = UUID()
        monitor = nil
        if capture != nil || work != nil {
            work?.cancel()
            work = nil
            whisper.cancel()
        }
        if let stream {
            stream.stop()
            self.stream = nil
            kokoro.cancel()
        }
        playback?.stop()
        playback = nil
        capture = nil
        timeout?.cancel()
        timeout = nil
        received = nil
        closeInput()
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        ended = nil
        if utterance != nil {
            utterance = nil
            synth.stopSpeaking(at: .immediate)
        }
    }
}
