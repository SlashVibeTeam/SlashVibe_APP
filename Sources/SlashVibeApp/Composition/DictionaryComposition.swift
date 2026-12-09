import SlashVibeApplication
import SlashVibeInfrastructure

@MainActor
enum DictionaryComposition {
    struct Bundle {
        let store: SQLiteUserDictionaryStore
        let coordinator: UserDictionaryCoordinator
        let language: BundledDictationLanguageSource
    }

    static func make(database: AppSQLiteDatabase) -> Bundle {
        let store = SQLiteUserDictionaryStore(database: database)
        let coordinator = UserDictionaryCoordinator(store: store)
        return Bundle(store: store, coordinator: coordinator, language: .load())
    }
}
