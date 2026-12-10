import Foundation
import ImageIO

enum ImageGeneration: Equatable {
    case google, google21, google2, customGoogle(String), openAI

    var isGoogle: Bool { self != .openAI }

    var model: String {
        switch self {
        case .google: return "gemini-nano-banana-3"
        case .google21: return "gemini-nano-banana-2.1"
        case .google2: return "gemini-3.1-flash-image"
        case .customGoogle(let id): return id
        case .openAI: return "gpt-image-2.6-flare"
        }
    }

    var name: String {
        switch self {
        case .google: return "Nano Banana 3"
        case .google21: return "Nano Banana 2.1"
        case .google2: return "Nano Banana 2"
        case .customGoogle(let id): return id
        case .openAI: return "GPT Image 2.6 Flare"
        }
    }

    struct GoogleModel: Decodable {
        let name: String
        let displayName: String?
        var id: String { String(name.split(separator: "/").last ?? "") }
        var label: String { "\(displayName ?? id) · \(id)" }
        var isImageModel: Bool { id.hasPrefix("gemini-") && (id.contains("nano-banana") || id.contains("-image")) }
    }

    static func googleCatalog(key: String, session: URLSession = .shared) async throws -> [GoogleModel] {
        struct Page: Decodable { let models: [GoogleModel]?; let nextPageToken: String? }
        guard !key.isEmpty else { return [] }
        var results: [GoogleModel] = []
        var pageToken: String?
        var visited = Set<String>()
        var ids = Set<String>()
        repeat {
            var components = URLComponents(string: "https://generativelanguage.googleapis.com/v1beta/models")!
            components.queryItems = [URLQueryItem(name: "pageSize", value: "1000")]
            if let pageToken { components.queryItems?.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            var request = URLRequest(url: components.url!, timeoutInterval: 8)
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            let (data, response) = try await fetch(request, session: session)
            guard let status = (response as? HTTPURLResponse)?.statusCode else { throw catalogFailure(0) }
            guard status == 200 else { throw catalogFailure(status) }
            let page = try JSONDecoder().decode(Page.self, from: data)
            results += (page.models ?? []).filter { $0.isImageModel && ids.insert($0.id).inserted }
            pageToken = page.nextPageToken.flatMap { !$0.isEmpty && visited.insert($0).inserted ? $0 : nil }
        } while pageToken != nil
        return results
    }

    struct OpenAIResponse: Decodable {
        struct Item: Decodable { let b64_json: Data? }
        let data: [Item]
    }

    struct ErrorResponse: Decodable {
        struct Detail: Decodable { let message: String }
        let error: Detail
    }

    struct Response: Decodable {
        struct Part: Decodable {
            let type: String?
            let data: Data?
            let mime_type: String?
        }
        struct Step: Decodable { let content: [Part]? }
        let steps: [Step]?
        let output_image: Part?
    }

    func generate(prompt: String, key: String, folder: URL, timeout: Int?, reference: URL? = nil, session: URLSession = .shared) async throws -> URL {
        guard !key.isEmpty else { throw Failure(tr("Вставь API-ключ провайдера.", "Enter the provider's API key.")) }
        let edits = self == .openAI && reference != nil
        let endpoint = isGoogle ? "https://generativelanguage.googleapis.com/v1beta/interactions"
            : "https://api.openai.com/v1/images/" + (edits ? "edits" : "generations")
        var request = URLRequest(url: URL(string: endpoint)!)
        request.timeoutInterval = timeout.map(TimeInterval.init) ?? session.configuration.timeoutIntervalForResource
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let sample = try reference.map { try Self.readReference($0) }
        if isGoogle {
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            var input = [["type": "text", "text": prompt]]
            if let sample {
                input.append(["type": "image", "mime_type": sample.mime, "data": sample.bytes.base64EncodedString()])
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "input": input, "store": false])
        } else {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            if let sample {
                let boundary = UUID().uuidString
                request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
                var body = Data()
                for (name, value) in [("model", model), ("prompt", prompt), ("output_format", "png")] {
                    body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
                }
                body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"reference.\(sample.ext)\"\r\nContent-Type: \(sample.mime)\r\n\r\n".utf8))
                body.append(sample.bytes)
                body.append(Data("\r\n--\(boundary)--\r\n".utf8))
                request.httpBody = body
            } else {
                request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "prompt": prompt, "n": 1, "output_format": "png"])
            }
        }
        try Task.checkCancellation()
        let (data, http) = try await Self.fetch(request, session: session)
        try Task.checkCancellation()
        guard let status = (http as? HTTPURLResponse)?.statusCode else { throw Failure(tr("Нет ответа от API генерации.", "No response from the image API.")) }
        let decoder = JSONDecoder()
        guard (200..<300).contains(status) else {
            let error = try? decoder.decode(ErrorResponse.self, from: data)
            throw Failure(error?.error.message.replacingOccurrences(of: key, with: tr("[ключ скрыт]", "[key redacted]")) ?? "API: HTTP \(status).")
        }
        let image: Data
        let ext: String
        if isGoogle {
            let response = try decoder.decode(Response.self, from: data)
            guard let part = response.output_image ?? response.steps?.flatMap({ $0.content ?? [] }).last(where: { $0.type == "image" }),
                  let bytes = part.data, !bytes.isEmpty else { throw Failure(tr("Gemini API вернул ответ без картинки.", "Gemini API returned no image.")) }
            guard let format = ["image/png": "png", "image/jpeg": "jpg", "image/webp": "webp"][part.mime_type ?? ""] else {
                throw Failure(tr("Gemini API вернул неподдерживаемый формат картинки.", "Gemini API returned an unsupported image format."))
            }
            image = bytes
            ext = format
        } else {
            let response = try decoder.decode(OpenAIResponse.self, from: data)
            guard let bytes = response.data.first?.b64_json, !bytes.isEmpty else {
                throw Failure(tr("OpenAI API вернул ответ без картинки.", "OpenAI API returned no image."))
            }
            image = bytes
            ext = "png"
        }
        try Self.validate(image, expected: ext)
        try Task.checkCancellation()
        let file = folder.appendingPathComponent("Chernushka-\(UUID().uuidString.prefix(12)).\(ext)")
        try image.write(to: file, options: .withoutOverwriting)
        return file
    }

    static func saveCodexImage(_ data: Data, in folder: URL) throws -> URL {
        let formats = ["public.png": "png", "public.jpeg": "jpg", "org.webmproject.webp": "webp"]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source), let ext = formats[type as String],
              CGImageSourceGetStatus(source) == .statusComplete else {
            throw Failure(tr("Codex вернул неподдерживаемый или повреждённый файл.", "Codex returned an unsupported or corrupt image file."))
        }
        try validate(data, expected: ext)
        let file = folder.appendingPathComponent("Chernushka-\(UUID().uuidString.prefix(12)).\(ext)")
        try data.write(to: file, options: .withoutOverwriting)
        return file
    }

    static func readReference(_ reference: URL) throws -> (bytes: Data, mime: String, ext: String) {
        let ext = reference.pathExtension.lowercased()
        let formats = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "webp": "image/webp"]
        guard let mime = formats[ext] else {
            throw Failure(tr("Выбери образец в формате PNG, JPEG или WebP.", "Choose a PNG, JPEG, or WebP image."))
        }
        let file = try FileHandle(forReadingFrom: reference)
        defer { try? file.close() }
        let limit = 10 * 1024 * 1024
        let bytes = try file.read(upToCount: limit + 1) ?? Data()
        guard !bytes.isEmpty, bytes.count <= limit else {
            throw Failure(tr("Файл образца должен быть непустым и не больше 10 МБ.", "The reference file must be non-empty and at most 10 MB."))
        }
        try validate(bytes, expected: ext == "jpeg" ? "jpg" : ext)
        return (bytes, mime, ext)
    }

    private static func fetch(_ request: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {
        do { return try await session.data(for: request) }
        catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw Failure(tr("Не удалось подключиться к API. Проверьте интернет и повторите.",
                             "Could not reach the API. Check your connection and retry."))
        }
    }

    private static func catalogFailure(_ status: Int) -> Failure {
        switch status {
        case 401, 403: return Failure(tr("Google отклонил доступ. Проверьте API-ключ и разрешения проекта.",
                                          "Google denied access. Check the API key and project permissions."))
        case 429: return Failure(tr("Лимит Google API. Проверьте квоту или повторите позже.",
                                    "Google API rate limit. Check your quota or retry later."))
        default: return Failure(tr("Не удалось загрузить каталог Google. Повторите позже.",
                                   "Could not load the Google catalog. Retry later."))
        }
    }

    private static func validate(_ data: Data, expected: String) throws {
        let types = ["png": "public.png", "jpg": "public.jpeg", "webp": "org.webmproject.webp"]
        let failure = Failure(tr("Изображение повреждено или его формат не совпадает с объявленным.",
                                 "The image is corrupt or does not match its declared format."))
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source), type as String == types[expected],
              CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) > 0 else { throw failure }
        for index in 0..<CGImageSourceGetCount(source) {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  (1...8192).contains(width), (1...8192).contains(height),
                  let image = CGImageSourceCreateImageAtIndex(source, index, options),
                  image.dataProvider?.data != nil,
                  CGImageSourceGetStatusAtIndex(source, index) == .statusComplete else { throw failure }
        }
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
