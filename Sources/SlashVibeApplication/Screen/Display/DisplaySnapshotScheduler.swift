import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

struct DisplaySnapshotSchedulerMetricsSummary: Sendable, Equatable {
    var sampleCount: Int
    var coalescedRequestCount: Int
    var maximumCoalescedRequestCount: Int
    var maximumPendingMilliseconds: UInt64
}

struct DisplaySnapshotSchedulerMetrics: Sendable {
    private static let sampleCapacity = 32
    private static let reportingIntervalNanoseconds: UInt64 = 60_000_000_000

    private var firstSampleUptimeNanoseconds: UInt64?
    private var summary = DisplaySnapshotSchedulerMetricsSummary(
        sampleCount: 0,
        coalescedRequestCount: 0,
        maximumCoalescedRequestCount: 0,
        maximumPendingMilliseconds: 0
    )

    mutating func record(
        pendingMilliseconds: UInt64,
        coalescedRequestCount: Int,
        nowUptimeNanoseconds: UInt64
    ) -> DisplaySnapshotSchedulerMetricsSummary? {
        if firstSampleUptimeNanoseconds == nil {
            firstSampleUptimeNanoseconds = nowUptimeNanoseconds
        }
        summary.sampleCount += 1
        summary.coalescedRequestCount += max(0, coalescedRequestCount)
        summary.maximumCoalescedRequestCount = max(
            summary.maximumCoalescedRequestCount,
            coalescedRequestCount
        )
        summary.maximumPendingMilliseconds = max(
            summary.maximumPendingMilliseconds,
            pendingMilliseconds
        )

        let elapsed = nowUptimeNanoseconds &- (firstSampleUptimeNanoseconds ?? nowUptimeNanoseconds)
        guard summary.sampleCount >= Self.sampleCapacity
                || elapsed >= Self.reportingIntervalNanoseconds else {
            return nil
        }
        let completed = summary
        self = Self()
        return completed
    }
}
