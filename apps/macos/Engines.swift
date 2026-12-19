import Foundation
import CryptoKit
import Combine

enum Engine: String, CaseIterable {
    case whisper, kokoro
    var label: String { self == .whisper ? "Whisper Tiny.en" : "Kokoro v1.0" }
    var license: String { self == .whisper ? "MIT" : "Apache-2.0 · eSpeak NG GPL" }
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
        case .original: return "系統或已下載的 INT8"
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
    @Published var mode: WhisperMode = {
        guard WhisperMode.available else { return .original }
        let defaults = UserDefaults.standard
        if let name = defaults.string(forKey: "whisperMode"), let mode = WhisperMode(rawValue: name) {
            return mode
        }
        return defaults.object(forKey: "whisper") == nil ? .coreml : .original
    }() {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "whisperMode")
            message = ""
        }
    }
    @Published var active = Set<Engine>()
    @Published var ready = Set<Engine>()
    @Published var installing = Set<Engine>()
    @Published var message = ""
    var supported: Bool {
        if #available(macOS 13.4, *) { return true }
        return false
    }
    private var scanned = false
    func load() async {
        guard supported else { message = "原生模型需要 macOS 13.4 以上。"; return }
        guard !scanned else { return }
        scanned = true
        for engine in Engine.allCases {
            let exists = FileManager.default.fileExists(atPath: engine.pack.location.path)
            guard exists else { continue }
            let valid = await Task.detached { (try? engine.pack.verify(engine.pack.location)) != nil }.value
            if valid {
                ready.insert(engine)
                if UserDefaults.standard.bool(forKey: engine.rawValue) { active.insert(engine) }
            } else { message = "\(engine.label) 驗證失敗，請重新下載。" }
        }
    }
    func choose(_ e: Engine, _ enabled: Bool) {
        if enabled && ready.contains(e) { active.insert(e) } else { active.remove(e) }
        UserDefaults.standard.set(active.contains(e), forKey: e.rawValue)
    }
    func install(_ e: Engine) {
        guard supported, installing.insert(e).inserted else { return }
        message = ""
        Task {
            defer { installing.remove(e) }
            do {
                try await e.pack.download()
                ready.insert(e)
                choose(e, true)
            } catch { message = "\(e.label) 下載或驗證失敗，仍可使用系統語音。" }
        }
    }
}

// Calls are serialized off the UI thread. Cancellation can interrupt blocked I/O.
// A worker is evicted after 60 s idle or on the first incomplete response.
final class VoicePipe: @unchecked Sendable {
    private let queue = DispatchQueue(label: "OpenCoach.inference", qos: .userInitiated)
    private let lock = NSLock()
    private let mode: WhisperMode
    private let kind: Engine
    private let directory: URL
    private var child: Process?
    private var generation = 0
    private var reader: FileHandle?
    private var writer: FileHandle?

    init(_ kind: Engine, directory: URL? = nil, mode: WhisperMode = .original) {
        self.mode = mode
        self.kind = kind
        self.directory = directory ?? kind.pack.location
    }
    deinit { cancel() }
    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        if let p = child, p.isRunning { p.terminate() }
    }
    private func counter() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }
    private func launch(_ id: Int) throws {
        guard counter() == id else { throw VoiceError.stopped }
        if let p = child, p.isRunning { return }
        let p = Process()
        if mode == .original {
            try kind.pack.verify(directory)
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
        p.standardError = FileHandle.nullDevice
        lock.lock()
        defer { lock.unlock() }
        guard generation == id else { throw VoiceError.stopped }
        try p.run()
        child = p
        writer = input.fileHandleForWriting
        reader = output.fileHandleForReading
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }
    // Start warming the selected engine only after microphone consent.
    func prepare() {
        let id = counter()
        queue.async { [self] in try? launch(id) }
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
        guard !data.isEmpty, data.count <= (kind == .whisper ? 1920000 : 2400) else { throw VoiceError.invalid }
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
                    guard n > 0, n <= (kind == .whisper ? 16384 : 11520000) else { throw VoiceError.failed }
                    let result = try receive(n)
                    guard counter() == id else { throw VoiceError.stopped }
                    continuation.resume(returning: result)
                } catch {
                    if let p = child {
                        if p.isRunning { p.terminate() }
                        p.waitUntilExit()
                    }
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
