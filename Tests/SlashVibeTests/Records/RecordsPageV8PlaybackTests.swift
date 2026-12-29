import Foundation
import SlashVibeDeviceProtocols
import SlashVibeApplication
import SlashVibeDomain
import Testing
@testable import SlashVibeApp

@Suite
@MainActor
struct RecordsPageV8PlaybackTests {
    @Test
    func scrubPreviewPersistsUntilMatchingSeekCompletes() {
        var state = RecordsWaveformScrubState()

        state.update(fraction: 0.8)
        let generation = state.end(fraction: 0.8)

        #expect(state.previewFraction == 0.8)

        state.completeSeek(generation: generation)

        #expect(state.previewFraction == nil)
    }

    @Test
    func metaControlOwnsPlayPauseAndCloseLifecycle() async throws {
        let fixture = makeFixture()
        let model = fixture.model
        await model.load()

        await model.togglePlayback(for: fixture.record)
        #expect(model.playback?.recordID == fixture.record.id)
        #expect(model.playback?.isPlaying == true)

        await model.togglePlayback(for: fixture.record)
        #expect(model.playback?.isPlaying == false)

        model.stopPlayback()
        #expect(model.playback == nil)
        #expect(fixture.player.stopCount == 1)
    }

    @Test
    func seekingToEndClosesPlaybackInsteadOfLeavingPausedZeroState() async {
        let fixture = makeFixture()
        let model = fixture.model
        await model.load()
        await model.togglePlayback(for: fixture.record)

        await model.seekPlayback(for: fixture.record, to: 10)

        #expect(model.playback == nil)
        #expect(fixture.player.seekCount == 0)
        #expect(fixture.player.stopCount == 1)
    }

    @Test
    func retentionStopsPlaybackWhenTheRowDisappears() async throws {
        let record = makeRecord(fileName: "playing.wav")
        let url = URL(fileURLWithPath: "/tmp/playing.wav")
        let store = PlaybackRecordStore(records: [record], urls: ["playing.wav": url])
        let history = DictationHistoryCoordinator(store: store)
        let player = PlaybackDouble(durations: [url: 10])
        let model = RecordsPageModel(coordinator: history, audioPlayer: player, waveformReader: StubWaveformReader())
        await model.load()
        let observer = Task { await model.observeHistory() }
        defer { observer.cancel() }
        await model.togglePlayback(for: record)
        #expect(model.playback != nil)
        await history.applyRetention(days: 7, now: record.createdAt.addingTimeInterval(8 * 86_400))
        try #require(await eventuallyHolds { await MainActor.run { model.playback == nil } })
        #expect(player.stopCount == 1)
    }

    @Test(.bug(id: "clipboard-false-success", "A rejected clipboard write was reported as copied"))
    func aFailedClipboardWriteReportsFailure() {
        let model = RecordsPageModel(
            coordinator: DictationHistoryCoordinator(store: PlaybackRecordStore(records: [], urls: [:])),
            audioPlayer: PlaybackDouble(durations: [:]), waveformReader: StubWaveformReader(),
            writeClipboard: { _ in false })
        model.copyText("transcript")
        #expect(model.uiState.toast?.kind == .copyFailed)
    }

    @Test(.bug(id: "clipboard-retry-delivery", "A successful retry claimed the clipboard held the transcript"))
    func failedCopyAfterRetryLeavesTheTranscriptAvailable() async {
        let record = DictationRecord(id: UUID(), createdAt: Date(), duration: 1, rawText: "",
                                     polishedText: nil, audioFileName: "retry.wav", audioBytes: 128)
        let store = PlaybackRecordStore(records: [record], urls: [:])
        let history = DictationHistoryCoordinator(store: store, retryEngine: SuccessfulRetry())
        let model = RecordsPageModel(coordinator: history, audioPlayer: PlaybackDouble(durations: [:]),
                                     waveformReader: StubWaveformReader(), writeClipboard: { _ in false })
        await model.load()
        await model.retryRecord(record)
        #expect(model.uiState.toast?.kind == .retryCopyFailed)
        #expect(model.uiState.records.first?.rawText == "transcript")
    }

    private struct SuccessfulRetry: DictationTranscriptionRetrier {
        func transcribe(pcm: Data, sampleRate: Int) async throws -> VoiceTranscriptResult {
            VoiceTranscriptResult(original: "transcript", polished: "transcript")
        }
    }

