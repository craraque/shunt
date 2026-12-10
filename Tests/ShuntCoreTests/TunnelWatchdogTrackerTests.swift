import XCTest
@testable import ShuntCore

final class TunnelWatchdogTrackerTests: XCTestCase {

    private typealias State = TunnelWatchdogTracker.TunnelState
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let session1 = Date(timeIntervalSince1970: 1_799_000_000)

    private func obs(
        _ state: State,
        at seconds: TimeInterval,
        wants: Bool = true,
        busy: Bool = false,
        generation: Int = 1,
        connectedSince: Date? = nil
    ) -> TunnelWatchdogTracker.Observation {
        .init(
            state: state,
            wantsTunnel: wants,
            busy: busy,
            operationGeneration: generation,
            connectedSince: state == .connected ? (connectedSince ?? session1) : nil,
            now: t0.addingTimeInterval(seconds)
        )
    }

    func testSteadyConnectedEmitsNothing() {
        var tracker = TunnelWatchdogTracker()
        for i in 0..<5 {
            XCTAssertEqual(tracker.observe(obs(.connected, at: Double(i) * 3)), [])
        }
        XCTAssertFalse(tracker.isDown)
    }

    /// The 2026-12-10 case: extension dies, session stays disconnected.
    func testUnexpectedDropIsConfirmedThenRestartIsAttempted() {
        var tracker = TunnelWatchdogTracker()
        XCTAssertEqual(tracker.observe(obs(.connected, at: 0)), [])
        // One disconnected poll alone is not enough.
        XCTAssertEqual(tracker.observe(obs(.disconnected, at: 3)), [])
        XCTAssertEqual(
            tracker.observe(obs(.disconnected, at: 6)),
            [.dropped(since: t0.addingTimeInterval(6)), .attemptRestart(attempt: 1)]
        )
        XCTAssertTrue(tracker.isDown)
    }

    func testRecoveryReportsDowntimeAndAttempts() {
        var tracker = TunnelWatchdogTracker()
        _ = tracker.observe(obs(.connected, at: 0))
        _ = tracker.observe(obs(.disconnected, at: 3))
        _ = tracker.observe(obs(.disconnected, at: 6))
        XCTAssertEqual(tracker.observe(obs(.transitioning, at: 9)), [])
        let session2 = t0.addingTimeInterval(10)
        XCTAssertEqual(
            tracker.observe(obs(.connected, at: 12, connectedSince: session2)),
            [.recovered(downtime: 6, attempts: 1)]
        )
        XCTAssertFalse(tracker.isDown)
        // And the new session is not then reported as a system restart.
        XCTAssertEqual(tracker.observe(obs(.connected, at: 15, connectedSince: session2)), [])
    }

    func testRetriesBackOffAndTheLastDelayRepeats() {
        var tracker = TunnelWatchdogTracker(confirmationPolls: 1, retryDelays: [15, 30])
        var attemptTimes: [TimeInterval] = []
        for second in stride(from: 0.0, through: 120.0, by: 3.0) {
            for event in tracker.observe(obs(.disconnected, at: second)) {
                if case .attemptRestart = event { attemptTimes.append(second) }
            }
        }
        // t=0, +15, +30, +30, +30
        XCTAssertEqual(attemptTimes, [0, 15, 45, 75, 105])
    }

    func testDropIsAnnouncedOnlyOncePerOutage() {
        var tracker = TunnelWatchdogTracker(confirmationPolls: 1)
        var drops = 0
        for second in stride(from: 0.0, through: 90.0, by: 3.0) {
            drops += tracker.observe(obs(.disconnected, at: second))
                .filter { if case .dropped = $0 { return true } else { return false } }
                .count
        }
        XCTAssertEqual(drops, 1)
    }

    func testDisconnectedWhileRoutingIsOffIsNotADrop() {
        var tracker = TunnelWatchdogTracker()
        for i in 0..<5 {
            XCTAssertEqual(tracker.observe(obs(.disconnected, at: Double(i) * 3, wants: false)), [])
        }
    }

    func testDisconnectedWhileShuntIsBusyIsNotADrop() {
        var tracker = TunnelWatchdogTracker()
        _ = tracker.observe(obs(.connected, at: 0))
        for i in 1..<6 {
            XCTAssertEqual(tracker.observe(obs(.disconnected, at: Double(i) * 3, busy: true)), [])
        }
    }

