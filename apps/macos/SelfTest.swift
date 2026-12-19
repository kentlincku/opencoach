import Foundation

@MainActor
func selfTest(_ data: Catalog) async {
    let suite = "OpenCoach.Test." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    var attempts = 0
    let p = Practice(data, store: store) { instructions, prompt in
        precondition(instructions.contains(data.coaches[1].name))
        precondition(prompt.contains("Hello"))
        attempts += 1
        return attempts == 1 ? "中文" : "How are you?"
    }
    precondition(data.coaches.count == 8 && data.lessons.count == 7)
    precondition(!p.unlocked(data.lessons[1]))
    p.draft = p.target
    p.submit()
    precondition(p.score == 100)
    p.complete()
    precondition(p.unlocked(data.lessons[1]))
    let restored = Practice(data, store: store)
    precondition(restored.lesson.id == data.lessons[1].id)
    p.reset(data.lessons[1], data.coaches[1], .chat)
    p.readAloud = false
    p.draft = "Hello"
    p.submit()
    await p.waitForTurn()
    precondition(attempts == 2 && p.lines.count == 3 && p.target == "How are you?")
    p.draft = "Hello"
    p.submit()
    p.reset(data.lessons[0], data.coaches[0], .repeatLine)
    await Task.yield()
    precondition(p.lines.count == 1 && !p.busy)
    print("PASS: packaged catalog, Rust scoring, unlock, persistence, language repair, cancellation")
}

@MainActor
func checkModel(_ data: Catalog) async throws {
    guard LocalModel.available else { print("SKIP: Apple Foundation Models unavailable"); return }
    let p = Practice(data)
    p.reset(data.lessons[0], data.coaches[0], .chat)
    p.readAloud = false
    p.draft = "Hello, I am Alex. I enjoy swimming."
    p.submit()
    await p.waitForTurn()
    guard p.lines.count == 3, p.warning.isEmpty, coach_v1_english(p.target) else {
        throw CocoaError(.featureUnsupported)
    }
    print("PASS: local Apple model returned an English turn")
}
