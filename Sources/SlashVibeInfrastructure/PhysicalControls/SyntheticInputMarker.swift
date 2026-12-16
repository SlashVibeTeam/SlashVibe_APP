import Foundation

/// Written to `eventSourceUserData` of every key event SlashVibe posts: the paste `FocusedTextTranscriptPublisher` posts,
/// the Esc, Return and undo `CGEventInputAdapter` posts, and the shortcuts, lone modifier keys and typed text
/// `KeymapStepPerformer` posts. `GlobalRightCommandPushToTalkSource` skips marked flags changes, so a device key mapped
/// to right Command never toggles dictation, and the shortcut recorder (`KeymapRecordingShield`) never records a marked event.
enum SyntheticInputMarker {
    static let value: Int64 = 0x53504253
}
