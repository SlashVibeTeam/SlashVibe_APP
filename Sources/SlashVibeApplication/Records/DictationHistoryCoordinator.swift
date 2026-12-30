import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Application-layer entry for recording terminal states of a dictation session.
/// Capture hands ordinary dictation outcomes to this protocol; the implementation decides which are recorded and in what status (docs/modules/VoiceInput/voice-session-state.md "failure retrieval seam").
/// Returns the newly created DictationRecord (a terminal state whose append succeeded); terminal states that are not recorded (cancelled /
/// discardedEmpty for headless-shell audio, append failure) return nil.
public protocol DictationSessionRecorder: Sendable {
    @discardableResult
    func recordSession(_ completion: VoiceSessionCompletion) async -> DictationRecord?
    func canRetryRecord(_ record: DictationRecord) async -> Bool
    func hasSavedRecording(_ record: DictationRecord) async -> Bool
}

/// Manual retry engine for failed records (one-shot transcription).
public protocol DictationTranscriptionRetrier: Sendable {
    func transcribe(pcm: Data, sampleRate: Int) async throws -> VoiceTranscriptResult
}

/// Precondition failure for manual retry.
public enum DictationHistoryRetryError: Error, Sendable, Equatable {
    case recordNotFound
    case notPendingRetry
    case retryEngineUnavailable
    case audioMissing
}

