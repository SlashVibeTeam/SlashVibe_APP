import Foundation
import SlashVibeDomain

/// Ordering memory of the device session list.
///
/// It records what ordering needs but a single snapshot cannot show: each session's effective activity time (only increases),
/// the freshness trigger time, the time it was seen on the device, and the ordering time after "by recent activity" debounce.
/// In memory only; an app restart returns to the initial ordering (all by effective activity time).
public struct SessionListOrderingMemory: Sendable {
    /// Maximum number in the fresh group; on re-entry the one with the earliest trigger is pushed out.
    public static let freshCapacity = 8
    /// Leaves the fresh group once this long has passed since the last effective activity.
    public static let freshLifetime: TimeInterval = 12 * 60 * 60
    /// After an ended (completed or failed) session has been seen on the device, how long its position is kept before dropping to idle.
    public static let readHold: TimeInterval = 5
    /// The shortest interval between two position changes of the same session in "by recent activity".
    public static let moveDebounce: TimeInterval = 10

    private let startedAt: Date
    private var quietUntil: Date?
    private var activity: [String: Date] = [:]
    private var seenTurns: [String: TurnID] = [:]
    private var freshTriggers: [String: Date] = [:]
    private var views: [String: DetailView] = [:]
    private var recentKeys: [String: RecentKey] = [:]

    private struct DetailView: Sendable {
        let date: Date
        let replyWait: UserInputID?
        /// The reply reached a detail already open: its hold counts only while that detail stays open.
        let requiresOpenDetail: Bool
    }

    private struct RecentKey: Sendable {
        var key: Date
        var changedAt: Date
    }

    /// A round started before `startedAt` does not trigger freshness: sessions already present at startup all start in the regular group.
    public init(startedAt: Date = Date()) {
        self.startedAt = startedAt
    }

    /// Device input freezes ordering for five seconds. Detail stays frozen
    /// until navigation leaves it, even if the quiet period has elapsed.
    mutating func noteDeviceInput(at date: Date) {
        quietUntil = max(quietUntil ?? .distantPast, date.addingTimeInterval(5))
    }

    func isBrowsing(detailVisible: Bool, now: Date) -> Bool {
        detailVisible || quietUntil.map { now < $0 } == true
    }

    /// Called before each list rebuild: updates effective activity time, freshness, and debounce ordering time.
    public mutating func observe(_ presences: some Collection<AgentPresence>, now: Date) {
        var present = Set<String>()
        for presence in presences {
            guard let turn = presence.currentMainTurn else { continue }
            let card = AgentTaskBoardProjection.cardID(for: presence.id)
            present.insert(card)
            let derived = Self.derivedActivity(of: presence)
            let latest = max(activity[card] ?? derived, derived)
            activity[card] = latest

            // Freshness trigger: the user started a new round (the first round of a new session counts too), and that session is not in the fresh group.
            if seenTurns[card] != turn.id {
                seenTurns[card] = turn.id
                if turn.startedAt >= startedAt, freshTriggers[card] == nil {
                    freshTriggers[card] = turn.startedAt
                    evictFreshOverflow()
                }
            }

            if var recent = recentKeys[card] {
                if latest > recent.key, now.timeIntervalSince(recent.changedAt) >= Self.moveDebounce {
                    recent.key = latest
                    recent.changedAt = now
                    recentKeys[card] = recent
                }
            } else {
                recentKeys[card] = RecentKey(key: latest, changedAt: now)
            }
        }
        for card in freshTriggers.keys where now.timeIntervalSince(activity[card] ?? .distantPast) >= Self.freshLifetime {
            freshTriggers[card] = nil
        }
        // Sessions no longer being monitored are no longer recorded.
        for card in Set(activity.keys).subtracting(present) {
            activity[card] = nil; seenTurns[card] = nil; freshTriggers[card] = nil
            views[card] = nil; recentKeys[card] = nil
        }
    }

    /// The detail of this session was opened on the device (the device is authoritative for ERROR and READY; having seen those on
    /// the computer is not synced to the device), or a reply wait reached it there; either starts the hold at `date`.
    public mutating func markViewedOnDevice(cardID: String, at date: Date, replyWait: UserInputID? = nil,
                                            requiresOpenDetail: Bool = false) {
        views[cardID] = DetailView(date: date, replyWait: replyWait, requiresOpenDetail: requiresOpenDetail)
    }

