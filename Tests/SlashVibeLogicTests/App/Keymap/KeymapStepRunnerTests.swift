import Foundation
import os
import Testing
@testable import SlashVibeApplication

@Suite
struct KeymapStepRunnerTests {
    /// Record the steps executed; `.wait` is replaced by a gate released by the test instead of a real wait.
    private actor Recorder {
        var performed: [KeymapStep] = []
        nonisolated let logs = OSAllocatedUnfairLock(initialState: [String]())
        nonisolated let cancelled = OSAllocatedUnfairLock(initialState: false)

        nonisolated func log(_ message: String) {
            logs.withLock { $0.append(message) }
        }

        var gate: CheckedContinuation<Void, Never>?
        var gateReached: CheckedContinuation<Void, Never>?

        func perform(_ step: KeymapStep) async -> String? {
            performed.append(step)
            switch step {
            case .wait:
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        gate = continuation
                        gateReached?.resume()
                        gateReached = nil
                    }
                } onCancel: {
                    self.cancelled.withLock { $0 = true }
                }
                return nil
            case .text("fail"):
                return "failed"
            default:
                return nil
            }
        }

        func waitForGate() async {
            if gate != nil { return }
            await withCheckedContinuation { gateReached = $0 }
        }

        func openGate() {
            gate?.resume()
            gate = nil
        }
    }

    /// Runs in order; a failed step stops it and later steps do not run.
    @Test
    func runsStepsInOrderAndStopsAtFailure() async {
        let recorder = Recorder()
        let runner = KeymapStepRunner(perform: { await recorder.perform($0) }, isAccessibilityTrusted: { true })
        await runner.run([.text("a"), .openApp("com.example"), .text("b")])
        #expect(await recorder.performed == [.text("a"), .openApp("com.example"), .text("b")])

        let failing = Recorder()
        let failingRunner = KeymapStepRunner(perform: { await failing.perform($0) }, isAccessibilityTrusted: { true })
        await failingRunner.run([.text("a"), .text("fail"), .text("b")])
        #expect(await failing.performed == [.text("a"), .text("fail")])
    }

    /// Contract: the type comment of `KeymapStepRunner` and the Accessibility row of docs/modules/App/permissions.md.
    @Test
    func untrustedRunsStepsThatDoNotNeedAccessibility() async {
        let recorder = Recorder()
        let runner = KeymapStepRunner(perform: { await recorder.perform($0) },
                                      isAccessibilityTrusted: { false }) { recorder.log($0) }
        let url = URL(string: "https://example.com")!
        let script = KeymapScript(language: .shell, source: "true")
        await runner.run([.openApp("com.example"), .openURL(url), .script(script)])
        #expect(await recorder.performed == [.openApp("com.example"), .openURL(url), .script(script)])
        #expect(recorder.logs.withLock { $0 }.isEmpty)
    }

    @Test
    func untrustedStopsBeforeStepThatNeedsAccessibilityAndLogsIt() async {
        let recorder = Recorder()
        let runner = KeymapStepRunner(perform: { await recorder.perform($0) },
                                      isAccessibilityTrusted: { false }) { recorder.log($0) }
        let shortcut = KeymapShortcut("cmd+c")!
        await runner.run([.openApp("com.example"), .shortcut(shortcut), .text("b")])
        #expect(await recorder.performed == [.openApp("com.example")])
        #expect(recorder.logs.withLock { $0 } == ["keymap step 2/3 blocked: needs accessibility"])
    }

    /// The permission is checked at the press: once granted, the next press works without a restart or a mapping reload.
    @Test
    func accessibilityIsCheckedWhenTheStepRuns() async {
        let recorder = Recorder()
        let trusted = OSAllocatedUnfairLock(initialState: false)
        let runner = KeymapStepRunner(perform: { await recorder.perform($0) },
                                      isAccessibilityTrusted: { trusted.withLock { $0 } }) { recorder.log($0) }
        await runner.run([.text("a")])
        trusted.withLock { $0 = true }
        await runner.run([.text("a")])
        #expect(await recorder.performed == [.text("a")])
        #expect(recorder.logs.withLock { $0 } == ["keymap step 1/1 blocked: needs accessibility"])
    }

    @Test
    func onlyTheLatestChainRunsAfterTheCurrentStepExits() async {
        let recorder = Recorder()
        let runner = KeymapStepRunner(perform: { await recorder.perform($0) },
                                      isAccessibilityTrusted: { true }) { recorder.log($0) }
        let first = Task { await runner.run([.text("a"), .wait(10), .text("old")]) }
        await recorder.waitForGate()
        let middle = Task { await runner.run([.text("middle")]) }
        await eventuallyHolds("the second chain supersedes the first") { recorder.cancelled.withLock { $0 } }
        middle.cancel()
        let last = Task { await runner.run([.text("new")]) }
        #expect(await recorder.performed == [.text("a"), .wait(10)])
        await recorder.openGate()
        await first.value
        await middle.value
        await last.value
        #expect(await recorder.performed == [.text("a"), .wait(10), .text("new")])
        #expect(recorder.logs.withLock { $0 } == ["keymap steps superseded before step 3/3",
                                                  "keymap steps superseded before step 1/1"])
    }

    @Test
    func aBurstDuringASuspendedStepRunsOnlyTheLastReplacement() async {
        let recorder = Recorder()
        let runner = KeymapStepRunner(perform: { await recorder.perform($0) }, isAccessibilityTrusted: { true })
        var submitted = runner.submit([.wait(10), .text("old")], replacing: nil)
        await recorder.waitForGate()
        for index in 1...1_000 {
            submitted = runner.submit([.text(String(index))], replacing: submitted)
        }
        await recorder.openGate()
        await submitted.value
        #expect(await recorder.performed == [.wait(10), .text("1000")])
    }

    @Test
    func anOlderInputReachingTheRunnerLateCannotCancelTheLatestChain() async {
        let recorder = Recorder()
        let runner = KeymapStepRunner(perform: { await recorder.perform($0) }, isAccessibilityTrusted: { true })
        let latest = Task { await runner.run([.wait(10), .text("new")]) }
        await recorder.waitForGate()
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await runner.run([.text("stale")])
        }.value
        await recorder.openGate()
        await latest.value
        #expect(await recorder.performed == [.wait(10), .text("new")])
    }

    @Test @MainActor
    func nonUIActionsCanFinishWhilePresentationIsBusy() {
        let finished = DispatchSemaphore(value: 0)
        let runner = KeymapStepRunner(perform: { _ in finished.signal(); return nil }, isAccessibilityTrusted: { true })
        let task = runner.submit([.script(KeymapScript(language: .shell, source: "true"))], replacing: nil)
        defer { task.cancel() }
        #expect(finished.wait(timeout: .now() + 2) == .success)
    }
}
