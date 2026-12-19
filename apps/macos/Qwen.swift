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

    func reply(_ instructions: String, _ prompt: String) async throws -> Answer {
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
            "model": model, "stream": false, "temperature": 0.2, "max_tokens": 220,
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
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65536 else { throw VoiceError.invalid }
            data.append(byte)
        }
        try Task.checkCancellation()
        return try validate(data)
    }
}
