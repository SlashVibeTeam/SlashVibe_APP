import SlashVibeDomain
import SlashVibeDeviceProtocols

/// A key owns at most one decision. A timer only advances the state that
/// installed it, and can never choose a new recipient for an old gesture.
@VoiceCaptureActor
final class ScreenInputRouter {
    typealias Target = ScreenInputCommand.Target

    struct Context {
        var keymap = Keymap()
        var app: String?
        var screenOwnsCoreActions = false

        func action(_ trigger: KeymapTrigger, recording: Bool) -> KeymapAction {
            var action = keymap.action(for: trigger, app: app)
            if app != nil, screenOwnsCoreActions,
               case .builtin(let global) = keymap.globalAction(for: trigger), global.core != nil {
                action = .builtin(global)
            }
            if recording {
                guard case .builtin(let builtin) = action,
                      [.sayToggle, .sayHold, .confirm, .cancel].contains(builtin) else { return .none }
            }
            return action
        }
    }

    private struct Down {
        let input: ScreenInputEvent
        let target: Target
    }

    private struct Gesture {
        let down: Down
        let modifier: KeymapKey?
        let tap: KeymapAction
        let double: KeymapAction
        let hold: KeymapAction
        let defaultCancel: Bool

        var window: Duration { defaultCancel ? .milliseconds(350) : .milliseconds(300) }
    }

    private enum State {
        case pressed(Gesture, Task<Void, Never>?)
        case waiting(Gesture, ScreenInputEvent, Task<Void, Never>)
        case second(Down)
        case speaking(Down)
        case modifier
        case consumed
        case chordCandidate(Down, Task<Void, Never>?)
        case chord(Target)

        var timer: Task<Void, Never>? {
            switch self {
            case .pressed(_, let task), .chordCandidate(_, let task): task
            case .waiting(_, _, let task): task
            default: nil
            }
        }

        var isHeld: Bool {
            if case .waiting = self { return false }
            return true
        }

        var canModify: Bool {
            switch self {
            case .pressed(let gesture, _): gesture.modifier == nil
            case .modifier: true
            default: false
            }
        }
    }

    private let clock: any SleepClock
    private let supportsChord: Bool
    private let emit: @VoiceCaptureActor (ScreenInputCommand) -> Void
    private var states: [KeymapKey: State] = [:]
    private var lastDown: [KeymapKey: ScreenInputEvent] = [:]
    private var context: Context?

    init(clock: any SleepClock = ContinuousSleepClock(), supportsChord: Bool = false,
         emit: @escaping @VoiceCaptureActor (ScreenInputCommand) -> Void) {
        self.clock = clock
        self.supportsChord = supportsChord
        self.emit = emit
    }

    deinit {
        for state in states.values { state.timer?.cancel() }
    }

    func handle(_ input: ScreenInputEvent, context: @autoclosure () -> Context,
                recording: @autoclosure () -> Bool, target: (_ needsProcess: Bool) -> Target) {
        let (key, isDown) = Self.decompose(input.kind)
        guard isDown else {
            keyUp(key, input)
            if !states.values.contains(where: \.isHeld) { self.context = nil }
            return
        }
        guard lastDown[key] != input else { return }
        if let state = states[key] {
            switch state {
            case .waiting: break
            case .speaking where key == .key1 && !supportsChord:
                // A distinct raw KEY1 down can stop a latched take after a lost release.
                guard let current = self.context, !current.keymap.customizedKeys(app: current.app).contains(key) else { return }
                states[key] = nil
            default: return
            }
        }
        lastDown[key] = input
        let map = self.context ?? context()
        self.context = map
        let mapped = map.keymap.customizedKeys(app: map.app).contains(key)
        let down = Down(input: input, target: target(mapped || key != .key1 || states[key] != nil))
        if case .waiting(let first, _, let timer) = states[key], first.down.target != down.target {
            timer.cancel()
            states[key] = nil
        }
        if !mapped, states[key] == nil {
            if supportsChord, handleChord(key, down) { return }
            switch key {
            case .key1:
                states[key] = .speaking(down)
                send(.speak(input), down.target)
                return
            case .key2:
                states[key] = .consumed
                send(.confirm(input), down.target)
                return
            case .key3: break
            }
        }
        beginGesture(key, down, map: map, recording: mapped && recording(), defaultCancel: !mapped)
    }

    private func beginGesture(_ key: KeymapKey, _ down: Down, map: Context,
                              recording: Bool, defaultCancel: Bool) {
        let modifiers = map.keymap.modifierKeys(app: map.app)
        let modifier = KeymapTrigger.modifierCandidates.first { held in
            held != key && modifiers.contains(held) && states[held]?.canModify == true
                && KeymapPress.allCases.contains {
                    map.action(.combo(held: held, pressed: key, press: $0), recording: recording) != .none
                }
        }
        if let modifier { states[modifier] = .modifier }
        if case .waiting(let first, let up, let timer) = states[key] {
            timer.cancel()
            if first.modifier == modifier {
                if first.defaultCancel {
                    states[key] = .second(down)
                } else {
                    states[key] = .consumed
                    run(first.double, down: down)
                }
                return
            }
            run(first.tap, down: first.down, up: up)
        }
        func action(_ press: KeymapPress) -> KeymapAction {
            let trigger = modifier.map { KeymapTrigger.combo(held: $0, pressed: key, press: press) } ?? .single(key, press)
            return map.action(trigger, recording: recording)
        }
        // A potential modifier waits for the other key instead of firing its own hold.
        let hold: KeymapAction = modifier == nil && modifiers.contains(key) ? .none : action(.hold)
        let gesture = Gesture(down: down, modifier: modifier, tap: action(.tap), double: action(.double),
                              hold: hold, defaultCancel: defaultCancel)
        states[key] = .pressed(gesture, hold == .none ? nil : timer(key, after: PushToTalkMode.decisionWindow))
    }

