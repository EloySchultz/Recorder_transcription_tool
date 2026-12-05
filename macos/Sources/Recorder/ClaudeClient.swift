import Foundation
import Security

/// Streams answers from the Claude Messages API over plain HTTPS (there is no official Swift SDK).
/// Works with the Claude API itself and with Claude on Microsoft Foundry (same API, Azure endpoint).
struct ClaudeClient: Sendable {
    static let defaultEndpoint = "https://api.anthropic.com/v1/messages"
    static let defaultModel = "claude-opus-5-5"

    /// Set in the Recorder window; RECORDER_CMS_ENDPOINT / RECORDER_CMS_MODEL override them (for the command line).
    static var endpoint: String {
        get { setting("RECORDER_CMS_ENDPOINT", "cmsEndpoint") ?? defaultEndpoint }
        set { UserDefaults.standard.set(newValue, forKey: "cmsEndpoint") }
    }
    /// On Foundry, the deployment name.
    static var model: String {
        get { setting("RECORDER_CMS_MODEL", "cmsModel") ?? defaultModel }
        set { UserDefaults.standard.set(newValue, forKey: "cmsModel") }
    }

    private static func setting(_ environment: String, _ key: String) -> String? {
        let value = ProcessInfo.processInfo.environment[environment] ?? UserDefaults.standard.string(forKey: key)
        return value.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
    }

    let apiKey: String
    var endpoint = Self.endpoint
    var model = Self.model

    private var isFoundry: Bool { endpoint.contains(".azure.com") }

    enum ClaudeError: LocalizedError {
        case http(Int, String)
        case refused
        var errorDescription: String? {
            switch self {
            case .http(let status, let body): "Claude API error \(status): \(body)"
            case .refused: "Claude declined to answer."
            }
        }
    }

    /// One block of the system prompt; `cached` marks the end of the part that stays the same all meeting.
    struct SystemBlock: Sendable {
        let text: String
        var cached = false
    }

    /// Streams the answer and returns its full text; `onText` gets the text so far each time more arrives,
    /// `onContext` the size of the prompt in tokens (cached part included).
    @discardableResult
    func stream(system: [SystemBlock], user: String, onText: @Sendable (String) -> Void,
                onContext: @Sendable (Int) -> Void = { _ in }) async throws -> String {
        var request = try makeRequest(body(system: system, user: user, maxTokens: 8000, stream: true))
        request.timeoutInterval = 60
        var (bytes, response) = try await URLSession.shared.bytes(for: request)
        var status = (response as? HTTPURLResponse)?.statusCode ?? 0
        Self.logRateLimits(response, status: status)
        if status == 429 || status == 529 {
            // Rate limit or overloaded: wait as long as asked (at most a few seconds, Me is in a meeting) and
            // try once more.
            let wait = min(5, Double((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "retry-after") ?? "") ?? 1)
            try await Task.sleep(for: .seconds(wait))
            (bytes, response) = try await URLSession.shared.bytes(for: request)
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
        }
        guard status == 200 else {
            var body = ""
            for try await line in bytes.lines { body += line }
            throw ClaudeError.http(status, body)
        }
        var text = ""
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data: "),
                  let event = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8)) as? [String: Any]
            else { continue }
            switch event["type"] as? String {
            case "message_start":
                if let usage = (event["message"] as? [String: Any])?["usage"] as? [String: Any] {
                    onContext(["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                        .reduce(0) { $0 + ((usage[$1] as? Int) ?? 0) })
                }
            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                   let piece = delta["text"] as? String {
                    text += piece
                    onText(text)
                }
            case "message_delta":
                if let delta = event["delta"] as? [String: Any], delta["stop_reason"] as? String == "refusal" {
                    throw ClaudeError.refused
                }
            case "error":
                throw ClaudeError.http(status, line)
            default:
                break
            }
        }
        return text
    }

    nonisolated(unsafe) private static var loggedRateLimits = false

    /// The rate limits once per launch, and every time one is hit, to see how much room live assist has.
    private static func logRateLimits(_ response: URLResponse, status: Int) {
        guard let response = response as? HTTPURLResponse, status == 429 || !loggedRateLimits else { return }
        loggedRateLimits = true
        let limits = response.allHeaderFields.compactMap { key, value -> String? in
            let name = "\(key)".lowercased()
            return name.contains("ratelimit") || name == "retry-after" ? "\(name)=\(value)" : nil
        }.sorted()
        Log.info("CMS rate limits\(status == 429 ? " HIT" : ""): \(limits.isEmpty ? "none reported" : limits.joined(separator: ", "))")
    }

    /// Writes the fixed part of the prompt (the notes) to the prompt cache, so the first real answer
    /// doesn't wait for it. Returns the number of tokens written to or read from the cache.
    func prewarm(system: [SystemBlock]) async throws -> Int {
        let request = try makeRequest(body(system: system, user: "(prewarm)", maxTokens: 0, stream: false))
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw ClaudeError.http(status, String(decoding: data, as: UTF8.self)) }
        let usage = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["usage"] as? [String: Any]
        return ((usage?["cache_creation_input_tokens"] as? Int) ?? 0) + ((usage?["cache_read_input_tokens"] as? Int) ?? 0)
    }

    /// Refusal fallback is on for the models that support it; it reroutes a declined answer server-side.
    /// Foundry doesn't offer it.
    private var supportsFallback: Bool {
        !isFoundry && ["claude-opus-", "claude-fable-", "claude-sonnet-5-5"].contains { model.hasPrefix($0) }
    }

    private func body(system: [SystemBlock], user: String, maxTokens: Int, stream: Bool) -> [String: Any] {
        var body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            // Answers must come fast; the notes do the heavy lifting, not long reasoning.
            "output_config": ["effort": "low"],
            "system": system.map { block -> [String: Any] in
                var item: [String: Any] = ["type": "text", "text": block.text]
                // Meetings have long quiet stretches, so keep the notes cached for an hour, not 5 minutes.
                if block.cached { item["cache_control"] = ["type": "ephemeral", "ttl": "1h"] }
                return item
            },
            "messages": [["role": "user", "content": user]],
        ]
        if stream { body["stream"] = true }
        if supportsFallback { body["fallbacks"] = "default" }
        return body
    }

    private func makeRequest(_ body: [String: Any]) throws -> URLRequest {
        guard let url = URL(string: endpoint) else { throw ClaudeError.http(0, "Invalid endpoint: \(endpoint)") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        if isFoundry { request.setValue(apiKey, forHTTPHeaderField: "api-key") }
        request.setValue(isFoundry ? "2023-06-01" : "2026-10-21", forHTTPHeaderField: "anthropic-version")
        if supportsFallback { request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }
}

/// The Claude API key (or Foundry key), kept in the login keychain.
/// ANTHROPIC_API_KEY or ANTHROPIC_FOUNDRY_API_KEY overrides it (for the command line).
enum APIKeyStore {
    private static let service = "Recorder Claude API key"

    static func load() -> String? {
        for name in ["ANTHROPIC_API_KEY", "ANTHROPIC_FOUNDRY_API_KEY"] {
            if let key = ProcessInfo.processInfo.environment[name], !key.isEmpty { return key }
        }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecReturnData as String: true]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(query as CFDictionary)
        guard !key.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(key.utf8)
        SecItemAdd(item as CFDictionary, nil)
    }
}
