import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure

@MainActor
enum RecordsComposition {
    struct Bundle {
        let store: SQLiteDictationRecordStore
        let audioRecorder: WAVDictationAudioRecorder
        let audioPlayer: AVDictationAudioPlayer
        let audioWaveformReader: AVDictationAudioWaveformReader

        func makeHistory(retryEngine: any DictationTranscriptionRetrier) -> DictationHistoryCoordinator {
            DictationHistoryCoordinator(store: store, retryEngine: retryEngine) { message in
                SlashVibeLog.log(message, category: .voice, level: .error)
            }
        }
    }

    static func make(database: AppSQLiteDatabase) -> Bundle {
        let store = SQLiteDictationRecordStore(database: database)
        let audioRecorder = WAVDictationAudioRecorder()
        let audioPlayer = AVDictationAudioPlayer()
        let audioWaveformReader = AVDictationAudioWaveformReader()
        return Bundle(
            store: store,
            audioRecorder: audioRecorder,
            audioPlayer: audioPlayer,
            audioWaveformReader: audioWaveformReader
        )
    }
}
