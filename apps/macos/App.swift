import SwiftUI

@main
enum Entry {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--check-stream") || CommandLine.arguments.contains("--check-voice") || CommandLine.arguments.contains("--self-test") || CommandLine.arguments.contains("--check-model") {
            Task { @MainActor in
                do {
                    let data = try Catalog.load()
                    if CommandLine.arguments.contains("--check-stream") {
                        try await checkStreaming()
                    } else if CommandLine.arguments.contains("--check-voice") {
                        try await checkVoice(data)
                    } else if CommandLine.arguments.contains("--check-model") {
                        try await checkModel(data)
                    } else {
                        try await checkQueue()
                        await selfTest(data)
                    }
                    exit(0)
                } catch {
                    fputs("OpenCoach check failed\n", stderr)
                    exit(1)
                }
            }
            dispatchMain()
        }
        NativeApp.main()
    }
}

struct NativeApp: App {
    @StateObject private var practice: Practice

    init() {
        do {
            let data = try Catalog.load()
            _practice = StateObject(wrappedValue: Practice(data))
        } catch {
            fputs("OpenCoach catalog invalid\n", stderr)
            exit(1)
        }
    }

    var body: some Scene {
        Window("OpenCoach Native", id: "practice") {
            PracticeView(p: practice)
                .frame(minWidth: 850, minHeight: 580)
                .onDisappear { practice.stop() }
        }
        .defaultSize(width: 1020, height: 700)
    }
}

