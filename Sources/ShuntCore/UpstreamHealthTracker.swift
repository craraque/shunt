import Foundation

/// Pure state machine behind the upstream watchdog. Fed one probe result at a
/// time; emits an event only on the edges the UI cares about (went down,
/// recovered) so callers can notify exactly once per outage.
public struct UpstreamHealthTracker: Equatable, Sendable {

    public enum State: Equatable, Sendable {
        case healthy
        /// Failed `failures` consecutive probes, below the threshold.
        case suspect(failures: Int, since: Date)
        /// Declared down; `since` is the time of the first failed probe.
        case down(since: Date)
    }

    public enum Event: Equatable, Sendable {
        case wentDown(since: Date)
        case recovered(downtime: TimeInterval)
    }

    public private(set) var state: State = .healthy
    public let failureThreshold: Int

    public init(failureThreshold: Int) {
        self.failureThreshold = max(1, failureThreshold)
    }

    public var isDown: Bool {
        if case .down = state { return true }
        return false
    }

    public var downSince: Date? {
        if case .down(let since) = state { return since }
        return nil
    }

    @discardableResult
    public mutating func record(ok: Bool, at now: Date = Date()) -> Event? {
        if ok {
            defer { state = .healthy }
            if case .down(let since) = state {
                return .recovered(downtime: now.timeIntervalSince(since))
            }
            return nil
        }

        let (failures, since): (Int, Date)
        switch state {
        case .healthy:
            (failures, since) = (1, now)
        case .suspect(let n, let s):
            (failures, since) = (n + 1, s)
        case .down:
            return nil
        }

        if failures >= failureThreshold {
            state = .down(since: since)
            return .wentDown(since: since)
        }
        state = .suspect(failures: failures, since: since)
        return nil
    }

    public mutating func reset() {
        state = .healthy
    }
}
