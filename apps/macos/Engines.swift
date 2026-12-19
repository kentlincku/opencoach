import Foundation
import CryptoKit
import Combine

enum Engine: String, CaseIterable {
    case whisper, base, small, turbo, kokoro
    var label: String {
        switch self {
        case .whisper: return "Tiny.en"
        case .base: return "Base.en"
        case .small: return "Small.en"
        case .turbo: return "Large V3 Turbo"
        case .kokoro: return "Kokoro v1.0"
        }
    }
    var license: String { self != .kokoro ? "MIT" : "Apache-2.0 · eSpeak NG GPL" }
    var pack: Pack { Pack.index[rawValue]! }
}

enum VoiceError: Error { case invalid, stopped, failed, silence }

struct Pack: Decodable {
    let url: URL
    let folder, sha: String
    let bytes: Int
    let files: [String:String]
    static let index: [String:Pack] = {
        // The signed application supplies the manifest, never the model server.
        let path = Bundle.main.url(forResource: "models", withExtension: "json")!
        return try! JSONDecoder().decode([String:Pack].self, from: Data(contentsOf: path))
    }()
    static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("OpenCoach Native/Models", isDirectory: true)
    var location: URL { Self.root.appendingPathComponent(folder + "-" + sha.prefix(12)) }

    static func digest(_ path: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: path)
        defer { try? file.close() }
        var hash = SHA256()
        while let bytes = try file.read(upToCount: 1 << 20), !bytes.isEmpty {
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func verify(_ directory: URL) throws {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
        let attrs = try directory.resourceValues(forKeys: keys)
        guard attrs.isDirectory == true, attrs.isSymbolicLink != true else { throw VoiceError.invalid }
        var pending = files
        func check(_ dir: URL, _ prefix: String) throws {
            for item in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys)) {
                let name = prefix + item.lastPathComponent
                let a = try item.resourceValues(forKeys: keys)
                guard a.isSymbolicLink != true else { throw VoiceError.invalid }
                if a.isDirectory == true {
                    guard files.keys.contains(where: { $0.hasPrefix(name + "/") }) else { throw VoiceError.invalid }
                    try check(item, name + "/")
                } else {
                    guard a.isRegularFile == true, let expected = pending.removeValue(forKey: name),
                          try Self.digest(item) == expected else { throw VoiceError.invalid }
                }
            }
        }
        try check(directory, "")
        guard pending.isEmpty else { throw VoiceError.invalid }
    }

    func install(_ file: URL, under root: URL) throws -> URL {
        let fm = FileManager.default
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == bytes,
              try Self.digest(file) == sha else { throw VoiceError.invalid }
        let stage = root.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xjf", file.path, "-C", stage.path] + files.keys.sorted().map { folder + "/" + $0 }
        tar.environment = ["COPYFILE_DISABLE":"1"]
        try tar.run()
        tar.waitUntilExit()
        guard tar.terminationStatus == 0 else { throw VoiceError.invalid }
        let extracted = stage.appendingPathComponent(folder)
        try verify(extracted)
        try Task.checkCancellation()
        let dest = root.appendingPathComponent(location.lastPathComponent)
        if fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: extracted)
        } else {
            try fm.moveItem(at: extracted, to: dest)
        }
        return dest
    }

    func download() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (file, response) = try await session.download(from: url)
        defer { try? FileManager.default.removeItem(at: file) }
        guard response.url?.scheme == "https", (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw VoiceError.failed
        }
        try Task.checkCancellation()
        _ = try install(file, under: Self.root)
    }
}

enum WhisperMode: String, CaseIterable {
    case coreml, metal, both, cpu, original
    var title: String {
        switch self {
        case .coreml: return "Core ML + CPU"
        case .metal: return "Metal"
        case .both: return "Core ML + Metal"
        case .cpu: return "CPU · Q8"
        case .original: return "系統或選用 INT8"
        }
    }
    static let executable = Bundle.main.bundleURL.appendingPathComponent(
        "Contents/Helpers/WhisperAccelerator.app/Contents/MacOS/WhisperAccelerator")
    static var available: Bool {
        if #available(macOS 13.4, *) {
            return FileManager.default.isExecutableFile(atPath: executable.path)
        }
        return false
    }
}

