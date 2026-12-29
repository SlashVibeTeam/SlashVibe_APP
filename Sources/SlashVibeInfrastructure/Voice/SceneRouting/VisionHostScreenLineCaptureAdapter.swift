import CoreGraphics
import CoreMedia
import Foundation
import os
import SlashVibeDeviceProtocols
import ScreenCaptureKit
import SlashVibeDomain
import Vision

/// Frozen-window visual line capture adapter (scene-routing.md "Window freezing and OCR").
///
/// Data flow: the `FrozenWindow` frozen at key-down → single-frame capture →
/// Vision OCR → block assembly (row/column clustering into blocks, per-block crop re-read, filter funnel; see `HostScreenLineBlockAssembly`).
/// Images live only in memory, are not written to disk and are not uploaded; only OCR text blocks leave this type.
/// All failures are mapped to `HostScreenLinesUnavailableReason` (explicitly no context), without throwing or silently retrying the window.
public final class VisionHostScreenLineCaptureAdapter: CloudWindowOCRSource {
    /// Overall budget for single-frame capture + OCR (no product semantics, merely a hang guard: the key-up deadline is expressed by the caller's cancellation).
    private let captureTimeout: Duration
    private static let cloudOCRBusy = OSAllocatedUnfairLock(initialState: false)
    private let windowProvider: any CapturedFocusedElementSource

    public init(
        windowProvider: any CapturedFocusedElementSource,
        captureTimeout: Duration = .seconds(8)
    ) {
        self.windowProvider = windowProvider
        self.captureTimeout = captureTimeout
    }

    public func captureLines() async -> HostScreenLinesCaptureResult {
        await capture(region: nil)
    }

    public func captureLines(in region: HostScreenRect) async -> HostScreenLinesCaptureResult {
        // Vision may still be returning from a cancelled session's synchronous perform().
        guard !Task.isCancelled else { return .unavailable(.deadlineExceeded) }
        let admitted = Self.cloudOCRBusy.withLock { busy in
            guard !busy else { return false }
            busy = true
            return true
        }
        guard admitted else {
            SlashVibeLog.log("cloud OCR skipped: previous capture in flight", category: .voice, level: .debug)
            return .unavailable(.deadlineExceeded)
        }
        defer { Self.cloudOCRBusy.withLock { $0 = false } }
        return await capture(region: region)
    }

    private func capture(region: HostScreenRect?) async -> HostScreenLinesCaptureResult {
        guard !Task.isCancelled else { return .unavailable(.deadlineExceeded) }
        guard ScreenRecordingPermissionManager.preflight() else { return .unavailable(.permissionDenied) }
        guard let target = windowProvider.capturedSourceApplication(), let binding = target.windowBinding else {
            return bindingFailed()
        }
        do {
            try checkAccess(to: target, cloud: region != nil)
            let resolved = await binding.bind()
            try checkAccess(to: target, cloud: region != nil)
            guard let frozen = resolved, target.stillMatches(frozen, checkField: region != nil) else {
                return bindingFailed()
            }
            let captured = try await withTimeout(self.captureTimeout) { [self] in
                try await captureSingleFrame(of: frozen, target: target, cloud: region != nil)
            }
            guard windowProvider.isCurrent(target) else { return .unavailable(.deadlineExceeded) }
            let image: CGImage
            let frame: CGRect
            if let region {
                guard captured.windowFrame == frozen.frame,
                      let crop = Self.cropRect(region, window: captured.windowFrame,
                                               pixels: CGSize(width: captured.image.width, height: captured.image.height)),
                      let cropped = captured.image.cropping(to: crop.pixels) else { throw CaptureFailure() }
                image = cropped
                frame = crop.screen
            } else {
                image = captured.image
                frame = captured.windowFrame
            }
            let outputs = try await withTimeout(self.captureTimeout) {
                try await Self.performRecognition(in: image, detectLanguage: region != nil)
            }
            try checkAccess(to: target, cloud: region != nil)
            SlashVibeLog.log(
                "screen line capture ok blocks=\(outputs.count) chars=\(outputs.map(\.text.count).reduce(0, +)) px=\(image.width)x\(image.height)",
                category: .voice,
                level: .debug
            )
            return .captured(HostScreenLineSnapshot(
                lines: outputs.map(\.text),
                lineRects: Self.globalLineRects(
                    outputs: outputs,
                    windowFrame: frame,
                    imageSize: CGSize(width: image.width, height: image.height)
                ),
                capturedAt: frozen.frozenAt
            ))
        } catch is CancellationError {
            return .unavailable(.deadlineExceeded)
        } catch is PermissionDenied {
            return .unavailable(.permissionDenied)
        } catch {
            // A single-frame failure (protected window / minimized / SCShareableContent missing) is reported separately from an OCR failure.
            if error is CaptureFailure {
                SlashVibeLog.log(
                    "screen line capture unavailable reason=captureFailed: \(error.localizedDescription)",
                    category: .voice,
                    level: .debug
                )
                return .unavailable(.captureFailed)
            }
            SlashVibeLog.log(
                "screen line capture unavailable reason=ocrFailed: \(error.localizedDescription)",
                category: .voice,
                level: .debug
            )
            return .unavailable(.ocrFailed)
        }
    }