    private func makeFixture() -> (
        record: DictationRecord,
        player: PlaybackDouble,
        model: RecordsPageModel
    ) {
        let record = makeRecord(fileName: "record.wav")
        let url = URL(fileURLWithPath: "/tmp/record.wav")
        let store = PlaybackRecordStore(
            records: [record],
            urls: ["record.wav": url]
        )
        let player = PlaybackDouble(durations: [url: 10])
        return (record, player, makeModel(store: store, player: player))
    }

    private func makeModel(
        store: PlaybackRecordStore,
        player: PlaybackDouble
    ) -> RecordsPageModel {
        RecordsPageModel(
            coordinator: DictationHistoryCoordinator(store: store),
            audioPlayer: player,
            waveformReader: StubWaveformReader()
        )
    }
}

private struct StubWaveformReader: DictationAudioWaveformSource {
    func peaks(url: URL, barCount: Int) throws -> [Float] {
        [Float](repeating: 0.5, count: barCount)
    }
}

private final class PlaybackDouble: DictationAudioPlaybackPort, @unchecked Sendable {
    private let durations: [URL: TimeInterval]
    private var currentURL: URL?
    private var state: DictationPlaybackState?
    private(set) var stopCount = 0
    private(set) var seekCount = 0

    init(durations: [URL: TimeInterval]) {
        self.durations = durations
    }

    func togglePlayback(url: URL) -> DictationPlaybackState? {
        guard let duration = durations[url] else {
            state = nil
            currentURL = nil
            return nil
        }
        let currentTime = currentURL == url ? state?.currentTime ?? 0 : 0
        let isPlaying = currentURL == url ? !(state?.isPlaying ?? false) : true
        currentURL = url
        state = DictationPlaybackState(
            isPlaying: isPlaying,
            currentTime: currentTime,
            duration: duration
        )
        return state
    }

    func seekPlayback(url: URL, to time: TimeInterval) -> DictationPlaybackState? {
        seekCount += 1
        guard let duration = durations[url] else {
            state = nil
            currentURL = nil
            return nil
        }
        currentURL = url
        state = DictationPlaybackState(
            isPlaying: state?.isPlaying == true,
            currentTime: min(max(time, 0), duration),
            duration: duration
        )
        return state
    }

    func stopPlayback() {
        stopCount += 1
        currentURL = nil
        state = nil
    }

    func playbackState() -> DictationPlaybackState? {
        state
    }

    func finish() {
        currentURL = nil
        state = nil
    }
}

actor PlaybackRecordStore: DictationRecordStore {
    private var records: [DictationRecord]
    private let urls: [String: URL]

    init(records: [DictationRecord], urls: [String: URL]) {
        self.records = records
        self.urls = urls
    }

    func append(_ record: DictationRecord) {
        records.insert(record, at: 0)
    }

    func record(forID id: UUID) throws -> DictationRecord {
        guard let record = records.first(where: { $0.id == id }) else { throw DictationRecordError.recordNotFound }
        return record
    }

    func latestRecords() -> [DictationRecord] {
        records
    }

    func deleteRecord(id: UUID) throws {
        guard records.contains(where: { $0.id == id }) else {
            throw DictationRecordError.recordNotFound
        }
        records.removeAll { $0.id == id }
    }

    func deleteAllRecords() {
        records = []
    }

    func exportAudio(id: UUID, to destination: URL) throws {
        throw DictationRecordError.persistenceFailed
    }

    func audioFileURL(forFileName fileName: String) -> URL? {
        urls[fileName]
    }

    func updateRecord(
        id: UUID,
        rawText: String,
        polishedText: String?,
        attemptCount: Int,
        polishChanged: Bool?,
        polishStatus: VoicePolishStatus?,
        serverSessionID: String?,
        variant: String?,
        secondPass: String?,
        interrupted: Bool = false
    ) throws -> DictationRecord {
        guard let record = records.first(where: { $0.id == id }) else {
            throw DictationRecordError.recordNotFound
        }
        return DictationRecord(id: id, createdAt: record.createdAt, duration: record.duration, rawText: rawText,
                               polishedText: polishedText, audioFileName: record.audioFileName)
    }

    func loadAudioPCM(for record: DictationRecord) -> DictationAudioPCM? {
        DictationAudioPCM(data: Data([1, 0]), sampleRate: 16_000)
    }
}

private func makeRecord(fileName: String) -> DictationRecord {
    DictationRecord(
        id: UUID(),
        createdAt: Date(timeIntervalSince1970: 1),
        duration: 10,
        rawText: "Delivered text",
        polishedText: nil,
        audioFileName: fileName
    )
}
