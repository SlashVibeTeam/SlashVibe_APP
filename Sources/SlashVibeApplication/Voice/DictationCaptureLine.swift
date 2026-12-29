import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Capture-line start result; the runner maps it onto existing transitions (permissionDenied / captureStartFailed)
/// without adding new state-machine events.
enum CaptureLineStartOutcome {
    case started
    case permissionDenied
    case captureStartFailed
    /// The session was superseded during startup (cancel / a new keyDown advanced the generation): abandon silently, no transition.
    case superseded
}

/// Capture line: owns the physical capture of a single dictation: route preparation, permission gate, start/stop, device tone notification, recording side-channel persistence and capture metering.
///
/// Constraints (docs/modules/VoiceInput/capture-settlement.md "Capture Line Component"):
/// - Capture start and stop are driven only by user input; this type is unaware of session state-machine progress.
/// - The local reader starts as soon as capture opens. Only its bounded upload buffer waits for recognition.
@VoiceCaptureActor
final class DictationCaptureLine {
    private let audioInputSource: any AudioInputSource
    private let audioRecorder: (any DictationAudioRecorder)?
    private let sleepClock: any SleepClock
    /// When capture runs on the device microphone, reports capture start and stop to the device; nil when the host has no device to notify.
    private let recordingCue: (any DictationRecordingCuePort)?
    private let logHandler: @Sendable (String, LogLevel) -> Void

    private(set) var buffer: DictationAudioBuffer?
    private var recordingSession: (any DictationAudioRecordingSession)?
    private var opening: Task<AsyncThrowingStream<AudioChunk, Error>, Error>?
    private var previousStop: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    /// true = stop intent has been expressed or finalization has taken over; used to tell an unexpected audio-pump termination apart from the finalization path.
    private var captureEndExpected = false
    /// This capture has reported start to the device and has not yet reported stop.
    private var recordingCueOpen = false

    /// Sample rate declared for this capture (the recording side-channel and the ASR upload share the same source); nil = not started.
    private(set) var sampleRate: Int?

    /// Recording start/stop of this capture: capture actually started → stop intent. Very-short discard is judged by this duration
    ///(`VoiceSessionCompletion.sessionDuration` is the settlement wall clock including handshake and finalization wait; the two must not be mixed).
    private var recordingStartedAt: ContinuousClock.Instant?
    private var recordingEndedAt: ContinuousClock.Instant?

    /// Recording duration of this capture (seconds); nil = capture not started. Frozen after stop, no longer grows with the wall clock.
    var recordedDuration: TimeInterval? {
        guard let startedAt = recordingStartedAt else { return nil }
        let duration = startedAt.duration(to: recordingEndedAt ?? .now).components
        return max(0, Double(duration.seconds) + Double(duration.attoseconds) / 1e18)
    }

    init(
        audioInputSource: any AudioInputSource,
        audioRecorder: (any DictationAudioRecorder)?,
        sleepClock: any SleepClock,
        recordingCue: (any DictationRecordingCuePort)? = nil,
        logHandler: @escaping @Sendable (String, LogLevel) -> Void
    ) {
        self.audioInputSource = audioInputSource
        self.audioRecorder = audioRecorder
        self.sleepClock = sleepClock
        self.recordingCue = recordingCue
        self.logHandler = logHandler
    }

    // MARK: - Start

    /// Start one capture: route preparation → permission gate → start capture (retry once on failure, redoing route preparation before the retry)
    /// → recording side-channel persistence. `shouldContinue` checks at every await resume point that the session is still alive,
    /// preventing a late task from starting a capture that has been superseded (cancel / new keyDown during the permission prompt).
    func begin(
        source: PhysicalControlSourceKind,
        recordAudio: Bool,
        sampleRate: Int,
        willStart: @VoiceCaptureActor () -> Void = {},
        onInputLoss: @escaping @VoiceCaptureActor () async -> Void = {},
        shouldContinue: @VoiceCaptureActor () -> Bool
    ) async -> CaptureLineStartOutcome {
        // The input source has no per-attempt stop token. Reuse it only after a cancelled open
        // has returned and been stopped, even if the source ignored cancellation.
        await previousStop?.value
        guard shouldContinue() else { return .superseded }
        previousStop = nil
        self.sampleRate = sampleRate
        if let routable = audioInputSource as? any RoutableAudioInputSource {
            await routable.prepare(for: source)
            guard shouldContinue() else { return .superseded }
        }

        // The microphone permission gate precedes capture: when unauthorized, engine start throws directly, and the permission prompt is asynchronous —
        // starting capture first would show the user "recording failed" instead of the permission prompt/dialog.
        switch audioInputSource.currentRecordPermissionStatus() {
        case .denied:
            return .permissionDenied
        case .undetermined:
            let granted = await audioInputSource.requestRecordPermission()
            guard shouldContinue() else { return .superseded }
            if granted != .granted { return .permissionDenied }
        case .granted:
            break
        }
        guard shouldContinue() else { return .superseded }

        willStart()
        let stream: AsyncThrowingStream<AudioChunk, Error>
        do {
            stream = try await openMicrophone(sampleRate: sampleRate)
        } catch {
            logHandler("capture start failed: \(error)", .error)
            guard shouldContinue() else { return .superseded }
            opening = nil
            if let routable = audioInputSource as? any RoutableAudioInputSource {
                await routable.prepare(for: source)
                guard shouldContinue() else { return .superseded }
            }
            try? await sleepClock.sleep(for: .milliseconds(200))
            guard shouldContinue() else { return .superseded }
            do {
                stream = try await openMicrophone(sampleRate: sampleRate)
            } catch {
                logHandler("capture start retry failed: \(error)", .error)
                guard shouldContinue() else { return .superseded }
                opening = nil
                return .captureStartFailed
            }
        }
        guard shouldContinue() else { return .superseded }
        opening = nil
        recordingStartedAt = .now

        // The recording side-channel shares its source with the ASR line: persist only after capture is confirmed available; sample rate matches what is sent
        if recordAudio {
            recordingSession = audioRecorder?.startRecording(sampleRate: sampleRate)
        }
        let buffer = DictationAudioBuffer()
        self.buffer = buffer
        reader = Task { [weak self, recordingSession, logHandler] in
            let endedNormally = await buffer.record(stream, to: recordingSession, log: logHandler)
            guard let self, self.buffer === buffer else { return }
            self.reader = nil
            if !endedNormally || !self.captureEndExpected { await onInputLoss() }
        }
        // Stop arrived before startup completed (keyUp received during the permission prompt / start retry; endCapture already
        // set the flag): stop as soon as startup completes, closing off "the microphone cannot be turned off"; buffered chunks can still be drained by the audio pump.
        // Such a round never actually recorded, so it does not report start to the device.
        if captureEndExpected {
            await stopIfNotEnded()
        } else {
            await openRecordingCue(shouldContinue: shouldContinue)
        }
        return .started
    }