    // MARK: - Single-frame capture

    static func cropRect(
        _ region: HostScreenRect, window: CGRect, pixels: CGSize
    ) -> (pixels: CGRect, screen: CGRect)? {
        guard window.width > 0, window.height > 0, pixels.width > 0, pixels.height > 0 else { return nil }
        let rect = CGRect(x: region.x, y: region.y, width: region.width, height: region.height).intersection(window)
        guard !rect.isEmpty else { return nil }
        let sx = pixels.width / window.width
        let sy = pixels.height / window.height
        let crop = CGRect(x: (rect.minX - window.minX) * sx, y: (rect.minY - window.minY) * sy,
                          width: rect.width * sx, height: rect.height * sy).integral
        return (crop, CGRect(x: window.minX + crop.minX / sx, y: window.minY + crop.minY / sy,
                             width: crop.width / sx, height: crop.height / sy))
    }

    private struct CaptureFailure: Error {}
    private struct PermissionDenied: Error {}

    private func bindingFailed() -> HostScreenLinesCaptureResult {
        SlashVibeLog.log("screen line capture unavailable reason=windowBindingFailed", category: .voice, level: .debug)
        return .unavailable(.windowBindingFailed)
    }

    private func checkAccess(to target: CapturedSourceApplication, cloud: Bool) throws {
        guard windowProvider.isCurrent(target) else { throw CancellationError() }
        guard ScreenRecordingPermissionManager.preflight(), AccessibilityPermissionManager.isTrusted(),
              !cloud || windowProvider.canReadCloudText(target) else { throw PermissionDenied() }
    }