    func testTransitionBetweenDisconnectedPollsResetsConfirmation() {
        var tracker = TunnelWatchdogTracker()
        XCTAssertEqual(tracker.observe(obs(.disconnected, at: 0)), [])
        XCTAssertEqual(tracker.observe(obs(.transitioning, at: 3)), [])
        XCTAssertEqual(tracker.observe(obs(.disconnected, at: 6)), [])
    }

    func testUserTurningRoutingOffDuringOutageClearsIt() {
        var tracker = TunnelWatchdogTracker(confirmationPolls: 1)
        _ = tracker.observe(obs(.disconnected, at: 0))
        XCTAssertTrue(tracker.isDown)
        XCTAssertEqual(tracker.observe(obs(.disconnected, at: 3, wants: false)), [.cleared])
        XCTAssertFalse(tracker.isDown)
        XCTAssertEqual(tracker.observe(obs(.disconnected, at: 6, wants: false)), [])
    }

    func testEnabledButDisconnectedAtLaunchIsRecovered() {
        // App starts and finds the tunnel down with routing still enabled.
        var tracker = TunnelWatchdogTracker()
        XCTAssertEqual(tracker.observe(obs(.disconnected, at: 0)), [])
        XCTAssertEqual(
            tracker.observe(obs(.disconnected, at: 3)),
            [.dropped(since: t0.addingTimeInterval(3)), .attemptRestart(attempt: 1)]
        )
    }

    func testNotConfiguredEmitsNothing() {
        var tracker = TunnelWatchdogTracker(confirmationPolls: 1)
        XCTAssertEqual(tracker.observe(obs(.notConfigured, at: 0)), [])
        XCTAssertEqual(tracker.observe(obs(.notConfigured, at: 3)), [])
    }

    // MARK: - Restarts macOS did on its own (on-demand)

    func testNewSessionNobodyAskedForIsReportedAsSystemRestart() {
        var tracker = TunnelWatchdogTracker()
        _ = tracker.observe(obs(.connected, at: 0))
        let session2 = t0.addingTimeInterval(4)
        XCTAssertEqual(
            tracker.observe(obs(.connected, at: 6, connectedSince: session2)),
            [.restartedBySystem(at: session2)]
        )
        XCTAssertEqual(tracker.observe(obs(.connected, at: 9, connectedSince: session2)), [])
    }

    func testSystemRestartSeenThroughOneDisconnectedPoll() {
        var tracker = TunnelWatchdogTracker()
        _ = tracker.observe(obs(.connected, at: 0))
        XCTAssertEqual(tracker.observe(obs(.disconnected, at: 3)), [])
        let session2 = t0.addingTimeInterval(4)
        XCTAssertEqual(
            tracker.observe(obs(.connected, at: 6, connectedSince: session2)),
            [.restartedBySystem(at: session2)]
        )
    }

    func testReloadByShuntIsNotReportedEvenIfNoPollSawItBusy() {
        var tracker = TunnelWatchdogTracker()
        _ = tracker.observe(obs(.connected, at: 0, generation: 1))
        let session2 = t0.addingTimeInterval(2)
        // The reload began and ended between two polls: only the generation tells.
        XCTAssertEqual(tracker.observe(obs(.connected, at: 3, generation: 2, connectedSince: session2)), [])
    }

    func testReloadByShuntSeenMidTransitionIsNotReported() {
        var tracker = TunnelWatchdogTracker()
        _ = tracker.observe(obs(.connected, at: 0, generation: 1))
        XCTAssertEqual(tracker.observe(obs(.transitioning, at: 3, generation: 2)), [])
        let session2 = t0.addingTimeInterval(4)
        XCTAssertEqual(tracker.observe(obs(.connected, at: 6, generation: 2, connectedSince: session2)), [])
    }

    func testSameSessionWithSubSecondJitterIsNotARestart() {
        var tracker = TunnelWatchdogTracker()
        _ = tracker.observe(obs(.connected, at: 0))
        XCTAssertEqual(
            tracker.observe(obs(.connected, at: 3, connectedSince: session1.addingTimeInterval(0.4))),
            []
        )
    }
}
