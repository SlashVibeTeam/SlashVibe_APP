/// The system log subsystem of every process of the app. Writers log under it and the problem report reads by it, so a
/// line written under another subsystem would be missing from reports.
///
/// The report trusts the name: a build may log under it only if its lines keep to the logging rule
/// (docs/architecture/layer-guidance.md, section "Logging and diagnostics injection"). `ai.slashvibe.desktop` must not
/// be used again, because builds that logged user content wrote under it. If a shipped build ever breaks the rule, the
/// name must change again.
public enum LogSubsystem {
    public static let identifier = "ai.slashvibe.desktop.v2"
}