    /// Capture only the frozen window. macOS 14+ goes through ScreenCaptureKit (SCScreenshotManager single frame,
    /// SCContentFilter(desktopIndependentWindow:)); macOS 13 uses CGWindowListCreateImage by windowID
    /// (equally precise; deprecated since 14.1, so it does not take the 14+ branch).
    /// Returns the screenshot and the window's global frame (top-left origin, points, in the same domain as AX coordinates) — the frame is used by
    /// `globalLineRects` to convert OCR pixel rects → the global domain. 14+ takes the SCWindow.frame at the same instant as the screenshot
    /// (strictly paired with the image); macOS 13 has no SC query and falls back to the AX frame at freeze time.
    private func captureSingleFrame(
        of frozen: FrozenWindow, target: CapturedSourceApplication, cloud: Bool
    ) async throws -> (image: CGImage, windowFrame: CGRect) {
        if #available(macOS 14.0, *) {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == frozen.windowID }),
                  window.owningApplication?.processID == frozen.owningPID,
                  FocusedWindowBinder.framesMatch(window.frame, frozen.frame) else {
                throw CaptureFailure()
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let configuration = SCStreamConfiguration()
            configuration.showsCursor = false
            // When width/height are not set, SCScreenshotManager outputs at point size (1x); on Retina the text has only
            // half the pixel density, and small Chinese text blurs into wrong characters under OCR; explicitly give a target size by the pixel density of the screen the window is on.
            if let pixelSize = Self.targetPixelSize(windowFrame: window.frame, displays: content.displays) {
                configuration.width = Int(pixelSize.width)
                configuration.height = Int(pixelSize.height)
            }
            // Enumerating windows may have outlived this recording or its permission.
            try checkAccess(to: target, cloud: cloud)
            guard target.stillMatches(frozen, checkField: cloud) else { throw CaptureFailure() }
            do {
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                return (image, window.frame)
            } catch {
                throw CaptureFailure()
            }
        }
        try checkAccess(to: target, cloud: cloud)
        guard let image = legacyWindowImage(windowID: frozen.windowID) else {
            throw CaptureFailure()
        }
        return (image, frozen.frame)
    }

    // MARK: - Coordinate domain unification

    /// Batch-convert OCR sub-line rects to AX global screen coordinates. Cross-source spatial dedup requires the rects of both sources to be in one
    /// canonical coordinate system: the AX side is naturally in the global domain (top-left origin, points), while the OCR side is the pixel domain of the window screenshot,
    /// and this is where "window-origin translation + measured scale (image pixels / window points)" is done. The scale uses the measured value rather than
    /// display scale — so Retina, 1x and the system-default output with no target size set all hold in every branch.
    /// When the window frame or image size is degenerate the whole thing returns nil (no geometry, and merging degrades to string judgment).
    static func globalLineRects(
        outputs: [HostScreenLineAssemblyOutput],
        windowFrame: CGRect,
        imageSize: CGSize
    ) -> [[HostScreenRect?]]? {
        guard windowFrame.width > 0, windowFrame.height > 0,
              imageSize.width > 0, imageSize.height > 0 else { return nil }
        let scaleX = imageSize.width / windowFrame.width
        let scaleY = imageSize.height / windowFrame.height
        return outputs.map { output in
            output.lineRects.map { rect in
                HostScreenRect(
                    x: windowFrame.minX + rect.minX / scaleX,
                    y: windowFrame.minY + rect.minY / scaleY,
                    width: rect.width / scaleX,
                    height: rect.height / scaleY
                )
            }
        }
    }

    /// Pixel-level size of the display the window is on (point size × backing scale). SC's window/display frames
    /// share one screen coordinate system, so the intersection test needs no conversion; for a window spanning screens, take the screen with the largest intersection area.
    /// When it returns nil (rare: frame and display do not match) width/height are not set, falling back to the system default behavior.
    private static func targetPixelSize(windowFrame: CGRect, displays: [SCDisplay]) -> CGSize? {
        let display = displays
            .filter { $0.frame.intersects(windowFrame) }
            .max { lhs, rhs in
                let a = lhs.frame.intersection(windowFrame)
                let b = rhs.frame.intersection(windowFrame)
                return a.width * a.height < b.width * b.height
            }
        guard let display else { return nil }
        let pointWidth = CGDisplayBounds(display.displayID).width
        guard pointWidth > 0 else { return nil }
        let scale = CGFloat(CGDisplayPixelsWide(display.displayID)) / pointWidth
        return CGSize(width: (windowFrame.width * scale).rounded(), height: (windowFrame.height * scale).rounded())
    }

    // MARK: - OCR

