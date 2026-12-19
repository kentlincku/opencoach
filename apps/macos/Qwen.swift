import Foundation

// Text only. No stored credentials, redirects, host discovery, or provider fallback.
private final class LocalOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum QwenHost: String, CaseIterable {
    case splash = "Splash · 8001"
    case omlx = "oMLX · 8000"
    var port: Int { self == .splash ? 8001 : 8000 }
    var model: String {
        self == .splash ? "Qwen4-35B-A3B-SC117-UD-Q4_K_M" : "Qwen4-35B-A3B-abliterated-UD-Q4_K_M"
    }
    static let canonical = "SC117/Qwen4-35B-A3B-abliterated-UD-GGUF:UD-Q4_K_M"

    struct Answer: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let role, content: String }
            let finish_reason: String
            let message: Message
        }
        let model: String
        let choices: [Choice]
    }
    func validate(_ data: Data) throws -> Answer {
        let response = try JSONDecoder().decode(Answer.self, from: data)
        return try validate(response)
    }
    private func validate(_ response: Answer) throws -> Answer {
        guard [model, Self.canonical].contains(response.model), response.choices.count == 1,
              let choice = response.choices.first, choice.finish_reason == "stop",
              choice.message.role == "assistant" else { throw VoiceError.invalid }
        let text = choice.message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 2400, !text.utf8.contains(0),
              !text.lowercased().contains("<think"), !text.lowercased().contains("</think") else {
            throw VoiceError.invalid
        }
        return response
    }

    func reply(_ instructions: String, _ prompt: String, temperature: Double = 0.2, eager: Bool = true,
               preview: (@MainActor @Sendable (String) -> Void)? = nil) async throws -> Answer {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 90
        let session = URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let endpoint = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!
        var request = URLRequest(url: endpoint, timeoutInterval: 75)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": model, "stream": preview != nil, "temperature": temperature, "max_tokens": 220,
            "chat_template_kwargs": ["enable_thinking": false],
            "messages": [
                ["role": "system", "content": instructions + " Answer the latest student in one or two short English sentences without labels or markup. Use the previous turns for context."],
                ["role": "user", "content": prompt]
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request)
        guard response.url == endpoint, (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= 65536 else { throw VoiceError.failed }
        if let preview {
            guard response.mimeType == "text/event-stream" else { throw VoiceError.invalid }
            var stream = QwenEvents(host: self, eager: eager)
            for try await byte in bytes {
                if let prefix = try stream.push(byte) {
                    try Task.checkCancellation()
                    await preview(prefix)
                }
            }
            try Task.checkCancellation()
            return try validate(stream.result())
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65536 else { throw VoiceError.invalid }
            data.append(byte)
        }
        try Task.checkCancellation()
        return try validate(data)
    }
}

// Splash emits one JSON data line per SSE event. Bound bytes before decoding.
struct QwenEvents {
    private struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { let role, content: String? }
            let index: Int
            let delta: Delta
            let finish_reason: String?
        }
        let id, model: String
        let choices: [Choice]
    }
    let host: QwenHost
    private var line = Data()
    private var count = 0
    private var id: String?
    private var model: String?
    private var stopped = false
    private var done = false
    private var text = ""
    private var offered = 0

    private let eager: Bool
    init(host: QwenHost, eager: Bool = true) { self.host = host; self.eager = eager }

    mutating func push(_ byte: UInt8) throws -> String? {
        count += 1
        guard count <= 262144, line.count <= 16384 else { throw VoiceError.invalid }
        if byte != 10 { line.append(byte); return nil }
        defer { line.removeAll(keepingCapacity: true) }
        if line.last == 13 { line.removeLast() }
        if line.isEmpty || line.first == 58 { return nil }
        guard !done, line.starts(with: "data:".utf8) else { throw VoiceError.invalid }
        let payload = line.dropFirst(5).drop(while: { $0 == 32 })
        if payload.elementsEqual("[DONE]".utf8) {
            guard stopped else { throw VoiceError.invalid }
            done = true
            return nil
        }
        let chunk = try JSONDecoder().decode(Chunk.self, from: payload)
        guard !stopped, !chunk.id.isEmpty, id == nil || id == chunk.id,
              model == nil || model == chunk.model, [host.model, QwenHost.canonical].contains(chunk.model),
              chunk.choices.count == 1, let choice = chunk.choices.first, choice.index == 0,
              (choice.delta.role ?? (id == nil ? "" : "assistant")) == "assistant",
              choice.finish_reason == nil || choice.finish_reason == "stop" else { throw VoiceError.invalid }
        id = chunk.id
        model = chunk.model
        stopped = choice.finish_reason == "stop"
        text += choice.delta.content ?? ""
        guard text.utf8.count <= 2400, !text.utf8.contains(0),
              !text.lowercased().contains("<think"), !text.lowercased().contains("</think") else {
            throw VoiceError.invalid
        }
        guard !stopped, offered < 2, let prefix = SpeechSegments.confirmed(text, after: offered, eager: eager),
              coach_v1_english(prefix) else { return nil }
        offered = SpeechSegments.split(prefix).count
        return prefix
    }

    func result() throws -> QwenHost.Answer {
        guard done, line.isEmpty, let model else { throw VoiceError.invalid }
        return .init(model: model, choices: [.init(finish_reason: "stop",
            message: .init(role: "assistant", content: text))])
    }
}
