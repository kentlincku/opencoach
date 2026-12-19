import Foundation
import Combine
#if canImport(FoundationModels)
import FoundationModels
#endif

struct Coach: Decodable, Identifiable {
    let id, name, title, prompt, greeting: String
    let rate, pitch: Float
    let names: [String]
}
struct Lesson: Decodable, Identifiable {
    let id, title, level, opening_line: String
    let objectives: [String]
}
struct Catalog: Decodable {
    let coaches: [Coach]
    let lessons: [Lesson]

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
}

@MainActor
final class Practice: ObservableObject {
    let catalog: Catalog
    let audio = Speech()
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
    @Published var busy = false
    @Published var readAloud = true
    @Published var recording = false
    @Published var playing = false
    @Published var score: Int?
    var canComplete: Bool { lines.contains(where: { $0.user }) }

    init(_ catalog: Catalog, store: UserDefaults = .standard,
         generate: @escaping (String, String) async throws -> String = LocalModel.generate) {
        self.catalog = catalog
        self.generate = generate
        self.store = store
        let finished = Set(store.stringArray(forKey: "completed") ?? [])
        done = finished
        coach = catalog.coaches.first { $0.id == store.string(forKey: "coach") } ?? catalog.coaches[0]
        let current = catalog.lessons.first { !finished.contains($0.id) } ?? catalog.lessons[0]
        lesson = current
        target = current.opening_line
        lines = [Line(user: false, text: current.opening_line)]
    }
    deinit { task?.cancel(); coach_v1_destroy(session) }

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
        lesson = item
        coach = profile
        store.set(coach.id, forKey: "coach")
        mode = choice
        target = item.opening_line
        lines = [Line(user: false, text: target)]
        draft = ""
        warning = ""
        score = nil
    }
    func stop() {
        coach_v1_cancel(session)
        task?.cancel()
        task = nil
        audio.stop()
        busy = false
        recording = false
        playing = false
    }
    func play(_ text: String) {
        guard !busy && !recording else { return }
        stop()
        playing = true
        audio.play(text, coach: coach) { [weak self] in self?.playing = false }
    }
    func record() {
        if recording {
            if audio.capturing { audio.finish() } else { stop() }
            return
        }
        guard !busy else { return }
        stop()
        recording = true
        warning = ""
        audio.listen { [weak self] text, final, error in
            guard let self else { return }
            if !text.isEmpty { self.draft = text }
            if final {
                self.recording = false
                if let error { self.warning = error }
                else if !text.isEmpty { self.submit() }
            }
        }
    }
    func submit() {
        let input = String(draft.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000))
        guard !input.isEmpty, !busy, !recording else { return }
        stop()
        warning = ""
        let user = Line(user: true, text: input)
        if mode == .repeatLine {
            let mark = coach_v1_score(target, input)
            score = Int(mark)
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
        let infer = generate
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                var answer = try await infer(instructions, prompt)
                try Task.checkCancellation()
                if !coach_v1_english(answer) {
                    answer = try await infer(instructions, prompt + "\nRewrite in English only: " + answer)
                }
                try Task.checkCancellation()
                guard let self, coach_v1_finish(self.session, ticket) else { return }
                self.busy = false
                self.task = nil
                guard coach_v1_english(answer) else {
                    self.warning = "教練未能以英文回答，請再試一次。"
                    return
                }
                self.draft = ""
                self.lines += [user, Line(user: false, text: answer)]
                self.target = answer
                if self.readAloud { self.play(answer) }
            } catch {
                guard let self, coach_v1_finish(self.session, ticket) else { return }
                self.busy = false
                self.task = nil
                self.warning = "本機模型未能回答。請確認 Apple Intelligence 可用，或切換至跟讀練習。"
            }
        }
    }

    func waitForTurn() async { await task?.value }
}
