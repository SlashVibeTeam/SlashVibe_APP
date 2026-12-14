import Foundation
import SlashVibeDeviceProtocols

/// Latest-value box of the capability snapshot: the port's capability property is a synchronous read, reading the
/// latest-wins snapshot maintained jointly by the handshake and the capabilities stream.
final class DeviceRuntimeIPCCapabilityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DeviceRuntimeIPCCapabilities?

    func load() -> DeviceRuntimeIPCCapabilities? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func store(_ value: DeviceRuntimeIPCCapabilities) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    func clear() {
        lock.lock()
        value = nil
        lock.unlock()
    }
}
