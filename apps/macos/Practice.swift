import Foundation
import Combine
#if canImport(FoundationModels)
import FoundationModels
#endif

struct Coach: Codable, Identifiable {
    let id: String
    var name, title, prompt, greeting: String
    var voiceID: String?
    var rate, pitch: Float
    let names: [String]
}
struct Lesson: Codable, Identifiable {
    let id: String
    var title, level, opening_line: String
    var objectives: [String]
}
struct Catalog: Codable {
    var coaches: [Coach]
    var lessons: [Lesson]

    static func load() throws -> Catalog {
        guard let url = Bundle.main.url(forResource: "catalog", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let result = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard !result.coaches.isEmpty, !result.lessons.isEmpty,
              result.lessons.allSatisfy({ !$0.objectives.isEmpty }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return result
    }
}

struct Line: Identifiable {
    let id = UUID()
    let user: Bool
    let text: String
}

enum LocalModel {
    static var available: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26, *), case .available = SystemLanguageModel.default.availability { return true }
        #endif
        return false
    }

    static func generate(_ instructions: String, _ prompt: String) async throws -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26, *), available {
            let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
            return try await session.respond(to: prompt, options: GenerationOptions(maximumResponseTokens: 180)).content
        }
        #endif
        throw CocoaError(.featureUnsupported)
    }
}

enum Mode: String, CaseIterable {
    case repeatLine = "跟讀練習"
    case chat = "Apple 本機對話"
    case qwen = "Qwen4 本機"
    var conversation: Bool { self != .repeatLine }
}

@MainActor
protocol PracticeAudio: AnyObject {
    var engines: Engines { get }
    var capturing: Bool { get }
    func previewVoice(_ text: String, coach: Coach)
    func warmVoice()
    func discardWarmup()
    func releaseModels()
    func stop()
    func finish()
    func listen(autoFinish: Bool, _ callback: @escaping (String, Bool, String?) -> Void)
    func play(_ text: String, coach: Coach, ended: @escaping () -> Void)
}
extension PracticeAudio {
    func previewVoice(_ text: String, coach: Coach) {}
}
extension Speech: PracticeAudio {}

@MainActor
final class Practice: ObservableObject {
    let defaults: Catalog
    @Published private(set) var catalog: Catalog
    let audio: any PracticeAudio
    let store: UserDefaults
    let generate: (String, String) async throws -> String
    private let session = coach_v1_create()
    private var task: Task<Void, Never>?
    @Published private(set) var coach: Coach
    @Published private(set) var lesson: Lesson
    @Published private(set) var lines: [Line] = []
    @Published private(set) var done: Set<String>
    @Published private(set) var mode: Mode = .repeatLine
    @Published private(set) var target: String
    @Published var draft = ""
    @Published var warning = ""
    @Published var hasModel = false
    @Published private(set) var host = QwenHost.splash
    private(set) var replyModel: String?
    var useStreaming = true
    var eagerBoundaries = true
    var qwenTemperature = 0.2
    var usable: Bool { mode != .chat || hasModel }
    func switchHost(_ host: QwenHost) {
        guard self.host != host else { return }
        reset(lesson, coach, .qwen)
        self.host = host
    }
    @Published var busy = false
    @Published var readAloud = true {
        didSet { store.set(readAloud, forKey: "readAloud") }
    }
    @Published var autoFinish = false {
        didSet { store.set(autoFinish, forKey: "autoFinish") }
    }
    @Published private(set) var continuous = false
    private var cycle = UUID()
    @Published var recording = false
    @Published var playing = false
    @Published var score: Int?
    var canComplete: Bool { lines.contains(where: { $0.user }) }

    init(_ catalog: Catalog, store: UserDefaults = .standard, audio: (any PracticeAudio)? = nil,
         generate: @escaping (String, String) async throws -> String = LocalModel.generate) {
        self.audio = audio ?? Speech()
        defaults = catalog
        let catalog = Library.restore(store, base: catalog)
        self.catalog = catalog
        self.generate = generate
        self.store = store
        let finished = Set(store.stringArray(forKey: "completed") ?? [])
        done = finished.intersection(catalog.lessons.map(\.id))
        coach = catalog.coaches.first { $0.id == store.string(forKey: "coach") } ?? catalog.coaches[0]
        let current = catalog.lessons.first { !finished.contains($0.id) } ?? catalog.lessons[0]
        lesson = current
        target = current.opening_line
        lines = [Line(user: false, text: current.opening_line)]
        readAloud = store.object(forKey: "readAloud") as? Bool ?? true
        autoFinish = store.bool(forKey: "autoFinish")
    }
    deinit { task?.cancel(); coach_v1_destroy(session) }

    func apply(_ library: Library) throws {
        let checked = try library.validated(base: defaults)
        let data = try JSONEncoder().encode(checked)
        stop()
        catalog = checked.catalog
        done = Set(checked.completed)
        store.set(data, forKey: "library")
        store.set(done.sorted(), forKey: "completed")
        let current = catalog.lessons.first { $0.id == lesson.id && unlocked($0) }
            ?? catalog.lessons.first(where: { unlocked($0) }) ?? catalog.lessons[0]
        reset(current, catalog.coaches.first { $0.id == coach.id } ?? catalog.coaches[0], mode)
    }