    /// A reply that needs its detail open has to be shown there again, for a new hold. The visit's date stays for
    /// ERROR and READY.
    mutating func forgetOpenDetailReplies() {
        for (card, view) in views where view.requiresOpenDetail {
            views[card] = DetailView(date: view.date, replyWait: nil, requiresOpenDetail: false)
        }
    }

    /// The reply wait this session's hold already runs for.
    func heldReplyWait(cardID: String) -> UserInputID? { views[cardID]?.replyWait }

    /// The most recent effective activity: the user submits a new round, the Agent completes or errors, or raises a request needing your attention; take the latest.
    /// Streaming output, tool steps, and continuing execution after approval do not change it.
    public func effectiveActivity(of presence: AgentPresence) -> Date {
        let card = AgentTaskBoardProjection.cardID(for: presence.id)
        return max(activity[card] ?? .distantPast, Self.derivedActivity(of: presence))
    }

    public func freshTrigger(cardID: String) -> Date? { freshTriggers[cardID] }

    /// Ordering time for "by recent activity": the same session moves forward at most once within 10 seconds.
    public func recentKey(of presence: AgentPresence) -> Date {
        recentKeys[AgentTaskBoardProjection.cardID(for: presence.id)]?.key ?? effectiveActivity(of: presence)
    }

    /// Whether this ended (completed or failed) round was seen on the device and the retention time has passed.
    public func isViewedOnDevice(_ presence: AgentPresence, completedAt: Date, now: Date) -> Bool {
        guard let viewed = views[AgentTaskBoardProjection.cardID(for: presence.id)]?.date, viewed >= completedAt else {
            return false
        }
        return now.timeIntervalSince(viewed) >= Self.readHold
    }

    /// A delayed summary can postdate the visit. Only a request the device has shown can inherit a hold.
    /// `openCardID` is the session whose detail the device has open now.
    public func replyWaitsViewedOnDevice(_ presences: some Collection<AgentPresence>, openCardID: String?,
                                         now: Date) -> [UserInputID] {
        presences.compactMap { presence in
            let card = AgentTaskBoardProjection.cardID(for: presence.id)
            guard let view = views[card], !view.requiresOpenDetail || card == openCardID,
                  let seen = view.replyWait,
                  let turn = presence.currentMainTurn, turn.id == seen.turnID,
                  AgentObservationReducer.isReplyWait(seen, on: turn),
                  let request = turn.inputInbox.pendingUserActions.first(where: { $0.id == seen }),
                  isViewedOnDevice(presence, completedAt: request.requestedAt, now: now) else { return nil }
            return seen
        }
    }

    /// Wake on the earliest expiry of browsing, read retention, debounce or freshness.
    public func nextChange(after now: Date) -> Date? {
        var candidates: [Date] = []
        if let quietUntil { candidates.append(quietUntil) }
        for view in views.values where view.date.addingTimeInterval(Self.readHold) > now {
            candidates.append(view.date.addingTimeInterval(Self.readHold))
        }
        for (card, recent) in recentKeys where (activity[card] ?? .distantPast) > recent.key {
            candidates.append(recent.changedAt.addingTimeInterval(Self.moveDebounce))
        }
        for card in freshTriggers.keys {
            candidates.append((activity[card] ?? now).addingTimeInterval(Self.freshLifetime))
        }
        return candidates.filter { $0 > now }.min()
    }

    private mutating func evictFreshOverflow() {
        while freshTriggers.count > Self.freshCapacity,
              let oldest = freshTriggers.min(by: { $0.value < $1.value || ($0.value == $1.value && $0.key < $1.key) }) {
            freshTriggers[oldest.key] = nil
        }
    }

    private static func derivedActivity(of presence: AgentPresence) -> Date {
        guard let turn = presence.currentMainTurn else { return .distantPast }
        var latest = turn.startedAt
        switch turn.state {
        case .completed(let completion), .failed(let completion), .aborted(let completion):
            latest = max(latest, completion.endedAt)
        case .working:
            break
        }
        let inbox = turn.inputInbox
        let requests = inbox.pendingApprovals.map(\.requestedAt) + inbox.pendingPlanApprovals.map(\.requestedAt)
            + inbox.pendingUserActions.map(\.requestedAt) + [inbox.nextQuestion?.requestedAt].compactMap { $0 }
        if let requested = requests.max() { latest = max(latest, requested) }
        return latest
    }
}