    private func openMicrophone(sampleRate: Int) async throws -> AsyncThrowingStream<AudioChunk, Error> {
        let task = Task { [audioInputSource] in
            try Task.checkCancellation()
            return try await audioInputSource.startCapture(sampleRate: sampleRate)
        }
        opening = task
        return try await task.value
    }

    // MARK: - Stop and finalization

    /// Mark immediately, even before the permission prompt or route startup returns. Stopping an
    /// unopened source would clear its forced route and could select the wrong microphone on resume.
    func endCapture() async {
        captureEndExpected = true
        markRecordingEnded()
        guard buffer != nil else { return }
        if let stopTask {
            await stopTask.value
            return
        }
        let task = Task {
            await audioInputSource.stopCapture()
            if let recordingEndedAt {
                let delay = VoiceCaptureSessionRunner.elapsedMilliseconds(recordingEndedAt.duration(to: .now))
                logHandler("capture stopped requestToStopMs=\(delay)", .debug)
            }
            await closeRecordingCue()
        }
        stopTask = task
        await task.value
    }

    func stopIfNotEnded() async {
        await endCapture()
    }

    private func markRecordingEnded() {
        if recordingEndedAt == nil {
            recordingEndedAt = .now
        }
    }

    /// Only a capture actually running on the device microphone notifies the device; a round that fell back to another microphone plays no tone.
    private func openRecordingCue(shouldContinue: @VoiceCaptureActor () -> Bool) async {
        guard let recordingCue,
              let routable = audioInputSource as? any RoutableAudioInputSource,
              await routable.isCapturingFromDeviceMicrophone(), shouldContinue(), !captureEndExpected
        else { return }
        recordingCueOpen = true
        await recordingCue.recordingStarted()
    }

    /// Stop is reported only after capture stops, so the device produces the recognition result after the stop tone.
    private func closeRecordingCue() async {
        guard recordingCueOpen else { return }
        recordingCueOpen = false
        await recordingCue?.recordingStopped()
    }

    /// The source closes its stream on stop. Never wait for transport to finish a recoverable recording.
    func drainRecording() async {
        await endCapture()
        await reader?.value
    }

    var isEmptyCapture: Bool {
        recordingSession != nil && buffer?.totalBytes == 0
    }

    /// Measured duration of persisted audio (s16le mono byte conversion, same basis as record-page playback).
    /// Returns nil for a header-only file (≤44 bytes) or no file; the caller falls back to the session wall clock.
    func audioDuration(of file: DictationAudioFile?) -> TimeInterval? {
        guard let file, let sampleRate,
              file.byteCount > DictationAudioFile.wavHeaderByteCount
        else { return nil }
        return TimeInterval(file.byteCount - DictationAudioFile.wavHeaderByteCount)
            / TimeInterval(sampleRate * 2)
    }

    func finishAudio(retention: DictationAudioRetention) async -> DictationAudioFile? {
        guard let session = recordingSession else { return nil }
        recordingSession = nil
        guard let file = await session.finish(retention: retention) else {
            logHandler("dictation audio recording dropped (empty or write failed)", .warning)
            return nil
        }
        return file
    }

    func discardAudio() async {
        guard let session = recordingSession else { return }
        recordingSession = nil
        await session.discard()
    }

    // MARK: - Session boundaries

    func resetForNewSession() {
        buffer = nil
        recordingSession = nil
        stopTask = nil
        captureEndExpected = false
        sampleRate = nil
        recordingStartedAt = nil
        recordingEndedAt = nil
    }

    func reset() async {
        if let opening {
            self.opening = nil
            opening.cancel()
            previousStop = Task { [audioInputSource] in
                if case .success = await opening.result { await audioInputSource.stopCapture() }
            }
        }
        buffer?.stopUpload()
        await drainRecording()
        buffer = nil
        recordingStartedAt = nil
        recordingEndedAt = nil
    }
}
