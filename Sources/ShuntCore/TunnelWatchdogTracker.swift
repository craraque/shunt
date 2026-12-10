import Foundation

/// Decides, from periodic status polls, when the NE tunnel went down behind
/// the user's back and when to try bringing it back.
///
/// Pure state machine — no I/O, no clocks of its own — so the policy is unit
/// tested. The app feeds it one observation per status poll and carries out
/// the returned events.
///
/// "Behind the user's back" means: the saved configuration still says the
/// tunnel should be on, and Shunt itself is not in the middle of an
/// enable / disable / reload. The motivating case is the system extension
/// process dying (2026-12-10, SIGPIPE): macOS marks the session "Plugin
/// failed" and leaves it disconnected.
public struct TunnelWatchdogTracker {

    public enum TunnelState: Equatable {
        /// No configuration installed.
        case notConfigured
        case disconnected
        /// connecting / reasserting / disconnecting.
        case transitioning
        case connected
    }

    public struct Observation {
        public var state: TunnelState
        /// The saved configuration is enabled (the user wants routing on).
        public var wantsTunnel: Bool
        /// Shunt is changing the tunnel itself right now.
        public var busy: Bool
        /// Bumped every time Shunt starts an operation on the tunnel. Lets
        /// the tracker tell its own restarts from ones macOS did.
        public var operationGeneration: Int
        /// When the current session connected (nil unless connected).
        public var connectedSince: Date?
        public var now: Date

        public init(
            state: TunnelState,
            wantsTunnel: Bool,
            busy: Bool,
            operationGeneration: Int,
            connectedSince: Date?,
            now: Date
        ) {
            self.state = state
            self.wantsTunnel = wantsTunnel
            self.busy = busy
            self.operationGeneration = operationGeneration
            self.connectedSince = connectedSince
            self.now = now
        }
    }

    public enum Event: Equatable {
        /// The tunnel is down although it should be up. Emitted once per outage.
        case dropped(since: Date)
        /// Time to (re)try starting the tunnel. `attempt` starts at 1.
        case attemptRestart(attempt: Int)
        /// Back up after a `dropped`.
        case recovered(downtime: TimeInterval, attempts: Int)
        /// The outage ended because the user turned routing off or took over.
        case cleared
        /// Connected, but as a new session nobody in Shunt asked for: macOS
        /// restarted the extension (on-demand) between two polls.
        case restartedBySystem(at: Date)
    }

    /// Consecutive disconnected polls required before declaring a drop.
    /// Rides out the instant between Shunt saving the configuration and
    /// starting the tunnel.
    public let confirmationPolls: Int
    /// Delay before retry N+1, indexed by attempts already made; the last
    /// value repeats.
    public let retryDelays: [TimeInterval]

    public private(set) var downSince: Date?
    public private(set) var attempts = 0
    private var disconnectedPolls = 0
    private var nextAttemptAt: Date?
    private var lastConnectedSince: Date?
    /// `operationGeneration` as of the last connected observation.
    private var connectedGeneration: Int?

    public init(confirmationPolls: Int = 2, retryDelays: [TimeInterval] = [15, 30, 60]) {
        self.confirmationPolls = max(1, confirmationPolls)
        self.retryDelays = retryDelays.isEmpty ? [60] : retryDelays
    }

    public var isDown: Bool { downSince != nil }

    public mutating func observe(_ o: Observation) -> [Event] {
        // Not ours to fix: routing is off, or Shunt is mid-operation.
        guard o.wantsTunnel, !o.busy, o.state != .notConfigured else {
            lastConnectedSince = o.state == .connected ? o.connectedSince : nil
            connectedGeneration = o.operationGeneration
            return resetOutage(emitCleared: true)
        }

        switch o.state {
        case .connected:
            var events: [Event] = []
            if let since = downSince {
                events.append(.recovered(downtime: o.now.timeIntervalSince(since), attempts: attempts))
                _ = resetOutage(emitCleared: false)
            } else if let previous = lastConnectedSince,
                      let current = o.connectedSince,
                      current.timeIntervalSince(previous) > 1,
                      connectedGeneration == o.operationGeneration {
                // Same generation, newer session: nobody in Shunt restarted it.
                events.append(.restartedBySystem(at: current))
            }
            disconnectedPolls = 0
            lastConnectedSince = o.connectedSince
            connectedGeneration = o.operationGeneration
            return events

        case .transitioning:
            disconnectedPolls = 0
            return []

        case .disconnected:
            disconnectedPolls += 1
            guard disconnectedPolls >= confirmationPolls else { return [] }
            var events: [Event] = []
            if downSince == nil {
                downSince = o.now
                events.append(.dropped(since: o.now))
            }
            if nextAttemptAt.map({ o.now >= $0 }) ?? true {
                let delay = retryDelays[min(attempts, retryDelays.count - 1)]
                attempts += 1
                nextAttemptAt = o.now.addingTimeInterval(delay)
                events.append(.attemptRestart(attempt: attempts))
            }
            return events

        case .notConfigured:
            return []
        }
    }

    private mutating func resetOutage(emitCleared: Bool) -> [Event] {
        let wasDown = downSince != nil
        downSince = nil
        attempts = 0
        disconnectedPolls = 0
        nextAttemptAt = nil
        return (wasDown && emitCleared) ? [.cleared] : []
    }
}
