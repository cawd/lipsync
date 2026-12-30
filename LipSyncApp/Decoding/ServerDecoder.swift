import Foundation

struct ServerDecoder: LipDecoder {
    private let configuration: @Sendable () throws -> ServerConfiguration
    private let session: URLSession

    init() {
        self.init(configuration: { try .current() })
    }

    init(configuration: @escaping @Sendable () throws -> ServerConfiguration, session: URLSession = transport) {
        self.configuration = configuration
        self.session = session
    }

    private static let transport: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil
        settings.httpCookieStorage = nil
        settings.timeoutIntervalForRequest = 40
        settings.timeoutIntervalForResource = 50
        return URLSession(configuration: settings, delegate: NoRedirects(), delegateQueue: nil)
    }()

    struct Health: Decodable {
        let status: String
        let mock: Bool
        let audio: Bool?
        let cleanup: Bool?
    }

    func checkConnection() async throws -> Health {
        var request = try request(for: "health", server: configuration())
        request.timeoutInterval = 8
        let health: Health = try await read(request)
        guard health.status == "ok" else { throw DecodeError.invalidResponse }
        return health
    }

    func decode(_ clip: MouthClip, context: String) async throws -> DecodeResult {
        let server = try configuration()
        let recent = server.includeContext ? String(context.suffix(240)) : ""
        let upload = try request(for: "v1/decode", server: server, clip: clip, fields: ["context": recent])
        let result: DecodeResult = try await read(upload)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw DecodeError.server("No words detected. Try again.") }
        var seen = Set([text])
        let alternatives = result.alternatives.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        return DecodeResult(text: text, alternatives: Array(alternatives.prefix(2)), mock: result.mock,
                            original: result.original)
    }

    enum CorrectionTraining: String, Decodable, Sendable { case started, queued, saved }

    func correct(_ clip: MouthClip, phrase: String, original: String) async throws -> CorrectionTraining {
        struct Receipt: Decodable {
            let saved: Bool
            let training: CorrectionTraining
        }
        let server = try configuration()
        guard !server.token.isEmpty else { throw DecodeError.unauthorized }
        let phrase = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...240).contains(phrase.unicodeScalars.count) else {
            throw DecodeError.server("Enter a phrase of up to 240 characters.")
        }
        let fields = ["phrase": phrase, "original": String(original.unicodeScalars.prefix(240))]
        let upload = try request(for: "v1/correct", server: server,
                                 clip: MouthClip(frames: clip.frames), fields: fields)
        let receipt: Receipt = try await read(upload)
        guard receipt.saved else { throw DecodeError.invalidResponse }
        return receipt.training
    }

    func calibrate(_ clip: MouthClip, index: Int, phrase: String) async throws {
        let upload = try request(for: "v1/calibrate", server: configuration(), clip: clip,
                                 fields: ["index": String(index), "phrase": phrase])
        _ = try await send(upload)
    }

    func trainingRequest<T: Decodable>(_ path: String, post: Bool = false) async throws -> T {
        var work = try request(for: path, server: configuration())
        if post {
            work.httpMethod = "POST"
            work.httpBody = Data()
            work.setValue("0", forHTTPHeaderField: "Content-Length")
        }
        return try await read(work)
    }

    private func request(for path: String, server: ServerConfiguration,
                         clip: MouthClip? = nil, fields: [String: String] = [:]) throws -> URLRequest {
        var request = URLRequest(url: server.url.appendingPathComponent(path))
        if !server.token.isEmpty {
            request.setValue("Bearer " + server.token, forHTTPHeaderField: "Authorization")
        }
        guard let clip else { return request }
        try clip.validate()
        let boundary = "LipSync-" + UUID().uuidString
        var body = Data()
        func append(_ value: String) { body.append(contentsOf: value.utf8) }
        func startFile(_ name: String, _ filename: String) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n")
            append("Content-Type: application/octet-stream\r\n\r\n")
        }
        for (name, value) in fields.merging(["speaker": "parker"], uniquingKeysWith: { _, b in b }) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        startFile("frames", "frames.gray")
        for frame in clip.frames { body.append(frame) }
        append("\r\n")
        if let audio = clip.audio {
            startFile("audio", "audio.pcm")
            body.append(audio)
            append("\r\n")
        }
        append("--\(boundary)--\r\n")
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    private func read<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data = try await send(request)
        guard let result = try? JSONDecoder().decode(T.self, from: data) else { throw DecodeError.invalidResponse }
        return result
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw DecodeError.invalidResponse }
        if http.statusCode == 401 || http.statusCode == 403 { throw DecodeError.unauthorized }
        guard (200..<300).contains(http.statusCode) else {
            struct Failure: Decodable { let detail: String }
            let detail = try? JSONDecoder().decode(Failure.self, from: data).detail
            throw DecodeError.server(detail.map { String($0.prefix(160)) } ?? "Server error (\(http.statusCode)).")
        }
        return data
    }
}

// Never send the clip or the authorization header to a redirect destination.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
