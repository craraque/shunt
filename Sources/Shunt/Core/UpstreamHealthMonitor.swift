import Foundation
import ShuntCore

/// Runtime watchdog for the SOCKS upstream. Runs only while the NE tunnel is
/// connected; probes on an interval, feeds `UpstreamHealthTracker`, and
/// notifies once per outage. Never acts on its own — recovery is the user's
/// click (`restartUpstream`).
@MainActor
final class UpstreamHealthMonitor: ObservableObject {

    @Published private(set) var isDown: Bool = false
    @Published private(set) var downSince: Date?
    /// True while a user-requested restart is in flight.
    @Published private(set) var isRestarting: Bool = false

    /// Fired on every published-state change so AppKit (menu-bar icon) can
    /// re-render without Combine plumbing.
    var onChange: (() -> Void)?

    /// Shared with `TunnelWatchdog`: one notification-center delegate per app.
    let notifier = HealthNotifier()
    private let settingsStore: SettingsStore
    private let proxyManager: ProxyManager
    private var tracker = UpstreamHealthTracker(failureThreshold: 3)
    private var loop: Task<Void, Never>?
    /// "Ignore" silences notifications until the next recovery.
    private var silenced = false

    init(settingsStore: SettingsStore, proxyManager: ProxyManager) {
        self.settingsStore = settingsStore
        self.proxyManager = proxyManager
    }

    var canRestart: Bool {
        !settingsStore.load().launcher.stages.isEmpty
    }

    /// Hooks notification actions. `onOpenSettings` handles the banner body
    /// click and the "no launcher" case.
    func install(onOpenSettings: @escaping () -> Void) {
        notifier.onRestart = { [weak self] in self?.restartUpstream() }
        notifier.onIgnore = { [weak self] in self?.ignore() }
        notifier.onOpen = onOpenSettings
        notifier.install()
    }

    /// Called from the 3 s status poll. Starts the loop on `connected`,
    /// stops (and clears state) on anything else.
    func tunnelStatusChanged(connected: Bool) {
        let settings = settingsStore.load().healthMonitor
        if connected && settings.enabled {
            guard loop == nil else { return }
            start(settings)
        } else {
            stop()
        }
    }

    /// Re-read settings (Advanced tab edits) by restarting the loop.
    func settingsChanged() {
        guard loop != nil else { return }
        stop()
        let settings = settingsStore.load().healthMonitor
        if settings.enabled { start(settings) }
    }

    func ignore() {
        silenced = true
        notifier.clearDown()
        Log.info("health: outage ignored by user")
    }

    func restartUpstream() {
        guard !isRestarting else { return }
        isRestarting = true
        notifier.clearDown()
        onChange?()
        Log.info("health: user requested upstream restart")
        Task { @MainActor in
            await proxyManager.restartUpstream()
            isRestarting = false
            onChange?()
            // Probe right away instead of waiting a full interval.
            await probeOnce()
        }
    }

    // MARK: - Loop

    private func start(_ settings: HealthMonitorSettings) {
        tracker = UpstreamHealthTracker(failureThreshold: settings.failureThreshold)
        let interval = UInt64(max(5, settings.intervalSeconds)) * 1_000_000_000
        Log.info("health: monitor started (every \(settings.intervalSeconds)s, threshold \(settings.failureThreshold))")
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled else { break }
                await self?.probeOnce()
            }
        }
    }

    private func stop() {
        guard loop != nil || isDown else { return }
        loop?.cancel()
        loop = nil
        tracker.reset()
        silenced = false
        if isDown {
            notifier.clearDown()
        }
        setDown(false, since: nil)
        Log.info("health: monitor stopped")
    }

    private func probeOnce() async {
        // A launcher start/stop in flight (enable, disable, restart) makes
        // the upstream legitimately unreachable — don't count it.
        guard !ProxyActivity.shared.busy, !isRestarting else { return }
        let upstream = settingsStore.load().upstream
        let result = await LauncherProbes.socks5Reachable(host: upstream.host, port: upstream.port)
        guard loop != nil else { return }
        let event = tracker.record(ok: result.ok)
        if !result.ok {
            Log.info("health: probe \(upstream.host):\(upstream.port) failed (\(result.detail)) state=\(tracker.state)")
        }
        switch event {
        case .wentDown(let since):
            Log.error("health: upstream \(upstream.host):\(upstream.port) DOWN since \(since)")
            setDown(true, since: since)
            if !silenced {
                notifier.postDown(upstream: "\(upstream.host):\(upstream.port)", since: since, canRestart: canRestart)
            }
        case .recovered(let downtime):
            Log.info("health: upstream recovered after \(Int(downtime))s")
            let wasSilenced = silenced
            silenced = false
            setDown(false, since: nil)
            if !wasSilenced {
                notifier.postRecovered(downtime: downtime)
            }
        case nil:
            break
        }
    }

    private func setDown(_ down: Bool, since: Date?) {
        guard isDown != down || downSince != since else { return }
        isDown = down
        downSince = since
        onChange?()
    }
}
