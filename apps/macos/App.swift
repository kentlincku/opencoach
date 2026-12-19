import SwiftUI

@main
enum Entry {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--e2e-qwen") || CommandLine.arguments.contains("--check-stream") || CommandLine.arguments.contains("--check-voice") || CommandLine.arguments.contains("--self-test") || CommandLine.arguments.contains("--check-model") {
            Task { @MainActor in
                do {
                    let data = try Catalog.load()
                    if CommandLine.arguments.contains("--e2e-qwen") {
                        try await checkQwen(data)
                    } else if CommandLine.arguments.contains("--check-stream") {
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
                .onDisappear { practice.stop(); practice.audio.releaseModels() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    if practice.recording || practice.continuous { practice.stop() }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    practice.stop()
                    practice.audio.releaseModels()
                }
        }
        .defaultSize(width: 1020, height: 700)
    }
}

struct PracticeView: View {
    @ObservedObject var p: Practice
    @ViewState private var editing = false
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
                Button { editing = true } label: { Label("教練、課程與備份", systemImage: "slider.horizontal.3") }
                    .disabled(p.busy || p.recording || p.playing)
                EnginePanel(engines: p.audio.engines)
                    .disabled(p.busy || p.recording || p.playing)
                Label("語音與文字都留在本機", systemImage: "lock.shield").font(.caption).foregroundStyle(.secondary)
            }.padding(16).navigationSplitViewColumnWidth(min: 235, ideal: 260, max: 310)
        } detail: {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Picker("練習方式", selection: Binding(get: { p.mode }, set: { p.reset(p.lesson, p.coach, $0) })) {
                        ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
                    }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 390)
                    Spacer()
                    Button("重新開始") { p.reset(p.lesson, p.coach, p.mode) }
                }
                if p.mode == .qwen {
                    HStack {
                        Picker("本機服務", selection: Binding(get: { p.host }, set: { p.switchHost($0) })) {
                            ForEach(QwenHost.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }.fixedSize()
                        Text("僅傳文字至 127.0.0.1").font(.caption).foregroundStyle(.secondary)
                    }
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
                if p.recording { Label("正在收音或辨識，最長錄音 30 秒", systemImage: "waveform").foregroundStyle(accent) }
                if p.playing { Label("正在合成或播放", systemImage: "speaker.wave.2").foregroundStyle(accent) }
                if p.continuous {
                    Button("停止連續對話") { p.stop() }.tint(.red)
                } else {
                    HStack {
                        Toggle("停頓 1.2 秒後送出", isOn: $p.autoFinish)
                        Spacer()
                        if p.mode.conversation {
                            Button("開始連續對話") { p.startContinuous() }.disabled(!usable)
                                .help("開啟麥克風，教練朗讀完畢後自動開始下一輪。按 Esc 停止。")
                        }
                    }.disabled(p.busy || p.recording || p.playing)
                }
                if !p.warning.isEmpty { Text(p.warning).foregroundStyle(.orange) }
                if p.mode == .chat && !p.hasModel {
                    Text("本機對話需要 macOS 26 以上並啟用 Apple Intelligence。跟讀練習不需要語言模型。")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button { p.play(p.target) } label: { Label("聽示範", systemImage: "speaker.wave.2") }
                        .disabled(p.busy || p.recording)
                    if p.mode.conversation && p.lines.count > 1 {
                        Button("跟讀回覆") { p.shadowReply() }.disabled(p.busy || p.recording || p.playing)
                    }
                    if p.mode.conversation { Toggle("自動朗讀", isOn: $p.readAloud).disabled(p.busy || p.recording || p.playing || p.continuous) }
                    Spacer()
                    Button(p.done.contains(p.lesson.id) ? "已完成" : "完成本課") { p.complete() }
                        .disabled(!p.canComplete || p.done.contains(p.lesson.id) || p.busy || p.recording)
                }
                HStack {
                    Button { p.record() } label: {
                        Label(p.recording ? "結束錄音" : "錄音", systemImage: p.recording ? "stop.fill" : "mic.fill")
                    }.disabled(p.busy || !usable)
                    TextField(p.mode.conversation ? "用英文回覆…" : "跟讀教練的句子，或在此輸入…", text: $p.draft)
                        .textFieldStyle(.roundedBorder).onSubmit { p.submit() }
                        .disabled(p.busy || p.recording || !usable)
                    if p.busy || p.playing || p.recording {
                        Button("取消") { p.stop() }.keyboardShortcut(.cancelAction)
                    } else {
                        Button(p.mode.conversation ? "送出" : "比對") { p.submit() }
                            .disabled(p.draft.isEmpty || !usable).buttonStyle(.borderedProminent)
                    }
                }.controlSize(.large)
            }.padding(26)
        }.tint(accent)
        .sheet(isPresented: $editing) { LibraryEditor(p) }
        .onAppear { p.hasModel = LocalModel.available }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            p.hasModel = LocalModel.available
        }
    }
    private var usable: Bool { p.usable }
}