/// A single writer commits history for the dashboard and records page after persistence.
public actor DictationHistoryCoordinator {
    public struct Snapshot: Equatable, Sendable {
        public let records: [DictationRecord]
        public let isLoading: Bool

        public static let empty = Snapshot(records: [], isLoading: false)
    }

    private let snapshots = AsyncStreamFanout<Snapshot>(retainsLatest: true)
    private var revision: UInt64 = 0
    private var loadID: UUID?
    private var state = Snapshot.empty {
        didSet {
            revision &+= 1
            snapshots.yield(state)
        }
    }

    public nonisolated var snapshot: Snapshot { snapshots.retainedValue ?? .empty }

    private let store: any DictationRecordStore
    private let logHandler: @Sendable (String) -> Void
    private let retryEngine: (any DictationTranscriptionRetrier)?

    public init(
        store: any DictationRecordStore,
        retryEngine: (any DictationTranscriptionRetrier)? = nil,
        logHandler: (@Sendable (String) -> Void)? = nil
    ) {
        self.store = store
        self.retryEngine = retryEngine
        self.logHandler = logHandler ?? { _ in }
        snapshots.yield(.empty)
    }

    public nonisolated func makeSnapshotStream() -> AsyncStream<Snapshot> {
        snapshots.subscribe(.bufferingNewest(1))
    }

    public func load() async throws {
        let id = UUID()
        loadID = id
        state = Snapshot(records: state.records, isLoading: true)
        do {
            // A take, deletion or retry can finish during the read. Fetch again to
            // include both the older rows on disk and the concurrent change.
            while loadID == id {
                let reading = revision
                let records = try await store.latestRecords()
                guard revision == reading else { continue }
                loadID = nil
                state = Snapshot(records: records, isLoading: false)
            }
        } catch {
            if loadID == id {
                loadID = nil
                state = Snapshot(records: state.records, isLoading: false)
            }
            throw error
        }
    }

    public func deleteRecord(id: UUID) async throws {
        try await store.deleteRecord(id: id)
        state = Snapshot(
            records: state.records.filter { $0.id != id },
            isLoading: state.isLoading
        )
    }

    public func deleteAllRecords() async throws {
        try await store.deleteAllRecords()
        state = Snapshot(records: [], isLoading: state.isLoading)
    }

    /// Zero keeps all history. A retention day is a fixed 24 hours, including across DST.
    public func applyRetention(days: Int, now: Date = Date()) async {
        guard days > 0 else { return }
        do {
            try await deleteRecords(createdBefore: now.addingTimeInterval(-Double(days) * 86_400))
        } catch {
            logHandler("Record retention cleanup failed: \(error)")
            // A deletion may have committed before its audio cleanup failed.
            do { try await load() }
            catch { logHandler("Reload after partial retention cleanup failed: \(error)") }
        }
    }

    public nonisolated func exportAudio(id: UUID, to destination: URL) async throws {
        do { try await store.exportAudio(id: id, to: destination) }
        catch {
            logHandler("Recording export failed: \(LogErrorLabel.describe(error))")
            throw error
        }
    }

    /// Retention period: deletes records whose start time is earlier than `cutoff` (together with their audio), then commits a snapshot once. Returns the number of records deleted.
    @discardableResult
    public func deleteRecords(createdBefore cutoff: Date) async throws -> Int {
        let expired = try await store.latestRecords().filter { $0.createdAt < cutoff }
        guard !expired.isEmpty else { return 0 }
        var removed = Set<UUID>()
        defer {
            if !removed.isEmpty {
                state = Snapshot(records: state.records.filter { !removed.contains($0.id) }, isLoading: state.isLoading)
            }
        }
        for record in expired {
            try await store.deleteRecord(id: record.id)
            removed.insert(record.id)
        }
        return removed.count
    }

    public nonisolated func audioFileURL(for record: DictationRecord) async -> URL? {
        guard let fileName = record.audioFileName else { return nil }
        return await store.audioFileURL(forFileName: fileName)
    }

    // MARK: - terminal state -> record mapping

    /// Success: text + audio; too short: trace only; failure: audio pending; no speech detected: head-shell audio is stored as "recording empty".
    /// Terminal states that are cancelled / whose audio was not written to disk are not recorded (transparency is carried by the overlay's immediate prompt).
    /// Returns the newly created record (a terminal state whose append succeeded); returns nil if not recorded or the append failed.
    @discardableResult
    public nonisolated func recordSession(_ completion: VoiceSessionCompletion) async -> DictationRecord? {
        let record: DictationRecord
        switch completion.kind {
        case .delivered(let result, let outcome):
            // Only store polished text separately when polishChanged == true (with no change / fallback, the delivered text is the original, and the read side shows a single column)
            let polishedText = result.polishChanged == true ? result.polished : nil
            record = DictationRecord(
                id: UUID(),
                createdAt: completion.startedAt,
                duration: completion.recordDuration,
                rawText: result.original,
                polishedText: polishedText,
                audioFileName: completion.audio?.fileName,
                audioBytes: completion.audio?.byteCount,
                polishChanged: result.polishChanged,
                polishStatus: result.polishStatus,
                serverSessionID: completion.serverSessionID,
                variant: completion.variant,
                secondPass: completion.secondPass,
                // Clipboard delivery has no actual receiving app, so the frontmost app at capture time is not recorded as the source.
                sourceContext: outcome == .copiedToClipboard ? nil : completion.sourceContext
            )
        case .discardedTooShort:
            record = DictationRecord(
                id: UUID(),
                createdAt: completion.startedAt,
                duration: completion.recordDuration,
                rawText: "",
                polishedText: nil,
                audioFileName: nil,
                serverSessionID: completion.serverSessionID,
                variant: completion.variant,
                secondPass: nil,
                sourceContext: completion.sourceContext
            )
        case .failed(let failure):
            guard let audio = completion.audio else { return nil }
            record = DictationRecord(
                id: UUID(),
                createdAt: completion.startedAt,
                duration: completion.recordDuration,
                rawText: "",
                polishedText: nil,
                audioFileName: audio.fileName,
                audioBytes: audio.byteCount,
                serverSessionID: completion.serverSessionID,
                noSpeech: failure.isNoSpeechVerdict,
                variant: completion.variant,
                secondPass: completion.secondPass,
                sourceContext: completion.sourceContext
            )
        case .recognitionInterrupted(let partial):
            // Recognition interrupted: the first-half final text + the full recording are archived (interrupted flag, status derived from content
            // as recognitionInterrupted, retryable); with no audio (side channel not enabled / write failed) no record is stored
            guard let audio = completion.audio else { return nil }
            record = DictationRecord(
                id: UUID(),
                createdAt: completion.startedAt,
                duration: completion.recordDuration,
                rawText: partial?.original ?? "",
                polishedText: nil,
                audioFileName: audio.fileName,
                audioBytes: audio.byteCount,
                serverSessionID: completion.serverSessionID,
                interrupted: true,
                variant: completion.variant,
                secondPass: completion.secondPass,
                sourceContext: completion.sourceContext
            )
        case .discardedEmpty:
            // No speech detected: the full audio is stored as a "recording empty" record (replayable for checking, no retry); with no audio (side channel not enabled / write failed) not stored
            guard let audio = completion.audio else { return nil }
            record = DictationRecord(
                id: UUID(),
                createdAt: completion.startedAt,
                duration: completion.recordDuration,
                rawText: "",
                polishedText: nil,
                audioFileName: audio.fileName,
                audioBytes: audio.byteCount,
                serverSessionID: completion.serverSessionID,
                noSpeech: true,
                variant: completion.variant,
                secondPass: completion.secondPass,
                sourceContext: completion.sourceContext
            )
        case .cancelled:
            return nil
        case .deliveredToScreen, .tutorialPreview:
            // The Screen's Other round only backfills the device and does not enter local dictation records.
            return nil
        }

        do {
            try await store.append(record)
        } catch {
            // A record is a side-channel product of dictation: a store failure is only traced and does not affect the main dictation path
            logHandler("dictation record append failed: \(error)")
            return nil
        }
        // Persistence is complete even if the history window cannot redraw yet.
        await include(record)
        return record
    }

    private func include(_ record: DictationRecord) {
        var records = state.records
        // A concurrent load may already include this row. Independent stores
        // can finish their writes in a different order from the two takes.
        guard !records.contains(where: { $0.id == record.id }) else { return }
        let index = records.firstIndex { $0.createdAt <= record.createdAt } ?? records.endIndex
        records.insert(record, at: index)
        state = Snapshot(records: Array(records.prefix(DictationRecordLimit.maxRecords)), isLoading: state.isLoading)
    }

    public nonisolated func hasSavedRecording(_ record: DictationRecord) async -> Bool {
        guard record.hasPlayableAudio, let fileName = record.audioFileName else { return false }
        do {
            let stored = try await store.record(forID: record.id)
            guard stored.hasPlayableAudio, stored.audioFileName == fileName else { return false }
            return await store.audioFileURL(forFileName: fileName) != nil
        } catch {
            logHandler("dictation recording verification failed: \(error)")
            return false
        }
    }

    // MARK: - Manual retry

    /// States a manual retry accepts. A recognition-interrupted record keeps the full recording, so it retries like a failed one:
    /// a successful retry delivers it and a failed one leaves it interrupted (the marker is kept, see `updateRecord`).
    private static let retryableStatuses: Set<DictationRecordStatus> = [.failedPendingRetry, .recognitionInterrupted]

    public func canRetryRecord(_ record: DictationRecord) async -> Bool {
        guard retryEngine != nil, Self.retryableStatuses.contains(record.status),
              record.hasPlayableAudio, let fileName = record.audioFileName,
              state.records.contains(where: { $0.id == record.id }) else { return false }
        return await store.audioFileURL(forFileName: fileName) != nil
    }

    /// In-place transition: success -> the record is promoted to delivered (text enters the list, audio is kept, the interrupt marker is cleared);
    /// still failing -> the record keeps its state (failed-pending or recognition-interrupted), attempt count + 1.
    /// The delivery action on success (copy to clipboard) is performed by the UI layer.
    @discardableResult
    public func retryRecord(id: UUID) async throws -> DictationRecord {
        guard let index = state.records.firstIndex(where: { $0.id == id }) else {
            throw DictationHistoryRetryError.recordNotFound
        }
        let record = state.records[index]
        guard Self.retryableStatuses.contains(record.status) else {
            throw DictationHistoryRetryError.notPendingRetry
        }
        guard let retryEngine else {
            throw DictationHistoryRetryError.retryEngineUnavailable
        }
        guard let pcm = await store.loadAudioPCM(for: record) else {
            throw DictationHistoryRetryError.audioMissing
        }

        do {
            let result = try await retryEngine.transcribe(pcm: pcm.data, sampleRate: pcm.sampleRate)
            let polishedText = result.polishChanged == true ? result.polished : nil
            let updated = try await store.updateRecord(
                id: id,
                rawText: result.original,
                polishedText: polishedText,
                attemptCount: record.attemptCount + 1,
                polishChanged: result.polishChanged,
                polishStatus: result.polishStatus,
                serverSessionID: result.serverSessionID,
                variant: result.variant ?? record.variant,
                secondPass: result.secondPass,
                interrupted: false
            )
            replaceSnapshotRecord(updated)
            return updated
        } catch {
            // Still failing: stay pending and accumulate the attempt count; a failure of the accumulation itself is only traced and does not mask the original error.
            // serverSessionID keeps its original value (the retry produced no new text, and the record still points to the server session that produced the current text).
            if let updated = try? await store.updateRecord(
                id: id,
                rawText: record.rawText,
                polishedText: record.polishedText,
                attemptCount: record.attemptCount + 1,
                polishChanged: record.polishChanged,
                polishStatus: record.polishStatus,
                serverSessionID: record.serverSessionID,
                variant: record.variant,
                secondPass: record.secondPass,
                interrupted: record.interrupted
            ) {
                replaceSnapshotRecord(updated)
            } else {
                logHandler("dictation record retry-attempt accounting failed: \(LogErrorLabel.describe(error))")
            }
            throw error
        }
    }

    // MARK: - Internal

    private func replaceSnapshotRecord(_ updated: DictationRecord) {
        guard let index = state.records.firstIndex(where: { $0.id == updated.id }) else { return }
        var records = state.records
        records[index] = updated
        state = Snapshot(records: records, isLoading: state.isLoading)
    }
}

extension DictationHistoryCoordinator: DictationSessionRecorder {}
