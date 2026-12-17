import Foundation

public enum DisplayMode: String, Sendable, Equatable, Codable {
    case multiTaskBoard
    case audioWaveform
    case blank
    case booting
    case error
    case tokenAudit
    case fault
    case recovery
}

public struct DisplayFaultSnapshot: Sendable, Equatable, Codable {
    public var severity: Int
    public var isRecoverable: Bool
    public var title: String
    public var detail: String

    public init(
        severity: Int = 1,
        isRecoverable: Bool = true,
        title: String = "",
        detail: String = ""
    ) {
        self.severity = max(0, min(255, severity))
        self.isRecoverable = isRecoverable
        self.title = title
        self.detail = detail
    }
}

public struct DisplaySnapshot: Sendable, Equatable, Codable {
    public var sequence: UInt64
    public var mode: DisplayMode
    public var taskBoard: TaskBoardSnapshot?
    public var tokenAudit: TokenAuditSnapshot?
    public var tokenMetrics: TokenMetricsSnapshot?
    public var waveform: AudioWaveformSnapshot?
    public var fault: DisplayFaultSnapshot?
    public var generatedAt: Date

    public init(
        sequence: UInt64,
        mode: DisplayMode,
        taskBoard: TaskBoardSnapshot? = nil,
        tokenAudit: TokenAuditSnapshot? = nil,
        tokenMetrics: TokenMetricsSnapshot? = nil,
        waveform: AudioWaveformSnapshot? = nil,
        fault: DisplayFaultSnapshot? = nil,
        generatedAt: Date = Date()
    ) {
        self.sequence = sequence
        self.mode = mode
        self.taskBoard = taskBoard
        self.tokenAudit = tokenAudit
        self.tokenMetrics = tokenMetrics
        self.waveform = waveform
        self.fault = fault
        self.generatedAt = generatedAt
    }
}
