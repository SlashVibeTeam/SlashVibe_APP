import Foundation

/// A provider accepts an activation from the consent owner so revocation takes effect even before asynchronous teardown.
/// An immediate request starts or coalesces a refresh and returns without waiting for external probes.
public protocol LivenessEvidenceOwner: MonitoringLifecycle {
    func activate(_ activation: AgentMonitoringActivation) async
    func probeOnce() async
}

extension LivenessEvidenceOwner {
    public func activate() async {
        await activate(AgentMonitoringActivation())
    }
}
