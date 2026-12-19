import AVFoundation

enum SpeechSegments {
    // Break only between words. Preserve punctuation for Kokoro's prosody.
    private static let titles: Set<String> = [
        "mr.", "mrs.", "ms.", "dr.", "prof.", "st.", "sr.", "jr.", "vs.", "e.g.", "i.e.", "no."
    ]
    private static func terminal(_ word: String, before next: String?) -> Bool {
        var token = word
        while let last = token.last, "\"'”’)]}".contains(last) { token.removeLast() }
        guard let last = token.last else { return false }
        if "!?…".contains(last) { return true }
        guard last == "." else { return false }
        if titles.contains(token.lowercased()) { return false }
        if token.count == 2, token.first?.isUppercase == true { return false }
        if token.contains(where: \.isLetter) && token.filter({ $0 == "." }).count > 1 && !token.hasSuffix("...") {
            if ["a.m.", "p.m."].contains(token.lowercased()) { return next?.first?.isUppercase == true }
            return false
        }
        return true
    }

    // A following word disambiguates abbreviations, decimals and split punctuation.
    static func confirmed(_ text: String, after count: Int, eager: Bool = true) -> String? {
        // Speculate on strong punctuation. A later quote or additional punctuation
        // can still invalidate this entire batch at the final exact-prefix check.
        if eager, let last = text.last, last == "!" || last == "?" {
            let parts = split(text)
            if parts.count > count { return parts.joined(separator: " ") }
        }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count > 1, let i = words.indices.dropLast().last(where: {
            terminal(words[$0], before: words[$0 + 1])
        }) else { return nil }
        let prefix = words[...i].joined(separator: " ")
        return split(prefix).count > count ? prefix : nil
    }

    static func split(_ text: String) -> [String] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var parts = [String]()
        var start = 0
        for i in words.indices {
            let next = i + 1 < words.count ? words[i + 1] : nil
            guard next == nil || terminal(words[i], before: next) else { continue }
            // Balance a long sentence instead of leaving one orphan word.
            while start <= i {
                let remaining = i + 1 - start
                let groups = (remaining + 13) / 14
                var end = start + (remaining + groups - 1) / groups
                if remaining > 14 {
                    let low = max(start + 4, end - 3), high = min(start + 14, end + 2)
                    if let boundary = (low...high).last(where: { j in
                        guard let c = words[j - 1].last else { return false }
                        return ",;:—".contains(c)
                    }) { end = boundary }
                }
                parts.append(words[start..<end].joined(separator: " "))
                start = end
            }
        }
        return parts
    }
}

// Relearn throughput for each utterance. All deadlines use the monotonic clock.
struct PlaybackBudget {
    var adaptive = true
    private(set) var end = 0.0
    private(set) var ratio = 0.0
    private var secondsPerWord = 0.0

    mutating func record(cost: Double, duration: Double, words: Int, now: Double,
                         first: Bool, more: Bool) -> Double {
        let weight = first ? 1.0 : 0.6
        ratio += weight * (cost / duration - ratio)
        secondsPerWord += weight * (duration / Double(max(1, words)) - secondsPerWord)
        let lead = adaptive && first && more ? min(0.25, max(0, (ratio - 0.62) * 0.7)) : 0
        end = max(end, now + lead) + duration
        return lead
    }

    func allows(count: Int, words: Int, now: Double) -> Bool {
        if count < 2 { return true }
        guard adaptive, count == 2 else { return false }
        // Leave headroom for variance, without stockpiling long buffers.
        let estimate = secondsPerWord * Double(words) * ratio
        return end - now < min(4, 0.08 + 1.5 * estimate)
    }
}

// One producer, at most three outstanding segments including the in-flight call.
// No audio is submitted until the full reply has passed the language policy.
@MainActor
final class KokoroStream {
    typealias Synthesize = (String) async throws -> AVAudioPCMBuffer
    typealias Enqueue = (AVAudioPCMBuffer, Double, @escaping () -> Void) throws -> Void
    private let parts: [String]
    private let synthesize: Synthesize
    private let enqueue: Enqueue
    private let finished: (String?) -> Void
    private var budget = PlaybackBudget()
    private let clock: () -> Double
    private var next = 0
    private var pending = Set<Int>()
    private var task: Task<Void, Never>?
    private var failed = false
    private var closed = false

    init(_ text: String, adaptive: Bool = true,
         clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         synthesize: @escaping Synthesize, enqueue: @escaping Enqueue,
         finished: @escaping (String?) -> Void) {
        budget.adaptive = adaptive
        self.clock = clock
        parts = SpeechSegments.split(text)
        self.synthesize = synthesize
        self.enqueue = enqueue
        self.finished = finished
    }

    func stop() {
        closed = true
        task?.cancel()
        task = nil
        pending.removeAll()
    }

    func pump() {
        guard !closed, task == nil else { return }
        if failed || next == parts.count {
            guard pending.isEmpty else { return }
            closed = true
            finished(failed ? parts[next...].joined(separator: " ") : nil)
            return
        }
        let words = parts[next].split(separator: " ").count
        guard budget.allows(count: pending.count, words: words, now: clock()) else { return }
        let index = next
        task = Task { [weak self] in
            guard let self, !self.closed else { return }
            do {
                let start = self.clock()
                let pcm = try await self.synthesize(self.parts[index])
                guard !self.closed, !Task.isCancelled else { return }
                let now = self.clock()
                guard pcm.frameLength > 0 else { throw VoiceError.failed }
                let lead = self.budget.record(cost: now - start,
                    duration: Double(pcm.frameLength) / pcm.format.sampleRate,
                    words: words, now: now, first: index == 0, more: index + 1 < self.parts.count)
                self.pending.insert(index)
                try self.enqueue(pcm, lead) { [weak self] in
                    guard let self, self.pending.remove(index) != nil else { return }
                    self.pump()
                }
                self.next += 1
            } catch {
                guard !self.closed else { return }
                self.pending.remove(index)
                self.failed = true
            }
            self.task = nil
            self.pump()
        }
    }
}

// Keep the same output graph while synthesizing the next sentence.
// The optional offline renderer exercises scheduling without opening a device.
@MainActor
final class SentencePlayer {
    let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let offline: Bool
    private var started = false

    init(offline: Bool = false) { self.offline = offline }

    func enqueue(_ pcm: AVAudioPCMBuffer, lead: Double = 0, played: @escaping () -> Void) throws {
        if !started {
            engine.attach(node)
            if offline {
                try engine.enableManualRenderingMode(.offline, format: pcm.format, maximumFrameCount: 4096)
            }
            engine.connect(node, to: engine.mainMixerNode, format: pcm.format)
            try engine.start()
        }
        node.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack) { _ in
            DispatchQueue.main.async { played() }
        }
        if !started {
            started = true
            if lead > 0 {
                let host = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: lead)
                node.play(at: AVAudioTime(hostTime: host))
            } else {
                node.play()
            }
        }
    }

    func stop() {
        if started { node.stop() }
        engine.stop()
    }
}
