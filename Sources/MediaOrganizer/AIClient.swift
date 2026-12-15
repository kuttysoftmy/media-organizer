import Foundation

struct AISuggestion: Equatable {
    let group: MediaGroup
    let tags: [String]
    /// True only for clean JSON replies. Loose pattern matches (weak
    /// models echoing the prompt) must never override a rules move.
    let strict: Bool
}

enum AIClientError: LocalizedError, Equatable {
    case badURL(String)
    case httpStatus(Int)
    case parseFailed
    case modelMissing
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .badURL(let value): return "URL thappu: \(value)"
        case .httpStatus(let code): return "AI server error: HTTP \(code)"
        case .parseFailed: return "AI reply parse panna mudiyala"
        case .modelMissing: return "Model illa. Settings-la model name kudukanum"
        case .emptyResponse: return "AI empty reply kuduthuchu"
        }
    }
}

protocol AIProviderClient {
    func suggest(for fileURL: URL, settings: Settings) async throws -> AISuggestion
    func testConnection(settings: Settings) async throws -> String
    /// Lists models the provider offers (Ollama /api/tags, Custom /models).
    func fetchModels(settings: Settings) async throws -> [FetchedModel]
}

struct FetchedModel: Equatable {
    let name: String
    let isVisionLikely: Bool

    /// Dropdown label: vision models get a marker so they are easy to pick.
    var displayName: String { isVisionLikely ? "\(name)  • vision" : name }
}

enum ModelCatalog {
    private static let visionPatterns = [
        "llava", "bakllava", "moondream", "minicpm-v", "cogvlm", "internvl",
        "pixtral", "blip", "vision", "multimodal", "gemma3",
        "-vl", "vl-", "vl:", "2.5vl", "2vl", "3vl",
    ]

    static func isVisionModel(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return visionPatterns.contains { lowered.contains($0) }
    }

    static func makeFetched(_ names: [String]) -> [FetchedModel] {
        names.map { FetchedModel(name: $0, isVisionLikely: isVisionModel($0)) }
    }

    /// Sensible default: vision-capable first when images will be sent,
    /// otherwise simply the first model in the provider list. Among
    /// vision models, strong instruction-followers (qwen-vl, then llava)
    /// beat echo-prone ones (moondream) regardless of list order.
    static func preferred(_ models: [FetchedModel], preferVision: Bool) -> String? {
        if preferVision {
            let vision = models.filter(\.isVisionLikely)
            if let best = vision.min(by: { visionRank($0.name) < visionRank($1.name) }) {
                return best.name
            }
        }
        return models.first?.name
    }

    private static func visionRank(_ name: String) -> Int {
        let lowered = name.lowercased()
        if lowered.contains("qwen"), lowered.contains("vl") { return 0 }
        if lowered.contains("llava") { return 1 }
        return 2
    }
}

enum AIClientFactory {
    static func client(for provider: AIProvider) -> (any AIProviderClient)? {
        switch provider {
        case .off: return nil
        case .ollama: return OllamaClient()
        case .custom: return CustomURLClient()
        }
    }
}

enum SuggestionParser {
    private struct DTO: Decodable {
        let group: String
        let tags: [String]?
    }