    private func keyUp(_ key: KeymapKey, _ input: ScreenInputEvent) {
        guard let state = states[key], let down = lastDown[key],
              input.sampleMilliseconds &- down.sampleMilliseconds < UInt32.max / 2 else { return }
        if case .waiting = state { return }
        state.timer?.cancel()
        states[key] = nil
        switch state {
        case .pressed(let gesture, _):
            // A completed speech hold drained after a stall cannot open the microphone as a tap.
            if gesture.hold == .builtin(.sayHold),
               PushToTalkMode.measured(down: down.sampleMilliseconds, up: input.sampleMilliseconds) == .hold { return }
            if gesture.double == .none {
                run(gesture.tap, down: gesture.down, up: input)
            } else {
                states[key] = .waiting(gesture, input, timer(key, after: gesture.window))
            }
        case .second(let down): send(.undo, down.target)
        case .speaking(let down): send(.release(down: down.input, up: input), down.target)
        case .chordCandidate(let down, _):
            if key == .key1 {
                send(.speak(down.input), down.target)
                send(.release(down: down.input, up: input), down.target)
            } else {
                send(.confirm(down.input), down.target)
            }
        case .chord(let target):
            if case .chord = states[key == .key1 ? .key2 : .key1] { return }
            send(.chord(false), target)
        case .consumed, .modifier, .waiting: break
        }
    }

    private func timer(_ key: KeymapKey, after delay: Duration) -> Task<Void, Never> {
        Task { [weak self, clock] in
            do { try await clock.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.elapsed(key)
        }
    }

    private func elapsed(_ key: KeymapKey) {
        switch states[key] {
        case .waiting(let gesture, let up, _):
            states[key] = nil
            run(gesture.tap, down: gesture.down, up: up)
        case .pressed(let gesture, _):
            if gesture.hold == .builtin(.sayHold) {
                states[key] = .speaking(gesture.down)
                send(.speak(gesture.down.input, mode: .hold), gesture.down.target)
            } else {
                states[key] = .consumed
                run(gesture.hold, down: gesture.down)
            }
        case .chordCandidate(let down, _):
            states[key] = .speaking(down)
            send(.speak(down.input), down.target)
        default: break
        }
    }

    // KEY1 reserves a short window for KEY2. Once latched, both keys must be released.
    private func handleChord(_ key: KeymapKey, _ down: Down) -> Bool {
        if key == .key3 {
            for candidate in [KeymapKey.key1, .key2] {
                if case .chordCandidate(_, let task) = states[candidate] {
                    task?.cancel()
                    states[candidate] = .consumed
                }
            }
            return false
        }
        let other: KeymapKey = key == .key1 ? .key2 : .key1
        switch states[other] {
        case .chord(let target): states[key] = .chord(target)
        case .chordCandidate(let first, let task):
            task?.cancel()
            states[other] = .chord(first.target)
            states[key] = .chord(first.target)
            send(.chord(true), first.target)
        default:
            states[key] = .chordCandidate(down, key == .key1 ? timer(key, after: .milliseconds(200)) : nil)
        }
        return true
    }

    private func run(_ action: KeymapAction, down: Down, up: ScreenInputEvent? = nil) {
        switch action {
        case .builtin(.sayToggle), .builtin(.sayHold):
            send(.speak(down.input, mode: .tap), down.target)
            send(.release(down: down.input, up: up ?? down.input), down.target)
        case .builtin(.confirm): send(.confirm(down.input), down.target)
        case .builtin(.cancel): send(.cancel(down.input), down.target)
        case .builtin(.undo): send(.undo, down.target)
        case .builtin(.none): break
        case .builtin(.windowNext), .builtin(.windowPrevious), .builtin(.openSlashVibe), .steps:
            send(.perform(action), down.target)
        }
    }

    private func send(_ action: ScreenInputCommand.Action, _ target: Target) {
        if case .speak = action {
            // A new voice attempt ends undecided gestures even before a capture
            // exists. Practice can still be waiting for the UI to start it.
            for (key, state) in states {
                switch state {
                case .waiting:
                    state.timer?.cancel()
                    states[key] = nil
                case .pressed, .second:
                    state.timer?.cancel()
                    states[key] = .consumed
                case .speaking, .modifier, .consumed, .chordCandidate, .chord: break
                }
            }
        }
        emit(ScreenInputCommand(target: target, action: action))
    }

    func reset() {
        for (key, state) in states {
            state.timer?.cancel()
            switch state {
            case .speaking(let down): send(.release(down: down.input, up: nil), down.target)
            case .chord(let target):
                if key == .key1 || states[.key1] == nil { send(.chord(false), target) }
            default: break
            }
        }
        states = [:]
        lastDown = [:]
        context = nil
    }

    private static func decompose(_ kind: ScreenPhysicalInputKind) -> (KeymapKey, Bool) {
        switch kind {
        case .key1Down: (.key1, true)
        case .key1Up: (.key1, false)
        case .key2Down: (.key2, true)
        case .key2Up: (.key2, false)
        case .key3Down: (.key3, true)
        case .key3Up: (.key3, false)
        }
    }
}