@MainActor final class Engines: ObservableObject {
    private let store: UserDefaults
    init(store: UserDefaults = .standard) {
        self.store = store
        if !WhisperMode.available { mode = .original }
        else if let name = store.string(forKey: "whisperMode"), let saved = WhisperMode(rawValue: name) {
            mode = saved
        } else { mode = store.object(forKey: "whisper") == nil ? .coreml : .original }
    }
    @Published var mode: WhisperMode {
        didSet {
            onChange?(.whisper)
            store.set(mode.rawValue, forKey: "whisperMode")
            message = ""
        }
    }
    var recognizer: Engine? { active.first(where: { $0 != .kokoro }) }
    @Published var active = Set<Engine>()
    @Published var ready = Set<Engine>()
    @Published var installing = Set<Engine>()
    @Published var message = ""
    var supported: Bool {
        if #available(macOS 13.4, *) { return true }
        return false
    }
    var onChange: ((Engine) -> Void)?
    private var jobs: [Engine:Task<Void,Never>] = [:]
    @Published private(set) var scanning = false
    private var scanned = false
    func load() async {
        guard supported else { message = "原生模型需要 macOS 13.4 以上。"; return }
        guard !scanned else { return }
        scanned = true
        scanning = true
        defer { scanning = false }
        let selected = store.string(forKey: "recognizer") ?? Engine.whisper.rawValue
        for engine in Engine.allCases {
            let exists = FileManager.default.fileExists(atPath: engine.pack.location.path)
            guard exists else { continue }
            let valid = await Task.detached { (try? engine.pack.verify(engine.pack.location)) != nil }.value
            if valid {
                ready.insert(engine)
                if (engine == .kokoro || selected == engine.rawValue) && store.bool(forKey: engine.rawValue) {
                    active.insert(engine)
                }
            } else { message = "\(engine.label) 驗證失敗，請重新下載。" }
        }
    }
    func choose(_ e: Engine, _ enabled: Bool) {
        guard !enabled || ready.contains(e) else { return }
        if enabled && e != .kokoro {
            if let old = recognizer, old != e {
                active.remove(old)
                store.set(false, forKey: old.rawValue)
            }
            store.set(e.rawValue, forKey: "recognizer")
            if mode != .original { mode = .original }
        }
        if enabled { active.insert(e) } else { active.remove(e) }
        onChange?(e)
        store.set(active.contains(e), forKey: e.rawValue)
    }
    func install(_ e: Engine) {
        guard supported, !scanning, !ready.contains(e), installing.insert(e).inserted else { return }
        message = ""
        jobs[e] = Task {
            defer { installing.remove(e); jobs[e] = nil }
            do {
                try await e.pack.download()
                ready.insert(e)
                if Task.isCancelled { message = "下載已完成，模型尚未啟用。" }
                else if e == .kokoro || (mode == .original && recognizer == nil) { choose(e, true) }
                else { message = "已安裝 " + e.label + "，請開啟開關切換。" }
            } catch {
                message = Task.isCancelled ? "已取消下載。" : "\(e.label) 下載或驗證失敗，仍可使用系統語音。"
            }
        }
    }
    func cancelDownload(_ e: Engine) { jobs[e]?.cancel() }

    func uninstall(_ e: Engine) {
        guard ready.contains(e), !scanning, !installing.contains(e) else { return }
        choose(e, false)
        let url = e.pack.location
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            ready.remove(e)
            message = "\(e.label) 已移至垃圾桶。"
        } catch {
            message = "無法移至垃圾桶，模型已停用。"
        }
    }

}

// Calls are serialized off the UI thread. Cancellation can interrupt blocked I/O.
// The serial queue owns handles and timers. Pressure waits for an active
// request to finish, while explicit cancellation also interrupts blocked I/O.
final class VoicePipe: @unchecked Sendable {
    private let queue = DispatchQueue(label: "OpenCoach.inference", qos: .userInitiated)
    private let lock = NSLock()
    private let traceBackend: Bool
    private let mode: WhisperMode
    private let kind: Engine
    private let directory: URL
    private var child: Process?
    private var generation = 0
    private var launchedGeneration = -1
    private var idle: DispatchWorkItem?
    private var pressure: DispatchSourceMemoryPressure?
    private var constrained = false
    private var uses = 0

    static func retention(_ uses: Int) -> Double {
        uses == 0 ? 15 : (uses == 1 ? 30 : 55)
    }

    private func retire() {
        idle?.cancel()
        idle = nil
        if let p = child {
            if p.isRunning { p.terminate() }
            p.waitUntilExit()
        }
        lock.lock()
        child = nil
        lock.unlock()
        reader = nil
        writer = nil
        uses = 0
    }

