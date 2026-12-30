import SlashVibeDeviceProtocols

let testScreenIdentity = "A1B2C3D4E5F6"
let otherScreenIdentity = "0102030405F6"

/// What the runtime reports for a connected Screen with that USB serial.
func connectedScreen(_ identity: String? = testScreenIdentity) -> ScreenConnectionState {
    ScreenConnectionState(phase: .ready, bindingGeneration: .init(rawValue: 4),
                          deviceInstanceIdentity: identity.map { .init(rawValue: $0) })
}
