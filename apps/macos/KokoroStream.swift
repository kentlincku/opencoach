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

// One producer, at most two outstanding segments including the in-flight call.
// No audio is submitted until the full reply has passed the language policy.
@MainActor
final class KokoroStream {
    typealias Synthesize = (String) async throws -> AVAudioPCMBuffer
    typealias Enqueue = (AVAudioPCMBuffer, @escaping () -> Void) throws -> Void
    private let parts: [String]
    private let synthesize: Synthesize
    private let enqueue: Enqueue
    private let finished: (String?) -> Void
    private var next = 0
    private var pending = Set<Int>()
    private var task: Task<Void, Never>?
    private var failed = false
    private var closed = false

    init(_ text: String, synthesize: @escaping Synthesize, enqueue: @escaping Enqueue,
         finished: @escaping (String?) -> Void) {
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
        guard pending.count < 2 else { return }
        let index = next
        task = Task { [weak self] in
            guard let self, !self.closed else { return }
            do {
                let pcm = try await self.synthesize(self.parts[index])
                guard !self.closed, !Task.isCancelled else { return }
                self.pending.insert(index)
                try self.enqueue(pcm) { [weak self] in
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

    func enqueue(_ pcm: AVAudioPCMBuffer, played: @escaping () -> Void) throws {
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
            node.play()
        }
    }

    func stop() {
        if started { node.stop() }
        engine.stop()
    }
}
