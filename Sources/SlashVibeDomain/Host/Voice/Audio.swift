import Foundation

public enum AudioInputPermissionStatus: Sendable, Equatable {
    case undetermined
    case granted
    case denied
}

public struct AudioEncodingDescriptor: Sendable, Equatable {
    public let sampleRate: Int
    public let channelCount: Int
    public let encoding: String

    public init(sampleRate: Int, channelCount: Int, encoding: String) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.encoding = encoding
    }

    public static let deepgramLinear16 = AudioEncodingDescriptor(
        sampleRate: 16_000,
        channelCount: 1,
        encoding: "linear16"
    )
}

public struct AudioChunk: Sendable, Equatable {
    public let data: Data
    public let format: AudioEncodingDescriptor
    public let sequenceNumber: Int64

    public init(data: Data, format: AudioEncodingDescriptor, sequenceNumber: Int64) {
        self.data = data
        self.format = format
        self.sequenceNumber = sequenceNumber
    }
}

public struct AudioLevelSample: Sendable, Equatable {
    /// Unit-scale RMS retains dynamics above the device display's full-scale level.
    public let rms: Double
    public let level: Double
    public let peak: Double
    public let capturedAt: Date

    public init(rms: Double, peak: Double, capturedAt: Date = Date()) {
        self.rms = min(1, max(0, rms))
        self.level = min(1, self.rms * 10)
        self.peak = peak
        self.capturedAt = capturedAt
    }

    public init(level: Double, peak: Double, capturedAt: Date = Date()) {
        self.rms = level / 10
        self.level = level
        self.peak = peak
        self.capturedAt = capturedAt
    }
}

public protocol AudioInputSource: Sendable {
    var audioLevels: AsyncStream<AudioLevelSample> { get }
    func currentRecordPermissionStatus() -> AudioInputPermissionStatus
    func requestRecordPermission() async -> AudioInputPermissionStatus
    func startCapture(sampleRate: Int) async throws -> AsyncThrowingStream<AudioChunk, Error>
    func stopCapture() async
}

public protocol RoutableAudioInputSource: AudioInputSource {
    func prepare(for source: PhysicalControlSourceKind) async
    func consumeAudioRouteFallbackNotice() -> Bool
    /// Whether this capture actually opened the device's own microphone; false when it fell back to another microphone or no capture is running.
    func isCapturingFromDeviceMicrophone() async -> Bool
}

public extension RoutableAudioInputSource {
    func consumeAudioRouteFallbackNotice() -> Bool { false }
}
