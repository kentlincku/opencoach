import AVFoundation
import Speech

private func feed(_ request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
    { buffer, _ in request.append(buffer) }
}

private func captureTap(_ capture: Capture) -> AVAudioNodeTapBlock {
    { buffer, _ in capture.append(buffer) }
}

@MainActor
final class Speech: NSObject, AVSpeechSynthesizerDelegate {
    let engines = Engines()
    private var whisper = VoicePipe(.whisper)
    private var currentMode = WhisperMode.original
    private let kokoro = VoicePipe(.kokoro)
    private var capture: Capture?
    private var work: Task<Void, Never>?
    private var playback: AVAudioEngine?
    private var player: AVAudioPlayerNode?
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
        stop()
        self.ended = ended
        if engines.active.contains(.kokoro), let sid = NativeAudio.ids[coach.id] {
            let id = epoch
            work = Task { [self] in
                do {
                    let data = try await kokoro.call(Data(text.utf8), voice: sid, speed: UInt32((coach.rate * 100).rounded()))
                    guard epoch == id else { return }
                    let buffer = try NativeAudio.buffer(data)
                    let output = AVAudioEngine()
                    let node = AVAudioPlayerNode()
                    output.attach(node)
                    output.connect(node, to: output.mainMixerNode, format: buffer.format)
                    try output.start()
                    playback = output
                    player = node
                    node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                        DispatchQueue.main.async {
                            guard let self, self.epoch == id else { return }
                            self.playback?.stop()
                            self.player = nil
                            self.playback = nil
                            self.ended?()
                            self.ended = nil
                        }
                    }
                    node.play()
                    work = nil
                } catch {
                    guard epoch == id else { return }
                    engines.message = "Kokoro 無法朗讀，本次使用系統語音。"
                    work = nil
                    systemPlay(text, coach)
                }
            }
        } else { systemPlay(text, coach) }
    }

    private func systemPlay(_ text: String, _ coach: Coach) {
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
            self.ended?()
            self.ended = nil
        }
    }

    func listen(_ callback: @escaping (String, Bool, String?) -> Void) {
        stop()
        received = callback
        let id = epoch
        Task { [self] in
            if engines.mode != .original || engines.active.contains(.whisper) {
                let mic = await AVCaptureDevice.requestAccess(for: .audio)
                guard id == epoch else { return }
                guard mic else { fail("請允許麥克風或改用文字。"); return }
                if currentMode != engines.mode {
                    whisper.cancel()
                    currentMode = engines.mode
                    whisper = VoicePipe(.whisper, mode: currentMode)
                }
                whisper.prepare()
                let engine = AVAudioEngine()
                let node = engine.inputNode
                let f = node.outputFormat(forBus: 0)
                guard f.channelCount > 0, let capture = Capture(rate: f.sampleRate) else {
                    fail("沒有可用的輸入裝置。"); return
                }
                self.capture = capture
                self.engine = engine
                node.installTap(onBus: 0, bufferSize: 1024, format: f, block: captureTap(capture))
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
            input.installTap(onBus: 0, bufferSize: 1024, format: format, block: feed(r))
            recognition = recognizer.recognitionTask(with: r) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString ?? ""
                let final = result?.isFinal == true
                DispatchQueue.main.async {
                    guard let self, self.epoch == id else { return }
                    if final && !text.isEmpty {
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
        guard engine != nil else { return }
        closeInput()
        timeout?.cancel()
        if let capture {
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
                        guard epoch == id, !Task.isCancelled,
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
        epoch = UUID()
        if let work {
            work.cancel()
            self.work = nil
            whisper.cancel()
            kokoro.cancel()
        }
        player?.stop()
        playback?.stop()
        player = nil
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