    func unlocked(_ item: Lesson) -> Bool {
        done.contains(item.id) || catalog.lessons.first { !done.contains($0.id) }?.id == item.id
    }
    func complete() {
        guard canComplete && !busy else { return }
        done.insert(lesson.id)
        store.set(done.sorted(), forKey: "completed")
    }
    func reset(_ item: Lesson, _ profile: Coach, _ choice: Mode) {
        guard unlocked(item) else { return }
        stop()
        audio.releaseModels()
        lesson = item
        coach = profile
        store.set(coach.id, forKey: "coach")
        mode = choice
        replyModel = nil
        target = item.opening_line
        lines = [Line(user: false, text: target)]
        draft = ""
        warning = ""
        score = nil
    }
    func stop() {
        continuous = false
        interrupt()
    }
    private func interrupt() {
        cycle = UUID()
        if busy { audio.discardWarmup() }
        coach_v1_cancel(session)
        task?.cancel()
        task = nil
        audio.stop()
        busy = false
        recording = false
        playing = false
    }
    func play(_ text: String, reply: Bool = false) {
        guard !busy && !recording else { return }
        if !reply { stop() }
        let token = cycle
        playing = true
        audio.play(text, coach: coach) { [weak self] in
            guard let self, self.cycle == token, self.playing else { return }
            self.playing = false
            if self.continuous && reply { self.record() }
        }
    }
    func shadowReply() {
        guard !busy, !recording, !playing, mode.conversation else { return }
        let phrase = target
        reset(lesson, coach, .repeatLine)
        target = phrase
        lines = [Line(user: false, text: phrase)]
    }
    func startContinuous() {
        guard mode.conversation, usable, !busy, !playing, !recording else { return }
        readAloud = true
        continuous = true
        record()
    }
    func record() {
        if recording {
            if audio.capturing { audio.finish() } else { stop() }
            return
        }
        guard !busy else { return }
        interrupt()
        let token = cycle
        recording = true
        warning = ""
        audio.listen(autoFinish: autoFinish || continuous) { [weak self] text, final, error in
            guard let self, self.cycle == token, self.recording else { return }
            if !text.isEmpty { self.draft = text }
            if final {
                self.recording = false
                if let error { self.continuous = false; self.warning = error }
                else if !text.isEmpty { self.submit() }
            }
        }
    }
    func submit() {
        let input = String(draft.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000))
        guard !input.isEmpty, !busy, !recording else { return }
        interrupt()
        warning = ""
        let user = Line(user: true, text: input)
        if mode == .repeatLine {
            let mark = coach_v1_score(target, input)
            score = Int(mark)
            if lines.count >= 201 { lines.removeFirst(2) }
            lines.append(user)
            lines.append(Line(user: false, text: "單字命中率  \(mark)%"))
            draft = ""
            return
        }
        let ticket = coach_v1_begin(session)
        let instructions = coach.prompt + " Stay in the role of the other speaker in this exercise: "
            + lesson.title + ". Goals: " + lesson.objectives.joined(separator: ". ")
        let history = lines.suffix(8).map { ($0.user ? "Student: " : "Coach: ") + String($0.text.prefix(450)) }
        let prompt = history.joined(separator: "\n") + "\nStudent: " + input
        busy = true
        if readAloud { audio.warmVoice() }
        let apple = generate
        let selected = mode == .qwen ? host : nil
        let temperature = qwenTemperature
        let eager = eagerBoundaries
        let token = cycle
        var offer: (@MainActor @Sendable (String) -> Void)?
        if useStreaming, selected == .splash, readAloud, audio.engines.active.contains(.kokoro) {
            offer = { [weak self] prefix in
                guard let self, self.cycle == token, self.busy, !Task.isCancelled else { return }
                self.audio.previewVoice(prefix, coach: self.coach)
            }
        }
        let preview = offer
        replyModel = nil
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                var model: String?
                func infer(_ instructions: String, _ prompt: String) async throws -> String {
                    if let selected {
                        let response = try await selected.reply(instructions, prompt, temperature: temperature, eager: eager, preview: preview)
                        model = response.model
                        return response.choices[0].message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    return try await apple(instructions, prompt)
                }
                var answer = try await infer(instructions, prompt)
                try Task.checkCancellation()
                if !coach_v1_english(answer) {
                    self?.audio.discardWarmup()
                    answer = try await infer(instructions, prompt + "\nRewrite in English only: " + answer)
                }
                try Task.checkCancellation()
                guard let self, coach_v1_finish(self.session, ticket) else { return }
                self.busy = false
                self.task = nil
                guard coach_v1_english(answer) else {
                    self.continuous = false
                    self.audio.discardWarmup()
                    self.warning = "教練未能以英文回答，請再試一次。"
                    return
                }
                self.draft = ""
                if self.lines.count >= 201 { self.lines.removeFirst(2) }
                self.lines += [user, Line(user: false, text: answer)]
                self.replyModel = model
                self.target = answer
                if self.readAloud { self.play(answer, reply: true) }
            } catch {
                guard let self, coach_v1_finish(self.session, ticket) else { return }
                self.busy = false
                self.task = nil
                self.continuous = false
                self.audio.discardWarmup()
                self.warning = selected.map { "Qwen4 回覆失敗，請確認 \($0.rawValue) 已載入指定模型。未切換到其他服務。" } ?? "本機模型未能回答。請確認 Apple Intelligence 可用，或切換至跟讀練習。"
            }
        }
    }

    func waitForTurn() async { await task?.value }
}