    /// Extracts the first {...} JSON object from AI text and maps its
    /// "group" onto a known MediaGroup (aliases like "screenshot" allowed).
    /// Strict JSON yields strict=true. A loose `"group": value` pattern
    /// (weak models that echo instead of emitting JSON) yields
    /// strict=false — usable as a guess, never as a correction.
    static func parse(_ text: String) throws -> AISuggestion {
        if let start = text.firstIndex(of: "{"),
           let end = text.lastIndex(of: "}"), start < end,
           let data = text[start...end].data(using: .utf8),
           let dto = try? JSONDecoder().decode(DTO.self, from: data),
           let group = MediaGroup(aiName: dto.group) {
            let tags = (dto.tags ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return AISuggestion(group: group, tags: Array(tags.prefix(6)), strict: true)
        }
        if let group = groupFromPattern(text) {
            return AISuggestion(group: group, tags: [], strict: false)
        }
        throw AIClientError.parseFailed
    }

    private static func groupFromPattern(_ text: String) -> MediaGroup? {
        let lowered = text.lowercased()
        guard let range = lowered.range(of: "group") else { return nil }
        let rest = lowered[range.upperBound...]
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        let after = rest[rest.index(after: colon)...]
        let capture = after
            .split(whereSeparator: { $0 == "," || $0 == "}" || $0 == "\"" || $0 == "\n" })
            .first.map(String.init) ?? ""
        let cleaned = capture.trimmingCharacters(
            in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
        return MediaGroup(aiName: cleaned)
    }

    static func prompt(for fileURL: URL) -> String {
        let ext = (fileURL.lastPathComponent as NSString).pathExtension
        return """
        You organize one downloaded file. File name: \(fileURL.lastPathComponent)
        Extension: \(ext.isEmpty ? "(none)" : ext)
        Reply with ONLY a JSON object like {"group":"Images","tags":["screenshot"]}
        group must be exactly one of: Images, Screenshots, Videos, Music, Documents, Archives, Apps, Code, Other.
        tags: up to 4 short lowercase words about what this file likely is.
        """
    }

    static func session(timeoutInterval: TimeInterval = 20) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutInterval
        config.timeoutIntervalForResource = timeoutInterval + 10
        return URLSession(configuration: config)
    }

    static func imageBase64(for fileURL: URL, maxBytes: Int = 5_000_000) -> String? {
        guard let data = try? Data(contentsOf: fileURL), data.count <= maxBytes else { return nil }
        return data.base64EncodedString()
    }

    static func mimeType(for fileURL: URL) -> String {
        switch (fileURL.lastPathComponent as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        default: return "image/jpeg"
        }
    }
}

/// Local Ollama: POST /api/chat, model list from GET /api/tags.
struct OllamaClient: AIProviderClient {
    func suggest(for fileURL: URL, settings: Settings) async throws -> AISuggestion {
        let base = settings.ollamaURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: base + "/api/chat") else {
            throw AIClientError.badURL(base)
        }
        let model = try await resolveModel(base: base, settings: settings)
        var message: [String: Any] = [
            "role": "user",
            "content": SuggestionParser.prompt(for: fileURL),
        ]
        let isImage = Classifier.group(forFileName: fileURL.lastPathComponent) == .images
        if settings.sendImageToAI, isImage,
           let b64 = SuggestionParser.imageBase64(for: fileURL) {
            message["images"] = [b64]
        }
        let body: [String: Any] = [
            "model": model,
            "stream": false,
            "messages": [message],
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        // Image inference on CPU models legitimately takes >8s (qwen-vl
        // measured ~19s). Background callers never block moves anyway.
        let timeout: TimeInterval = message["images"] != nil ? 30 : 10
        let (data, response) = try await SuggestionParser.session(timeoutInterval: timeout).data(for: request)
        try checkHTTP(response)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any],
              let content = message["content"] as? String, !content.isEmpty
        else { throw AIClientError.emptyResponse }
        return try SuggestionParser.parse(content)
    }

    func testConnection(settings: Settings) async throws -> String {
        let models = try await fetchModels(settings: settings)
        guard !models.isEmpty else { throw AIClientError.modelMissing }
        let picked = ModelCatalog.preferred(models, preferVision: settings.sendImageToAI) ?? ""
        return "Ollama connected. Models: \(models.count) (using: \(picked))"
    }

