import AppKit
import AVFoundation
import Foundation
import Testing
@testable import SlashVibeApp

@Suite
@MainActor
struct OnboardingMotionAssetTests {
    private static let names = ["collection", "split", "button1", "button2", "button3", "up", "down", "left", "right", "scroll", "request", "result"]

    struct GuidanceFrame: Decodable {
        let motion: String
        let amount: Double
        let points: [[Double]]
    }

    private func resource(_ name: String, _ ext: String) throws -> URL {
        let resourceName = ext == "jpg" ? OnboardingMotionGeometry.posterResource(for: name) : "OnboardingMotion-\(name)"
        return try #require(Bundle.main.url(forResource: resourceName, withExtension: ext))
    }

    @Test func everyMovieHasMatchingFrameMetadata() async throws {
        let masks = try JSONDecoder().decode([String: [[[Double]]]].self,
            from: Data(contentsOf: resource("switch-mask", "json")))
        let guidance = try JSONDecoder().decode([String: [GuidanceFrame]].self,
            from: Data(contentsOf: resource("guidance-frames", "json")))
        for name in Self.names {
            let asset = AVURLAsset(url: try resource(name, "mp4"))
            let duration = try await asset.load(.duration)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try #require(tracks.first)
            let size = try await track.load(.naturalSize)
            let fps = try await track.load(.nominalFrameRate)
            #expect(size == CGSize(width: 2560, height: 1600))
            #expect(abs(fps - 25) < 0.001)
            let count = Int((duration.seconds * 25).rounded())
            let clipMasks = try #require(masks[name])
            #expect(clipMasks.count == count)
            #expect(clipMasks.allSatisfy { $0.isEmpty || ($0.count >= 3 && $0.allSatisfy { $0.count == 2 && $0.allSatisfy(\.isFinite) }) })
            if name != "collection" && name != "split" {
                let frames = try #require(guidance[name])
                #expect(frames.count == count)
                #expect(frames.first?.amount == 0)
                #expect(frames.last?.amount == 0)
                #expect(frames.allSatisfy { (0...1).contains($0.amount) && $0.points.count >= 3 })
            }
        }
    }

    // Scripts/README.md, render_onboarding_blender.py: the split ends on the rest frame every controller lesson starts from.
    @Test func controllerLessonsShareTheSplitRestPoster() throws {
        let endpoint = try Data(contentsOf: resource("split", "jpg"))
        let rest = try resource("button1", "jpg")
        for name in Self.names where name != "collection" && name != "split" {
            #expect(try resource(name, "jpg") == rest)
            #expect(try Data(contentsOf: resource(name, "jpg")) == endpoint)
            #expect(Bundle.main.url(forResource: "OnboardingMotion-\(name)", withExtension: "jpg") == nil)
        }
    }

    // The postures page hands the split movie over to the controller lessons at teachingRevealTime.
    @Test(.bug(id: "onboarding-split-jumps-at-handover", "A re-render settled later than the handover, so the controller jumped up when the lesson appeared"))
    func theSplitMovieHasSettledOnItsEndPosterWhenTheLessonTakesOver() async throws {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: try resource("split", "mp4")))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let time = CMTime(seconds: OnboardingSplitFraming.teachingRevealTime, preferredTimescale: 600)
        let frame = try await generator.image(at: time).image
        let poster = try #require(NSImage(contentsOf: try resource("split", "jpg"))?
            .cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(Self.meanDifference(frame, poster) < 1.5)
    }

    private static func meanDifference(_ a: CGImage, _ b: CGImage) -> Double {
        func gray(_ image: CGImage) -> [UInt8] {
            var pixels = [UInt8](repeating: 0, count: 320 * 200)
            let context = CGContext(data: &pixels, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 320,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: 320, height: 200))
            return pixels
        }
        let lhs = gray(a), rhs = gray(b)
        return Double(zip(lhs, rhs).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(lhs.count)
    }

    // OnboardingSwitchMask and OnboardingPostureStill read these at first use and stop the App when one is missing.
    @Test(.bug(id: "onboarding-render-drops-demo-geometry", "A re-render shipped without the agent-transfer bounds and switch mask"))
    func everyPlayedClipAndPostureStillResolves() {
        let frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
        for name in Self.names + ["agent-transfer"] {
            _ = OnboardingSwitchMask.path(resource: name, seconds: 0, holdingPoster: true, in: frame)
        }
        #expect(OnboardingMotionGeometry.agentTransferBounds.width > 0)
        #expect(OnboardingPostureStill.expandedScreen.size == OnboardingMotionGeometry.postureExpandedBounds.size)
    }

}
