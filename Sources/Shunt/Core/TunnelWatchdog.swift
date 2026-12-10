import Foundation
import ShuntCore

/// Brings the NE tunnel back when it went down behind the user's back and
/// tells them about it. Policy lives in `TunnelWatchdogTracker` (ShuntCore,
/// unit tested); this class feeds it the 3 s status poll and carries out the
/// events.
///
/// Two layers cover an extension crash: macOS relaunches the extension by
/// itself through the on-demand rule (works with the app closed), and this
/// watchdog restarts the tunnel if that did not happen. Either way the user
/// gets a notification — the 2026-12-10 outage was 27 silent minutes.
@MainActor
final class TunnelWatchdog {

    private let proxyManager: ProxyManager
    private let notifier: HealthNotifier
    private var tracker = TunnelWatchdogTracker()
    private var recovering = false

    init(proxyManager: ProxyManager, notifier: HealthNotifier) {
        self.proxyManager = proxyManager
        self.notifier = notifier
    }

    /// True while the tunnel is down although routing is enabled.
    var isDown: Bool { tracker.isDown }

    /// Called from the status poll with a fresh snapshot.
    func poll(_ snapshot: ProxyManager.TunnelSnapshot, busy: Bool) {
        let observation = TunnelWatchdogTracker.Observation(
            state: Self.state(for: snapshot.statusRaw),
            wantsTunnel: snapshot.isEnabled,
            busy: busy || proxyManager.tunnelOperationInFlight || recovering,
            operationGeneration: proxyManager.operationGeneration,
            connectedSince: snapshot.connectedSince,
            now: Date()
        )
        for event in tracker.observe(observation) {
            handle(event)
        }
    }

    private func handle(_ event: TunnelWatchdogTracker.Event) {
        switch event {
        case .dropped(let since):
            Log.error("watchdog: tunnel is DOWN but routing is enabled (since \(since))")
            notifier.postTunnelDropped(since: since)

        case .attemptRestart(let attempt):
            recovering = true
            Task { @MainActor in
                await proxyManager.recoverTunnel(attempt: attempt)
                recovering = false
            }

        case .recovered(let downtime, let attempts):
            Log.error("watchdog: tunnel recovered after \(Int(downtime))s (\(attempts) restart attempt(s))")
            notifier.postTunnelRecovered(downtime: downtime)

        case .cleared:
            Log.info("watchdog: outage cleared (routing turned off or operation in progress)")
            notifier.clearTunnelDown()

        case .restartedBySystem(let at):
            Task { @MainActor in
                let reason = await proxyManager.lastDisconnectReason()
                Log.error("watchdog: tunnel was restarted by macOS at \(at) — the extension stopped unexpectedly (last disconnect: \(reason))")
                notifier.postTunnelRestartedBySystem(at: at)
            }
        }
    }

    private static func state(for statusRaw: Int) -> TunnelWatchdogTracker.TunnelState {
        switch statusRaw {
        case 1: return .disconnected
        case 3: return .connected
        case 2, 4, 5: return .transitioning
        default: return .notConfigured   // 0 = invalid / no configuration
        }
    }
}
