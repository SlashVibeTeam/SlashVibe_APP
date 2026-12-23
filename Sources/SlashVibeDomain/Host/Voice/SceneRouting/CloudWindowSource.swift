import Foundation

/// A cloud capture needs a verified input location. Plugin collectors without that
/// guarantee cannot be used as an implicit full-window fallback.
public protocol CloudWindowSource: SceneEnvironmentSource {
    func cloudInputRegion() async -> HostScreenRect?
    func cloudText(in region: HostScreenRect) async -> HostScreenTextContext?
}

public protocol CloudWindowOCRSource: HostScreenLineSource {
    func captureLines(in region: HostScreenRect) async -> HostScreenLinesCaptureResult
}
