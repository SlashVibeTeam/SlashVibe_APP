import SlashVibeDomain

enum DictionaryEditorContext: Equatable {
    case add
    case edit(UserDictionaryEntry)

    var id: String {
        switch self {
        case .add:
            return "add"
        case .edit(let entry):
            return "edit-\(entry.id)"
        }
    }

    var isEditing: Bool {
        if case .edit = self { return true }
        return false
    }

    var entry: UserDictionaryEntry? {
        if case .edit(let entry) = self { return entry }
        return nil
    }
}