    func fetchModels(settings: Settings) async throws -> [FetchedModel] {
        let base = settings.ollamaURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: base + "/api/tags") else {
            throw AIClientError.badURL(base)
        }
        let (data, response) = try await SuggestionParser.session().data(from: url)
        try checkHTTP(response)
        return Self.parseTags(data)
    }

    static func parseTags(_ data: Data) -> [FetchedModel] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]]
        else { return [] }
        return ModelCatalog.makeFetched(models.compactMap { $0["name"] as? String })
    }

    private func resolveModel(base: String, settings: Settings) async throws -> String {
        let wanted = settings.ollamaModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !wanted.isEmpty { return wanted }
        let models = try await fetchModels(settings: settings)
        guard let picked = ModelCatalog.preferred(models, preferVision: settings.sendImageToAI) else {
            throw AIClientError.modelMissing
        }
        return picked
    }

    private func checkHTTP(_ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw AIClientError.httpStatus(http.statusCode)
        }
    }
}

/// Any OpenAI-compatible endpoint (e.g. EasyCLIProxyAPI on localhost):
/// POST {base}/chat/completions, GET {base}/models for the test button.
struct CustomURLClient: AIProviderClient {
    func suggest(for fileURL: URL, settings: Settings) async throws -> AISuggestion {
        let base = normalizedBase(settings.customURL)
        let model = try await resolveModel(settings: settings)
        guard let url = URL(string: base + "/chat/completions") else {
            throw AIClientError.badURL(base)
        }

        var content: Any = SuggestionParser.prompt(for: fileURL)
        var sendsImage = false
        let isImage = Classifier.group(forFileName: fileURL.lastPathComponent) == .images
        if settings.sendImageToAI, isImage,
           let b64 = SuggestionParser.imageBase64(for: fileURL) {
            sendsImage = true
            content = [
                ["type": "text", "text": SuggestionParser.prompt(for: fileURL)],
                ["type": "image_url",
                 "image_url": ["url": "data:\(SuggestionParser.mimeType(for: fileURL));base64,\(b64)"]],
            ] as [Any]
        }
        let body: [String: Any] = [
            "model": model,
            "messages": [["role": "user", "content": content]],
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let key = settings.customAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let timeout: TimeInterval = sendsImage ? 30 : 10
        let (data, response) = try await SuggestionParser.session(timeoutInterval: timeout).data(for: request)
        try checkHTTP(response)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let text = message["content"] as? String, !text.isEmpty
        else { throw AIClientError.emptyResponse }
        return try SuggestionParser.parse(text)
    }

    func testConnection(settings: Settings) async throws -> String {
        let models = try await fetchModels(settings: settings)
        guard !models.isEmpty else { throw AIClientError.modelMissing }
        let picked = ModelCatalog.preferred(models, preferVision: settings.sendImageToAI) ?? ""
        return "Connected. Models: \(models.count) (using: \(picked))"
    }

    func fetchModels(settings: Settings) async throws -> [FetchedModel] {
        let base = normalizedBase(settings.customURL)
        guard let url = URL(string: base + "/models") else {
            throw AIClientError.badURL(base)
        }
        var request = URLRequest(url: url)
        let key = settings.customAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await SuggestionParser.session().data(for: request)
        try checkHTTP(response)
        return Self.parseModels(data)
    }

    static func parseModels(_ data: Data) -> [FetchedModel] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["data"] as? [[String: Any]]
        else { return [] }
        return ModelCatalog.makeFetched(models.compactMap { $0["id"] as? String })
    }

    private func resolveModel(settings: Settings) async throws -> String {
        let wanted = settings.customModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !wanted.isEmpty { return wanted }
        let models = try await fetchModels(settings: settings)
        guard let picked = ModelCatalog.preferred(models, preferVision: settings.sendImageToAI) else {
            throw AIClientError.modelMissing
        }
        return picked
    }

    private func normalizedBase(_ raw: String) -> String {
        var base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if base.hasSuffix("/chat/completions") {
            base = String(base.dropLast("/chat/completions".count))
        }
        return base
    }

    private func checkHTTP(_ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw AIClientError.httpStatus(http.statusCode)
        }
    }
}
