public enum POSIXCDCConnectionError: Error, Equatable, Sendable {
    case openFailed(String)
    case advisoryLockFailed(String, Int32)
    case exclusiveAccessFailed(String, Int32)
    case configureFailed(Int32)
    case notOpen
    case writeFailed(Int32)
    case writeTimedOut
    case receiveBufferOverflow
    case unhandledMixedAudio
}
