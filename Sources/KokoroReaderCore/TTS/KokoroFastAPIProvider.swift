import Foundation

/// TTSProvider backed by a local `Kokoro-FastAPI` server (default `http://127.0.0.1:8880`).
/// Uses `/dev/captioned_speech` with `response_format: "pcm"` (24 kHz mono Int16) and `stream: false`
/// per sentence for minimal time-to-first-audio and exact sample-level word timestamps.
public final class KokoroFastAPIProvider: TTSProvider, @unchecked Sendable {
    public let displayName = "Kokoro-FastAPI"

    private let baseURLProvider: @Sendable () -> String
    private let session: URLSession

    public init(baseURLProvider: @escaping @Sendable () -> String) {
        self.baseURLProvider = baseURLProvider
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 120
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    public convenience init(baseURL: String = "http://127.0.0.1:8880") {
        self.init(baseURLProvider: { baseURL })
    }

    public func checkHealth() async -> Bool {
        guard let url = endpointURL("/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        do {
            let (_, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse {
                return (200..<300).contains(http.statusCode)
            }
            return false
        } catch {
            return false
        }
    }

    public func fetchVoices() async throws -> [VoiceDescriptor] {
        guard let url = endpointURL("/v1/audio/voices") else {
            throw TTSError.invalidURL(baseURLProvider())
        }
        let (data, resp) = try await session.data(from: url)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            throw TTSError.httpError(code, String(data: data, encoding: .utf8) ?? "")
        }

        // Kokoro-FastAPI may return {"voices": ["af_heart", ...]} OR {"voices": [{"id": "af_heart", "name": "..."}, ...]}
        if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rawVoices = json["voices"] as? [Any] {
            var voices: [VoiceDescriptor] = []
            for item in rawVoices {
                if let str = item as? String {
                    voices.append(VoiceDescriptor(id: str, name: str))
                } else if let obj = item as? [String: Any],
                          let id = obj["id"] as? String {
                    let name = (obj["name"] as? String) ?? id
                    voices.append(VoiceDescriptor(id: id, name: name))
                }
            }
            return voices.sorted { $0.id < $1.id }
        }
        throw TTSError.invalidResponse("Unexpected /v1/audio/voices payload")
    }

    public func synthesize(text: String, voice: String, speed: Double) async throws -> SynthesizedAudio {
        guard let url = endpointURL("/dev/captioned_speech") else {
            throw TTSError.invalidURL(baseURLProvider())
        }

        struct RequestPayload: Encodable {
            let model: String
            let input: String
            let voice: String
            let speed: Double
            let response_format: String
            let stream: Bool
            let return_timestamps: Bool
        }

        struct ResponsePayload: Decodable {
            let audio: String
            let audio_format: String?
            let timestamps: [WordTimestamp]?
        }

        let payload = RequestPayload(
            model: "kokoro",
            input: text,
            voice: voice,
            speed: min(4.0, max(0.25, speed)),
            response_format: "pcm",
            stream: false,
            return_timestamps: true
        )

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(payload)

        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch is CancellationError {
            throw CancellationError()
        } catch let err as URLError where err.code == .cancelled {
            throw CancellationError()
        } catch {
            throw TTSError.serviceUnavailable(error.localizedDescription)
        }

        guard let http = resp as? HTTPURLResponse else {
            throw TTSError.invalidResponse("Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw TTSError.httpError(http.statusCode, body)
        }

        let decoded = try JSONDecoder().decode(ResponsePayload.self, from: data)
        guard let pcm = Data(base64Encoded: decoded.audio), !pcm.isEmpty else {
            throw TTSError.emptyAudio
        }

        return SynthesizedAudio(
            pcmData: pcm,
            sampleRate: 24_000,
            timestamps: decoded.timestamps ?? []
        )
    }

    private func endpointURL(_ path: String) -> URL? {
        let trimmed = baseURLProvider().trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return URL(string: trimmed + path)
    }
}
