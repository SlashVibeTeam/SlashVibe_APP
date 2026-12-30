import SlashVibeDeviceProtocols

public extension ScreenConnectionState {
    /// The screen firmware version a problem report states; nil with no real device connected, or when the device
    /// reports none. The simulated screen has no firmware.
    var reportedFirmwareVersion: String? {
        guard phase == .ready, !isLoopback, let version = deviceInfo?.firmwareVersion else { return nil }
        guard !version.isEmpty, version.lowercased() != "unknown" else { return nil }
        return version
    }
}
