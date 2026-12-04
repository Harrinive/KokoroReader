import Foundation

public struct VoiceDescriptor: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public enum TTSError: LocalizedError, Sendable {
    case invalidURL(String)
    case serviceUnavailable(String)
    case httpError(Int, String)
    case invalidResponse(String)
    case emptyAudio

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let url): return "Invalid TTS service URL: \(url)"
        case .serviceUnavailable(let msg): return "Kokoro TTS service unavailable: \(msg)"
        case .httpError(let code, let body): return "TTS HTTP \(code): \(body)"
        case .invalidResponse(let msg): return "Invalid TTS response: \(msg)"
        case .emptyAudio: return "TTS returned empty audio"
        }
    }
}

/// Extensible TTS backend protocol.
/// Implement this protocol to support additional local or cloud TTS services alongside Kokoro-FastAPI.
public protocol TTSProvider: Sendable {
    var displayName: String { get }

    func checkHealth() async -> Bool
    func fetchVoices() async throws -> [VoiceDescriptor]
    func synthesize(text: String, voice: String, speed: Double) async throws -> SynthesizedAudio
}