struct EnginePanel: View {
    @ObservedObject var engines: Engines
    @ViewState private var expanded = false
    @ViewState private var removing: Engine?
    private var source: String {
        if engines.mode != .original { return "Tiny.en · " + engines.mode.title }
        return engines.recognizer.map { $0.label + " · INT8" } ?? "系統辨識"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Divider()
            Button { expanded = true } label: {
                Label("本機語音與模型", systemImage: "waveform.badge.gearshape")
            }
            Text(source).font(.caption)
            Text(engines.active.contains(.kokoro) ? "Kokoro · INT8" : "系統朗讀").font(.caption)
            if engines.scanning { ProgressView("正在驗證模型").controlSize(.small) }
            if !engines.message.isEmpty { Text(engines.message).font(.caption).foregroundStyle(.orange) }
        }.task { await engines.load() }
        .sheet(isPresented: $expanded) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("本機語音與模型").font(.title2.bold())
                    Spacer()
                    Button("完成") { expanded = false }.keyboardShortcut(.cancelAction)
                }
                Text("目前辨識方式  " + source).font(.headline)
                if WhisperMode.available {
                    Picker("推論模式", selection: $engines.mode) {
                        ForEach(WhisperMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    Text("內建 Tiny.en Q8 不需下載。選擇下方 INT8 辨識模型會切換至 CPU。")
                        .foregroundStyle(.secondary)
                }
                Divider()
                Text("選用下載").font(.headline)
                ForEach(Engine.allCases, id: \.self) { e in modelRow(e) }
                Text("移除只會將該模型移至垃圾桶。關閉選用辨識與加速後會使用系統裝置端辨識。")
                    .font(.caption).foregroundStyle(.secondary)
                if !engines.message.isEmpty { Text(engines.message).foregroundStyle(.orange) }
            }.padding(24).frame(width: 560)
            .alert("將下載的模型移至垃圾桶？", isPresented: Binding(get: { removing != nil },
                   set: { if !$0 { removing = nil } }), presenting: removing) { e in
                Button("移至垃圾桶", role: .destructive) { engines.uninstall(e) }
                Button("取消", role: .cancel) {}
            } message: { e in Text(e.label + " 將停用。內建模型與練習進度會保留。") }
        }
    }

    private func modelRow(_ e: Engine) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text((e == .kokoro ? "朗讀 · " : "辨識 · ") + e.label).fontWeight(.medium)
                Text("下載 \(e.pack.bytes / 1048576) MiB  ·  " + e.license)
                    .foregroundStyle(.secondary).font(.caption)
            }
            Spacer()
            if engines.installing.contains(e) {
                ProgressView().controlSize(.small)
                Button("取消下載") { engines.cancelDownload(e) }
            } else if engines.ready.contains(e) {
                Button { removing = e } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).accessibilityLabel("移除" + e.label)
                Toggle(e.label, isOn: Binding(get: {
                    engines.active.contains(e) && (e == .kokoro || engines.mode == .original)
                }, set: { engines.choose(e, $0) })).labelsHidden().toggleStyle(.switch)
            } else {
                Button("下載") { engines.install(e) }
            }
        }.disabled(!engines.supported || engines.scanning)
    }
}
