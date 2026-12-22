import Foundation

// Only previously validated Kokoro PCM, never recordings or unconfirmed tokens.
// An exact UTF-8 key avoids aliasing inputs that Swift considers canonically equal.
@MainActor
final class VoiceCache {
    struct Key: Equatable {
        let text: Data
        let voice, speed: UInt32
        let model: String
        init(_ part: String, _ voice: UInt32, _ speed: UInt32) {
            text = Data(part.utf8)
            self.voice = voice
            self.speed = speed
            model = Engine.kokoro.pack.sha
        }
    }

    private let limit: Int
    private var items = [(Key, Data)]()
    private(set) var bytes = 0
    private(set) var generation = 0
    private var constrained = false
    private var expiry: Task<Void, Never>?
    private func touch() {
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            self?.clear()
        }
    }
    var enabled = true { didSet { if !enabled { clear() } } }
    private var pressure: DispatchSourceMemoryPressure?

    init(limit: Int = 2 * 1024 * 1024) {
        self.limit = limit
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        pressure = source
        source.setEventHandler { [weak self] in
            guard let self, let state = self.pressure?.data else { return }
            self.setPressure(!state.intersection([.warning, .critical]).isEmpty)
        }
        source.resume()
    }
    deinit { pressure?.cancel(); expiry?.cancel() }

    func clear() {
        expiry?.cancel()
        expiry = nil
        generation &+= 1
        items.removeAll()
        bytes = 0
    }
    func setPressure(_ high: Bool) {
        constrained = high
        if high { clear() }
    }
    func lookup(_ key: Key) -> Data? {
        guard let i = items.firstIndex(where: { $0.0 == key }) else { return nil }
        let item = items.remove(at: i)
        items.append(item)
        touch()
        return item.1
    }
    func insert(_ data: Data, for key: Key, generation original: Int) {
        guard enabled, !constrained, original == generation, !Task.isCancelled,
              !data.isEmpty, data.count <= limit, lookup(key) == nil else { return }
        while bytes + data.count > limit || items.count >= 24 {
            bytes -= items.removeFirst().1.count
        }
        items.append((key, data))
        bytes += data.count
        touch()
    }
}
