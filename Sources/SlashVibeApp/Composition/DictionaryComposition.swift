import SlashVibeApplication
import SlashVibeInfrastructure

enum DictionaryComposition {
    struct Bundle {
        let store: SQLiteUserDictionaryStore
        let coordinator: UserDictionaryCoordinator
        let language: Task<BundledDictationLanguageSource, Never>
    }

    static func make(database: AppSQLiteDatabase) -> Bundle {
        let store = SQLiteUserDictionaryStore(database: database)
        let coordinator = UserDictionaryCoordinator(store: store)
        return Bundle(store: store, coordinator: coordinator, language: Task { BundledDictationLanguageSource.load() })
    }
}
