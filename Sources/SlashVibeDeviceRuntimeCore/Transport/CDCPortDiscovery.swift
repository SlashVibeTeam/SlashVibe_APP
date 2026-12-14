import Darwin
import Foundation

public enum CDCPortDiscovery {
    /// Firmware USB identity: the normal app and the standalone Recovery share VID/PID and are distinguished by the product string.
    /// Layout source: firmware repo `components/bsp/src/usb_device/descriptors.c`.
    static let slashVibeVendorID: UInt16 = IOKitPluginDisplayBulkConnection.vendorID
    static let slashVibeScreenProductID: UInt16 = IOKitPluginDisplayBulkConnection.productID
    static let dashboardProductName = "SlashVibe V1"

    public static func discoverCandidatePaths() -> [String] {
        filterCandidatePaths(
            serialCandidates: IOKitSerialPortEnumerator.candidates(),
            legacyGlobPaths: glob("/dev/cu.usbmodem*") + glob("/dev/cu.*SLASHVIBE*")
        )
    }

    /// Primary candidates are collected by the VID/PID traced through IOKit; the name-match fallback only adds paths not yet seen, and the same physical board
    /// does not produce duplicate candidates (the factory MAC serial appears in the serial path name of old firmware; the current firmware's path name is the plain MAC).
    static func filterCandidatePaths(
        serialCandidates: [CDCPortCandidate],
        legacyGlobPaths: [String]
    ) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        let matched = serialCandidates.filter {
            $0.vendorID == slashVibeVendorID && $0.productID == slashVibeScreenProductID
        }
        for path in prioritize(matched).map(\.path) where seen.insert(path).inserted {
            ordered.append(path)
        }
        for path in legacyCandidatePaths(legacyGlobPaths) where seen.insert(path).inserted {
            ordered.append(path)
        }
        return ordered
    }

    /// Normal app first, Recovery after; within a group, sorted lexicographically by path for determinism.
    static func prioritize(_ candidates: [CDCPortCandidate]) -> [CDCPortCandidate] {
        candidates.sorted {
            let lhsPriority = $0.productName == dashboardProductName ? 0 : 1
            let rhsPriority = $1.productName == dashboardProductName ? 0 : 1
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
            return $0.path < $1.path
        }
    }

    /// A serial path name containing the product string is the only clue of old firmware (the current firmware's path name is the plain MAC serial number).
    static func legacyCandidatePaths(_ paths: [String]) -> [String] {
        Set(paths).filter { path in
            URL(fileURLWithPath: path).lastPathComponent.lowercased().contains("slashvibe")
        }.sorted()
    }

    static func glob(_ pattern: String) -> [String] {
        var result = glob_t()
        defer { globfree(&result) }
        guard Darwin.glob(pattern, 0, nil, &result) == 0,
              let glPathv = result.gl_pathv else {
            return []
        }
        return (0..<Int(result.gl_pathc)).compactMap { index in
            glPathv[index].map { String(cString: $0) }
        }
    }
}
