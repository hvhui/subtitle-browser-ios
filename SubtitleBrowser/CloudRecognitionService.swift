import Foundation
import Security

/// Cloud recognition engines (selectable in settings):
/// - Cloudflare: POST the audio file (raw bytes) to the user's own
///   Worker endpoint with a bearer token; the Worker runs Workers AI
///   `@cf/openai/whisper-large-v3-turbo` and returns JSON. Accepts
///   `{"text": "..."}` or a Workers AI style `{"result": {"text": ...}}`.
///   Worker example: `cloudflare-worker/worker.js` in the repo.
/// - Groq: multipart upload to Groq's OpenAI-compatible transcription
///   API, model `whisper-large-v3`, with the user's own API key.
///
/// No keys or endpoints are hard-coded. The Groq API key and the
/// Cloudflare bearer token live in the Keychain; the Worker URL is a
/// plain setting. Audio segments leave the device only when a cloud
/// engine is selected. Failures throw; the caller falls back to Apple
/// on-device recognition for that segment.
enum CloudRecognitionService {

    // MARK: - Settings storage

    static let workerURLKey = "cloudflareWorkerURL"
    private static let groqKeyAccount = "groqAPIKey"
    private static let cloudflareTokenAccount = "cloudflareWorkerToken"

    static var workerURL: String {
        get { UserDefaults.standard.string(forKey: workerURLKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: workerURLKey) }
    }
    static var groqAPIKey: String {
        get { Keychain.read(account: groqKeyAccount) ?? "" }
        set { Keychain.write(newValue, account: groqKeyAccount) }
    }
    static var cloudflareToken: String {
        get { Keychain.read(account: cloudflareTokenAccount) ?? "" }
        set { Keychain.write(newValue, account: cloudflareTokenAccount) }
    }

    // MARK: - Transcribe

    static func transcribe(audioURL: URL, engine: RecognitionEngine,
                           languageCode: String) async throws -> String {
        switch engine {
        case .cloudflare:
            return try await transcribeCloudflare(audioURL: audioURL,
                                                  languageCode: languageCode)
        case .groq:
            return try await transcribeGroq(audioURL: audioURL,
                                            languageCode: languageCode)
        default:
            throw CloudError.message("不是云端引擎")
        }
    }

    private static func transcribeCloudflare(audioURL: URL,
                                             languageCode: String) async throws -> String {
        let urlString = workerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: urlString),
              url.scheme == "https" || url.scheme == "http" else {
            throw CloudError.message("还没填 Cloudflare Worker 地址（设置里填）")
        }
        let audio = try Data(contentsOf: audioURL)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue(mimeType(for: audioURL), forHTTPHeaderField: "Content-Type")
        request.setValue(languageCode, forHTTPHeaderField: "X-Language")
        let token = cloudflareToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = audio
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(response: response, data: data, service: "Cloudflare")
        guard let text = extractText(from: data) else {
            throw CloudError.message("Cloudflare 返回里没有 text 字段")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func transcribeGroq(audioURL: URL,
                                       languageCode: String) async throws -> String {
        let key = groqAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw CloudError.message("还没填 Groq API Key（设置里填）")
        }
        guard let url = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions") else {
            throw CloudError.message("Groq 地址无效")
        }
        let audio = try Data(contentsOf: audioURL)
        let boundary = "Curtain-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        field("model", "whisper-large-v3")
        field("language", languageCode)
        field("response_format", "json")
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(audioURL.lastPathComponent)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType(for: audioURL))\r\n\r\n".data(using: .utf8)!)
        body.append(audio)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)",
                         forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(response: response, data: data, service: "Groq")
        guard let text = extractText(from: data) else {
            throw CloudError.message("Groq 返回里没有 text 字段")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Helpers

    private static func check(response: URLResponse, data: Data,
                              service: String) throws {
        guard let http = response as? HTTPURLResponse else { return }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw CloudError.message("\(service) 拒绝了请求（HTTP \(http.statusCode)），检查令牌/Key")
        }
        if http.statusCode == 429 {
            throw CloudError.message("\(service) 免费额度或频率到限（HTTP 429）")
        }
        if http.statusCode >= 400 {
            let snippet = String(decoding: data.prefix(160), as: UTF8.self)
            throw CloudError.message("\(service) HTTP \(http.statusCode)：\(snippet)")
        }
    }

    /// Accepts {"text": ...}, {"result": {"text": ...}}, and
    /// {"result": "..."} shapes.
    private static func extractText(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else { return nil }
        if let text = dict["text"] as? String { return text }
        if let result = dict["result"] as? [String: Any],
           let text = result["text"] as? String { return text }
        if let result = dict["result"] as? String { return result }
        return nil
    }

    private static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "m4a", "mp4": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "ts": return "video/mp2t"
        default: return "application/octet-stream"
        }
    }

    enum CloudError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let text): return text }
        }
    }
}

/// Minimal Keychain wrapper for API keys/tokens (generic password,
/// this-device-only). Empty value deletes the item.
enum Keychain {
    private static let service = "com.cenjianing.subtitlebrowser"

    static func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ value: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return }
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attributes as CFDictionary, nil)
    }
}
