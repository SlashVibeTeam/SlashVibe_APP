/// The system log subsystem of every process of the app. Writers log under it and the problem report reads by it, so a
/// line written under another subsystem would be missing from reports.
public enum LogSubsystem {
    public static let identifier = "ai.slashvibe.desktop"
}