struct PracticeView: View {
    @ObservedObject var p: Practice
    private let accent = Color(red: 0.09, green: 0.51, blue: 0.48)

    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 14) {
                Label("OpenCoach", systemImage: "waveform.circle.fill")
                    .font(.title2.bold()).foregroundStyle(accent)
                Picker("教練", selection: Binding(get: { p.coach.id }, set: { id in
                    if let c = p.catalog.coaches.first(where: { $0.id == id }) { p.reset(p.lesson, c, p.mode) }
                })) {
                    ForEach(p.catalog.coaches) { c in Text(c.name + " · " + c.title).tag(c.id) }
                }.labelsHidden()
                Divider()
                HStack {
                    Text("練習進度").font(.headline)
                    Spacer()
                    Text("\(p.done.count) / \(p.catalog.lessons.count)").monospacedDigit()
                }
                ProgressView(value: Double(p.done.count), total: Double(p.catalog.lessons.count))
                ScrollView {
                    ForEach(p.catalog.lessons) { item in
                        Button { p.reset(item, p.coach, p.mode) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: p.done.contains(item.id) ? "checkmark.circle.fill" :
                                        p.unlocked(item) ? "play.circle" : "lock")
                                    .frame(width: 18)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                                    Text(item.level).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(10).contentShape(Rectangle())
                            .background(p.lesson.id == item.id ? accent.opacity(0.16) : .clear,
                                        in: RoundedRectangle(cornerRadius: 10))
                        }.buttonStyle(.plain).disabled(!p.unlocked(item))
                    }
                }
                EnginePanel(engines: p.audio.engines)
                    .disabled(p.busy || p.recording || p.playing)
                Label("語音與文字都留在本機", systemImage: "lock.shield").font(.caption).foregroundStyle(.secondary)
            }.padding(16).navigationSplitViewColumnWidth(min: 235, ideal: 260, max: 310)
        } detail: {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Picker("練習方式", selection: Binding(get: { p.mode }, set: { p.reset(p.lesson, p.coach, $0) })) {
                        ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
                    }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 320)
                    Spacer()
                    Button("重新開始") { p.reset(p.lesson, p.coach, p.mode) }
                }
                Text(p.lesson.title).font(.title.bold())
                Text(p.lesson.objectives.joined(separator: "  ·  ")).foregroundStyle(.secondary)
                Divider()
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 16) {
                            ForEach(p.lines) { line in
                                HStack {
                                    if line.user { Spacer(minLength: 32) }
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(line.user ? "你" : p.coach.name).font(.caption.bold()).foregroundStyle(.secondary)
                                        Text(line.text).font(.title3).textSelection(.enabled)
                                    }.padding(15).background(line.user ? accent.opacity(0.14) : Color.secondary.opacity(0.09),
                                                              in: RoundedRectangle(cornerRadius: 16))
                                    if !line.user { Spacer(minLength: 32) }
                                }.id(line.id)
                            }
                        }
                    }.onChange(of: p.lines.last?.id) { id in if let id { scroll.scrollTo(id, anchor: .bottom) } }
                }
                if p.busy { ProgressView("正在準備回答…").controlSize(.small) }
                if !p.warning.isEmpty { Text(p.warning).foregroundStyle(.orange) }
                if p.mode == .chat && !p.hasModel {
                    Text("本機對話需要 macOS 26 以上並啟用 Apple Intelligence。跟讀練習不需要語言模型。")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button { p.play(p.target) } label: { Label("聽示範", systemImage: "speaker.wave.2") }
                        .disabled(p.busy || p.recording)
                    if p.mode == .chat { Toggle("自動朗讀", isOn: $p.readAloud) }
                    Spacer()
                    Button(p.done.contains(p.lesson.id) ? "已完成" : "完成本課") { p.complete() }
                        .disabled(!p.canComplete || p.done.contains(p.lesson.id) || p.busy || p.recording)
                }
                HStack {
                    Button { p.record() } label: {
                        Label(p.recording ? "結束錄音" : "錄音", systemImage: p.recording ? "stop.fill" : "mic.fill")
                    }.disabled(p.busy || !usable)
                    TextField(p.mode == .chat ? "用英文回覆…" : "跟讀教練的句子，或在此輸入…", text: $p.draft)
                        .textFieldStyle(.roundedBorder).onSubmit { p.submit() }
                        .disabled(p.busy || p.recording || !usable)
                    if p.busy || p.playing || p.recording {
                        Button("取消") { p.stop() }.keyboardShortcut(.cancelAction)
                    } else {
                        Button(p.mode == .chat ? "送出" : "比對") { p.submit() }
                            .disabled(p.draft.isEmpty || !usable).buttonStyle(.borderedProminent)
                    }
                }.controlSize(.large)
            }.padding(26)
        }.tint(accent)
        .onAppear { p.hasModel = LocalModel.available }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            p.hasModel = LocalModel.available
        }
    }
    private var usable: Bool { p.mode == .repeatLine || p.hasModel }
}

struct EnginePanel: View {
    @ObservedObject var engines: Engines
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Divider()
            Text("本機語音").font(.headline)
            if WhisperMode.available {
                Text("Whisper Tiny.en · 辨識").font(.caption)
                Picker("推論模式", selection: $engines.mode) {
                    ForEach(WhisperMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }.labelsHidden().accessibilityLabel("Whisper 推論模式")
            }
            ForEach(Engine.allCases.filter { $0 != .whisper || engines.mode == .original }, id: \.self) { e in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(e.label).fontWeight(.medium)
                        Spacer()
                        if engines.installing.contains(e) {
                            ProgressView().controlSize(.small)
                        } else if engines.ready.contains(e) {
                            Toggle(e.label, isOn: Binding(get: { engines.active.contains(e) },
                                                          set: { engines.choose(e, $0) }))
                                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        } else {
                            Button("下載 \(e.pack.bytes / 1048576) MiB") { engines.install(e) }
                                .controlSize(.small).disabled(!engines.supported)
                        }
                    }
                    Text(engines.active.contains(e) ? "INT8 · 裝置端" : "使用系統語音 · " + e.license)
                        .foregroundStyle(.secondary).font(.caption)
                }
            }
            if !engines.message.isEmpty { Text(engines.message).font(.caption).foregroundStyle(.orange) }
        }.task { await engines.load() }
    }
}
