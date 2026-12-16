import Darwin

enum LocalSocketPeer {
    /// Peer PID (kernel-attested, via the `SOL_LOCAL` / `LOCAL_PEERPID` option; the Darwin headers
    /// do not export it to Swift, so the value follows sys/un.h). On failure (non-AF_LOCAL domain, etc.) → nil.
    static func pid(on fd: Int32) -> Int32? {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, Self.localSocketOptionLevel, Self.localPeerPIDOption, &pid, &length) == 0,
              pid > 0
        else { return nil }
        return pid
    }

    private static let localSocketOptionLevel: Int32 = 0 // SOL_LOCAL
    private static let localPeerPIDOption: Int32 = 0x002 // LOCAL_PEERPID
}