    private func armIdle() {
        idle?.cancel()
        if constrained { retire(); return }
        let item = DispatchWorkItem { [weak self] in self?.retire() }
        idle = item
        queue.asyncAfter(deadline: .now() + Self.retention(uses), execute: item)
    }

    private func setPressure(_ high: Bool) {
        constrained = high
        if high { retire() }
    }

    func releaseIdle() { queue.async { [weak self] in self?.retire() } }

    func statusForCheck(pressure: Bool? = nil) async -> Int32? {
        await withCheckedContinuation { completion in
            queue.async { [self] in
                if let pressure { setPressure(pressure) }
                completion.resume(returning: child?.isRunning == true ? child?.processIdentifier : nil)
            }
        }
    }
    private var reader: FileHandle?
    private var writer: FileHandle?

    init(_ kind: Engine, directory: URL? = nil, mode: WhisperMode = .original, traceBackend: Bool = false) {
        self.traceBackend = traceBackend
        self.mode = mode
        self.kind = kind
        self.directory = directory ?? kind.pack.location
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: queue)
        pressure = source
        source.setEventHandler { [weak self] in
            guard let self, let events = self.pressure?.data else { return }
            self.setPressure(!events.intersection([.warning, .critical]).isEmpty)
        }
        source.resume()
    }
    deinit { pressure?.cancel(); idle?.cancel(); cancel() }
    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        if let p = child, p.isRunning { p.terminate() }
        queue.async { [weak self] in
            guard let self, self.launchedGeneration != self.counter() else { return }
            self.retire()
        }
    }
    private func counter() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }
    private func launch(_ id: Int) throws {
        guard counter() == id else { throw VoiceError.stopped }
        idle?.cancel()
        if let p = child, p.isRunning, launchedGeneration == id { return }
        retire()
        let p = Process()
        if mode == .original {
            let before = ProcessInfo.processInfo.systemUptime
            try kind.pack.verify(directory)
            if traceBackend && kind == .kokoro {
                let elapsed = ProcessInfo.processInfo.systemUptime - before
                fputs("Kokoro verified ms=\(elapsed * 1000)\n", stderr)
            }
            p.executableURL = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("VoiceWorker")
            p.currentDirectoryURL = directory
            p.arguments = [kind.rawValue]
        } else {
            guard kind == .whisper, WhisperMode.available else { throw VoiceError.invalid }
            p.executableURL = WhisperMode.executable
            p.currentDirectoryURL = URL(fileURLWithPath: "/")
            p.arguments = [mode.rawValue]
        }
        p.environment = ["LANG":"en_US.UTF-8"]
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = traceBackend ? FileHandle.standardError : FileHandle.nullDevice
        lock.lock()
        defer { lock.unlock() }
        guard generation == id else { throw VoiceError.stopped }
        try p.run()
        launchedGeneration = id
        child = p
        writer = input.fileHandleForWriting
        reader = output.fileHandleForReading
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }
    // Launch without sending any audio or text.
    func prepare() {
        let id = counter()
        queue.async { [self] in
            guard !constrained, id == counter() else { return }
            do { try launch(id); armIdle() } catch { return }
        }
    }
    private func receive(_ size: Int) throws -> Data {
        var result = Data()
        result.reserveCapacity(size)
        while result.count < size {
            guard let chunk = try reader?.read(upToCount: size - result.count), !chunk.isEmpty else {
                throw VoiceError.failed
            }
            result.append(chunk)
        }
        return result
    }
    func call(_ data: Data, voice: UInt32 = 0, speed: UInt32 = 100) async throws -> Data {
        let id = counter()
        guard !data.isEmpty, data.count <= (kind != .kokoro ? 1920000 : 2400) else { throw VoiceError.invalid }
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    try launch(id)
                    let process = child!
                    let timer = DispatchWorkItem { [weak process] in
                        if let p = process, p.isRunning { p.terminate() }
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: timer)
                    defer { timer.cancel() }
                    let header = [UInt32(data.count), voice, speed].withUnsafeBytes { Data($0) }
                    try writer!.write(contentsOf: header)
                    try writer!.write(contentsOf: data)
                    let n = try receive(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
                    guard n > 0, n <= (kind != .kokoro ? 16384 : 11520000) else { throw VoiceError.failed }
                    let result = try receive(n)
                    guard counter() == id else { throw VoiceError.stopped }
                    uses += 1
                    armIdle()
                    continuation.resume(returning: result)
                } catch {
                    if launchedGeneration == id { retire() }
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