    /// Vision OCR (`.accurate`, revision 3, `usesLanguageCorrection=false`).
    /// `VNImageRequestHandler.perform` is a synchronous blocking call (can take seconds for a large window with `.accurate`),
    /// executed on a serial queue so it does not occupy the cooperative thread pool.
    static func performRecognition(in image: CGImage, detectLanguage: Bool) async throws -> [HostScreenLineAssemblyOutput] {
        let recognitionQueue = DispatchQueue(label: "ai.slashvibe.desktop.screen-line-ocr", qos: .userInitiated)
        return try await withCheckedThrowingContinuation { continuation in
            recognitionQueue.async {
                let request = recognitionRequest(detectLanguage: detectLanguage)
                do {
                    let handler = VNImageRequestHandler(cgImage: image, options: [:])
                    try handler.perform([request])
                    let fragments: [HostScreenLineFragment] = (request.results ?? []).compactMap { observation in
                        guard let candidate = observation.topCandidates(1).first else { return nil }
                        // Whole-line observation box (VNRecognizedTextObservation.boundingBox);
                        // VNRecognizedText's own boundingBox(for:) is a method (takes a box by substring), not a line box.
                        return HostScreenLineFragment(
                            text: candidate.string,
                            bbox: observation.boundingBox,
                            confidence: candidate.confidence
                        )
                    }
                    let outputs = HostScreenLineBlockAssembly.assembleAnnotatedBlocks(
                        fragments: fragments,
                        imageSize: CGSize(width: image.width, height: image.height),
                        reread: blockReread(image: image, detectLanguage: detectLanguage)
                    )
                    continuation.resume(returning: outputs)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func recognitionRequest(detectLanguage: Bool) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.revision = VNRecognizeTextRequestRevision3
        request.usesLanguageCorrection = false
        if detectLanguage {
            // Visible text can use a different script from the selected dictation language.
            request.automaticallyDetectsLanguage = true
        } else {
            // Preserve full-window plugin OCR. English first loses entire Chinese blocks on revision 3.
            request.recognitionLanguages = ["zh-Hans", "en-US"]
        }
        return request
    }

    // MARK: - Per-block crop re-read

    /// Re-read closure: run Vision recognition with the same parameters on the cropped image and return the observations in the image (normalized boxes; `cropRect` is a top-left-origin pixel box).
    /// On failure it returns an empty array → that block keeps the first-pass text (the re-read is an enhancement and does not drop a block because of a single block's failure).
    private static func blockReread(image: CGImage, detectLanguage: Bool) -> (CGRect) -> [HostScreenLineFragment] {
        { cropRect in
            guard !cropRect.isNull, cropRect.width >= 1, cropRect.height >= 1,
                  let crop = image.cropping(to: cropRect) else { return [] }
            let request = recognitionRequest(detectLanguage: detectLanguage)
            let handler = VNImageRequestHandler(cgImage: crop, options: [:])
            do {
                try handler.perform([request])
            } catch {
                return []
            }
            return (request.results ?? []).compactMap { observation -> HostScreenLineFragment? in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                return HostScreenLineFragment(
                    text: candidate.string,
                    bbox: observation.boundingBox,
                    confidence: candidate.confidence
                )
            }
        }
    }

    // MARK: - Timeout

    private struct Timeout: Error {}

    private func withTimeout<T: Sendable>(
        _ timeout: Duration,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw Timeout()
            }
            guard let result = try await group.next() else { throw Timeout() }
            group.cancelAll()
            return result
        }
    }
}

/// The macOS 13 single-frame path: fetch directly by the frozen windowID (as precise as SCContentFilter).
/// Deprecated since 14.1 — reached only at macOS 13 runtime, with the annotation aligned to isolate the deprecation warning.
@available(macOS, introduced: 12.0, deprecated: 14.1)
private func legacyWindowImage(windowID: CGWindowID) -> CGImage? {
    // When windowID is non-nil listOption is ignored (only that window is captured); pass .optionAll to mean "no filter".
    CGWindowListCreateImage(.null, .optionAll, windowID, [.bestResolution])
}
