import SwiftUI
import UniformTypeIdentifiers
typealias ViewState<Value> = SwiftUI.State<Value>

// This versioned document contains practice settings and progress only.
// It cannot supply executable paths, model manifests, or provider credentials.
struct Library: Codable {
    var version = 1
    var catalog: Catalog
    var completed: [String]

    func validated(base: Catalog) throws -> Self {
        func valid(_ s: String, _ limit: Int = 160) -> Bool {
            !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                s.utf8.count <= limit && !s.utf8.contains(0)
        }
        let lessons = catalog.lessons
        let ids = Set(lessons.map(\.id))
        guard version == 1, catalog.coaches.map(\.id) == base.coaches.map(\.id),
              (1...100).contains(lessons.count), ids.count == lessons.count,
              Set(completed).count == completed.count, Set(completed).isSubset(of: ids)
        else { throw VoiceError.invalid }
        for (profile, original) in zip(catalog.coaches, base.coaches) {
            guard profile.names == original.names, valid(profile.name), valid(profile.title),
                  valid(profile.prompt, 4096), valid(profile.greeting, 1200),
                  (0.8...1.2).contains(profile.rate), (0.5...2).contains(profile.pitch),
                  NativeAudio.ids[profile.voiceID ?? profile.id] != nil else { throw VoiceError.invalid }
        }
        for lesson in lessons {
            guard valid(lesson.id), valid(lesson.title, 400), valid(lesson.level),
                  valid(lesson.opening_line, 1600), coach_v1_english(lesson.opening_line),
                  (1...12).contains(lesson.objectives.count),
                  lesson.objectives.allSatisfy({ valid($0, 400) }) else { throw VoiceError.invalid }
        }
        guard try JSONEncoder().encode(self).count <= 512 * 1024 else { throw VoiceError.invalid }
        return self
    }
    static func restore(_ store: UserDefaults, base: Catalog) -> Catalog {
        guard let data = store.data(forKey: "library"),
              let saved = try? JSONDecoder().decode(Self.self, from: data).validated(base: base)
        else { return base }
        return saved.catalog
    }
}

struct LibraryEditor: View {
    @ObservedObject var practice: Practice
    @Environment(\.dismiss) private var dismiss
    @ViewState private var document: Library
    @ViewState private var coachIndex: Int
    @ViewState private var lessonIndex: Int
    @ViewState private var message = ""

    init(_ p: Practice) {
        practice = p
        _document = State(initialValue: Library(catalog: p.catalog, completed: p.done.sorted()))
        _coachIndex = State(initialValue: p.catalog.coaches.firstIndex { $0.id == p.coach.id } ?? 0)
        _lessonIndex = State(initialValue: p.catalog.lessons.firstIndex { $0.id == p.lesson.id } ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("練習資料").font(.title2.bold())
            TabView {
                profile.tabItem { Text("教練") }
                lesson.tabItem { Text("課程") }
                backup.tabItem { Text("備份與還原") }
            }
            Text(message).foregroundStyle(.secondary).lineLimit(3)
            HStack {
                Text("套用後會重新開始目前對話。").font(.caption)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("套用") {
                    do { try practice.apply(document); dismiss() }
                    catch { message = "請檢查欄位長度、必填內容及英文示範句。" }
                }.buttonStyle(.borderedProminent)
            }
        }.padding(22).frame(width: 600, height: 555)
    }

    private var profile: some View {
        let coach = $document.catalog.coaches[coachIndex]
        return Form {
            Picker("編輯教練", selection: $coachIndex) {
                ForEach(document.catalog.coaches.indices, id: \.self) { i in
                    Text(document.catalog.coaches[i].name).tag(i)
                }
            }
            TextField("名稱", text: coach.name)
            TextField("頭銜", text: coach.title)
            Picker("Kokoro 音色", selection: Binding(get: { coach.wrappedValue.voiceID ?? coach.wrappedValue.id },
                                                set: { coach.wrappedValue.voiceID = $0 })) {
                ForEach(practice.defaults.coaches) { c in Text(c.name).tag(c.id) }
            }
            Slider(value: coach.rate, in: 0.8...1.2, step: 0.01) { Text("語速 \(coach.wrappedValue.rate, specifier: "%.2f")") }
            Slider(value: coach.pitch, in: 0.5...2, step: 0.05) { Text("系統音高 \(coach.wrappedValue.pitch, specifier: "%.2f")") }
            Text("教學指示").font(.headline)
            TextEditor(text: coach.prompt).frame(height: 105)
            Button("還原這位教練") { coach.wrappedValue = practice.defaults.coaches[coachIndex] }
        }.padding()
    }

    private var lesson: some View {
        let item = $document.catalog.lessons[lessonIndex]
        return Form {
            Picker("編輯課程", selection: $lessonIndex) {
                ForEach(document.catalog.lessons.indices, id: \.self) { i in
                    Text(document.catalog.lessons[i].title).tag(i)
                }
            }
            TextField("標題", text: item.title)
            TextField("程度", text: item.level)
            Text("英文示範句")
            TextEditor(text: item.opening_line).frame(height: 70)
            Text("練習目標，每行一項")
            TextEditor(text: Binding(get: { item.wrappedValue.objectives.joined(separator: "\n") },
                                     set: { item.wrappedValue.objectives = $0.components(separatedBy: "\n") }))
                .frame(height: 80)
            Button("新增課程") {
                document.catalog.lessons.append(Lesson(id: UUID().uuidString, title: "新課程",
                    level: "Beginner", opening_line: "What would you like to practice?",
                    objectives: ["Practice speaking in complete sentences"]))
                lessonIndex = document.catalog.lessons.count - 1
            }.disabled(document.catalog.lessons.count >= 100)
        }.padding()
    }

    private var backup: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("教練、課程與完成進度").font(.headline)
            Text("備份包含自訂教學指示，不含對話、錄音或模型。只能還原原生版備份。匯入後可先檢視，按套用才會取代目前資料。")
            Text("共 \(document.catalog.lessons.count) 課，已完成 \(document.completed.count) 課。")
            Button("匯出 JSON…") {
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.json]
                panel.nameFieldStringValue = "OpenCoach.json"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                do {
                    try JSONEncoder().encode(document.validated(base: practice.defaults)).write(to: url, options: .atomic)
                    message = "已匯出練習資料。"
                } catch { message = "請檢查資料與檔案位置。" }
            }
            Button("匯入 JSON…") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.json]
                guard panel.runModal() == .OK, let url = panel.url else { return }
                do {
                    guard let n = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, n <= 524288 else {
                        throw VoiceError.invalid
                    }
                    let saved = try JSONDecoder().decode(Library.self, from: Data(contentsOf: url))
                        .validated(base: practice.defaults)
                    lessonIndex = 0
                    coachIndex = 0
                    document = saved
                    message = "已載入備份，請確認內容後再套用。"
                } catch { message = "備份格式或版本不符，原資料未變更。" }
            }
            Spacer()
        }.padding(26)
    }
}
