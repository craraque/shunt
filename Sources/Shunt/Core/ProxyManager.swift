import Foundation
import NetworkExtension
import ShuntCore

final class ProxyManager {
    private static let providerBundleIdentifier = "com.craraque.shunt.proxy"
    private static let displayName = "Shunt"

    /// Posted (on the main queue) when the upstream launcher fails during
    /// `enable()` with a non-cancellation error. `userInfo["error"]` is the
    /// localized description. UI consumers subscribe to surface the failure
    /// inline so the toggle can snap back and an error banner can render.
    ///
    /// Cancellation (Disable clicked mid-enable, or Shunt internally asked
    /// the launcher to stop) is **not** posted — that's the user's own
    /// action, not a failure, and bouncing the toggle based on it would
    /// recreate the exact self-cancel loop we fixed.
    static let launcherFailedNotification = Notification.Name("ShuntLauncherFailed")

    private let settingsStore = SettingsStore()

    // MARK: - Operation tracking (read by the tunnel watchdog)

    private let operationLock = NSLock()
    private var _operationGeneration = 0
    private var _operationBusyUntil = Date.distantPast

    /// Bumped whenever Shunt itself starts changing the tunnel (enable,
    /// reload, disable). Lets the watchdog tell those from a restart macOS
    /// did on its own.
    var operationGeneration: Int {
        operationLock.lock(); defer { operationLock.unlock() }
        return _operationGeneration
    }

    /// True while an enable / reload / disable is working on the tunnel.
    /// Self-expiring so an early-return error path can never leave the
    /// watchdog muted for good.
    var tunnelOperationInFlight: Bool {
        operationLock.lock(); defer { operationLock.unlock() }
        return Date() < _operationBusyUntil
    }

    private func beginTunnelOperation() {
        operationLock.lock()
        _operationGeneration += 1
        _operationBusyUntil = Date().addingTimeInterval(20)
        operationLock.unlock()
    }

    private func endTunnelOperation() {
        operationLock.lock()
        _operationGeneration += 1
        _operationBusyUntil = .distantPast
        operationLock.unlock()
    }

    /// Ask macOS to keep the tunnel up by itself: with an always-connect
    /// on-demand rule the system relaunches the extension if its process
    /// dies, even when the Shunt app is not running. `disable()` turns this
    /// off before stopping, otherwise the system would start it right back.
    private static func applyOnDemand(to manager: NETransparentProxyManager) {
        manager.onDemandRules = [NEOnDemandRuleConnect()]
        manager.isOnDemandEnabled = true
    }

    /// Public entry point. Runs the upstream launcher first (if any stages
    /// are configured); only proceeds to the NE tunnel setup if the launcher
    /// succeeds. An empty launcher is a no-op — behaviour identical to pre-3f
    /// builds.
    func enable() {
        beginTunnelOperation()
        Task { @MainActor in
            ProxyActivity.shared.begin()
            defer { ProxyActivity.shared.end() }
            let settings = settingsStore.load()
            if !settings.launcher.stages.isEmpty {
                ProxyActivity.shared.seed(from: settings.launcher)
                do {
                    Log.info("launcher: starting \(settings.launcher.stages.count) stage(s)")
                    try await AppServices.shared.launcherEngine.startAll(
                        launcher: settings.launcher,
                        upstream: settings.upstream,
                        onEvent: { event in
                            Log.info("launcher: stage=\(event.stageIndex + 1) \"\(event.entryName)\" → \(event.state) owned=\(event.ownedByUs)\(event.detail.map { " [\($0)]" } ?? "")")
                            Task { @MainActor in
                                ProxyActivity.shared.record(event)
                            }
                        }
                    )
                    Log.info("launcher: all stages healthy — proceeding to tunnel")
                } catch is CancellationError {
                    // Intentional cancellation (Disable clicked during enable,
                    // or a second enable cancelled us). Not a failure — do not
                    // post the launcherFailed notification or the toggle UI
                    // would bounce off on every rapid Enable→Disable cycle.
                    Log.info("launcher: cancelled — tunnel NOT enabled")
                    return
                } catch {
                    Log.error("launcher failed: \(error.localizedDescription) — NOT enabling tunnel")
                    await MainActor.run {
                        NotificationCenter.default.post(
                            name: Self.launcherFailedNotification,
                            object: nil,
                            userInfo: ["error": error.localizedDescription]
                        )
                    }
                    return
                }
            }
            self.enableTunnel()
        }
    }

    /// Existing tunnel-enable logic, invoked after the launcher has brought
    /// all prerequisites up (or immediately when there are no prerequisites).
    private func enableTunnel() {
        Log.info("ProxyManager.enableTunnel: loadAllFromPreferences (callback)")
        beginTunnelOperation()
        NETransparentProxyManager.loadAllFromPreferences { managers, error in
            if let error {
                let ns = error as NSError
                Log.error("loadAll failed: domain=\(ns.domain) code=\(ns.code) desc=\(ns.localizedDescription)")
                self.endTunnelOperation()
                return
            }
            Log.info("loadAll returned \(managers?.count ?? 0) manager(s)")
            let manager = managers?.first ?? NETransparentProxyManager()

            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = Self.providerBundleIdentifier
            proto.serverAddress = Self.displayName
            let settings = self.settingsStore.load()
            do {
                proto.providerConfiguration = try SettingsStore.encodeForProvider(settings)
                Log.info("providerConfiguration set: \(settings.managedApps.count) app(s), upstream=\(settings.upstream.host):\(settings.upstream.port)")
            } catch {
                Log.error("failed to encode providerConfiguration: \(error.localizedDescription)")
            }
            manager.protocolConfiguration = proto
            manager.localizedDescription = Self.displayName
            manager.isEnabled = true
            Self.applyOnDemand(to: manager)

            Log.info("calling saveToPreferences (callback)")
            manager.saveToPreferences { error in
                if let error {
                    let ns = error as NSError
                    Log.error("save failed: domain=\(ns.domain) code=\(ns.code) desc=\(ns.localizedDescription) info=\(ns.userInfo)")
                    self.endTunnelOperation()
                    return
                }
                Log.info("save succeeded, calling loadFromPreferences")
                manager.loadFromPreferences { error in
                    if let error {
                        let ns = error as NSError
                        Log.error("reload failed: domain=\(ns.domain) code=\(ns.code) desc=\(ns.localizedDescription)")
                        self.endTunnelOperation()
                        return
                    }
                    // startVPNTunnel on an already-running tunnel is a no-op,
                    // so the provider never re-reads the new providerConfiguration.
                    // When the tunnel is already up we must stopVPNTunnel first,
                    // wait for the status to become .disconnected, then start again.
                    let status = manager.connection.status
                    let alreadyRunning = status != .disconnected && status != .invalid
                    if alreadyRunning {
                        Log.info("tunnel already running (status=\(status.rawValue)) — restarting to pick up new providerConfiguration")
                        manager.connection.stopVPNTunnel()
                        self.waitForDisconnected(manager) {
                            Self.startTunnel(manager)
                            self.endTunnelOperation()
                        }
                    } else {
                        Log.info("reload succeeded, starting tunnel")
                        Self.startTunnel(manager)
                        self.endTunnelOperation()
                    }
                }
            }
        }
    }

    private static func startTunnel(_ manager: NETransparentProxyManager) {
        do {
            try manager.connection.startVPNTunnel()
            Log.info("startVPNTunnel OK")
        } catch {
            let ns = error as NSError
            Log.error("startVPNTunnel failed: domain=\(ns.domain) code=\(ns.code) desc=\(ns.localizedDescription)")
        }
    }

    /// Poll connection.status until the stopped tunnel can be started again,
    /// up to ~5 s. NE has no native completion callback for stop; polling is
    /// the standard recipe (see TN3120 sample code).
    ///
    /// With on-demand enabled macOS may bring the tunnel straight back after
    /// our stop. Once the stop has been observed (`sawStop`), a tunnel that
    /// is connecting/connected again is that fresh session — done, and the
    /// caller's startVPNTunnel is then a harmless no-op.
    private func waitForDisconnected(
        _ manager: NETransparentProxyManager,
        attempts: Int = 0,
        sawStop: Bool = false,
        completion: @escaping () -> Void
    ) {
        let status = manager.connection.status
        let restartedBySystem = sawStop && (status == .connecting || status == .connected)
        if status == .disconnected || status == .invalid || restartedBySystem || attempts >= 50 {
            if restartedBySystem {
                Log.info("tunnel already restarting on demand (status=\(status.rawValue))")
            } else if attempts >= 50 {
                Log.error("timed out waiting for disconnected (status=\(status.rawValue)) — starting anyway")
            }
            completion()
            return
        }
        let stopSeen = sawStop || status == .disconnecting
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.waitForDisconnected(manager, attempts: attempts + 1, sawStop: stopSeen, completion: completion)
        }
    }

    /// Push the current on-disk settings (rules + upstream) into the running
    /// provider via NETunnelProviderSession IPC. Does NOT cycle the tunnel
    /// and does NOT touch the upstream launcher, so Tart / sshuttle / any
    /// other dependency keeps running. The on-disk providerConfiguration is
    /// also refreshed so a future cold-start has the latest rules.
    ///
    /// Call from the Apply button on the Rules tab. Safe to call when the
    /// tunnel is idle — the IPC leg is skipped and only the persistent
    /// config is updated.
    func applyRulesLive(completion: @escaping (Result<Void, Swift.Error>) -> Void = { _ in }) {
        let settings = settingsStore.load()
        NETransparentProxyManager.loadAllFromPreferences { managers, error in
            if let error {
                Log.error("applyRulesLive loadAll failed: \(error.localizedDescription)")
                completion(.failure(error))
                return
            }
            guard let manager = managers?.first else {
                Log.info("applyRulesLive: no manager configured — nothing to update")
                completion(.failure(NSError(
                    domain: "Shunt.ProxyManager",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Proxy is not configured"]
                )))
                return
            }

            let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
            proto.providerBundleIdentifier = Self.providerBundleIdentifier
            proto.serverAddress = Self.displayName
            do {
                proto.providerConfiguration = try SettingsStore.encodeForProvider(settings)
            } catch {
                Log.error("applyRulesLive encode failed: \(error.localizedDescription)")
                completion(.failure(error))
                return
            }
            manager.protocolConfiguration = proto

            manager.saveToPreferences { error in
                if let error {
                    let ns = error as NSError
                    Log.error("applyRulesLive save failed: domain=\(ns.domain) code=\(ns.code) desc=\(ns.localizedDescription)")
                    completion(.failure(error))
                    return
                }
                manager.loadFromPreferences { _ in
                    let extensionHealth = SystemExtensionManager.currentHealth()
                    if extensionHealth.status == .updateRequired || extensionHealth.status == .awaitingUserApproval || extensionHealth.status == .restartRequired {
                        let message = "Configuration saved. Live apply requires System Extension update (active \(extensionHealth.activeDisplay), bundled \(extensionHealth.bundledDisplay))."
                        Log.error("applyRulesLive: \(message)")
                        completion(.failure(NSError(
                            domain: "Shunt.ProxyManager",
                            code: 4,
                            userInfo: [NSLocalizedDescriptionKey: message]
                        )))
                        return
                    }
                    let status = manager.connection.status
                    guard status == .connected || status == .reasserting else {
                        Log.info("applyRulesLive: tunnel not active (status=\(status.rawValue)) — providerConfiguration persisted; provider will read on next start")
                        completion(.success(()))
                        return
                    }
                    // Apple's `NETunnelProviderSession.sendProviderMessage()`
                    // silently drops messages destined for
                    // `NETransparentProxyProvider` on current macOS — the SE
                    // never receives `handleAppMessage`. Trigger the live
                    // re-read via a cross-process Darwin notification
                    // instead; NE has already updated the SE's
                    // `protocolConfiguration` in-place via the preceding
                    // `saveToPreferences`, so the SE just needs the cue to
                    // re-read it.
                    Self.postApplyRulesDarwinNotification()
                    Log.info("applyRulesLive: posted Darwin notification \(SettingsStore.applyRulesDarwinNotification)")
                    completion(.success(()))
                }
            }
        }
    }

    private static func postApplyRulesDarwinNotification() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(SettingsStore.applyRulesDarwinNotification as CFString),
            nil,
            nil,
            true
        )
    }

    /// Restart the NE tunnel to force the provider to re-read state from
    /// scratch. Does NOT touch the upstream launcher — Tart / sshuttle /
    /// etc. stay running. Active TCP flows through Shunt are dropped while
    /// the tunnel cycles (typically 1-2 s).
    ///
    /// Call from the "Reload Tunnel" button on the General tab when Apply
    /// is not enough (e.g. you need a fresh SOCKS bridge pool).
    func reloadTunnel(completion: @escaping (Result<Void, Swift.Error>) -> Void = { _ in }) {
        Log.info("ProxyManager.reloadTunnel")
        beginTunnelOperation()
        NETransparentProxyManager.loadAllFromPreferences { managers, error in
            if let error {
                Log.error("reloadTunnel loadAll failed: \(error.localizedDescription)")
                self.endTunnelOperation()
                completion(.failure(error))
                return
            }
            guard let manager = managers?.first else {
                Log.info("reloadTunnel: no manager configured")
                self.endTunnelOperation()
                completion(.failure(NSError(
                    domain: "Shunt.ProxyManager",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Proxy is not configured"]
                )))
                return
            }

            // Refresh providerConfiguration so the restarted tunnel picks up
            // current settings — same as enableTunnel does.
            let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
            proto.providerBundleIdentifier = Self.providerBundleIdentifier
            proto.serverAddress = Self.displayName
            let settings = self.settingsStore.load()
            do {
                proto.providerConfiguration = try SettingsStore.encodeForProvider(settings)
            } catch {
                Log.error("reloadTunnel encode failed: \(error.localizedDescription)")
            }
            manager.protocolConfiguration = proto
            manager.isEnabled = true
            Self.applyOnDemand(to: manager)

            manager.saveToPreferences { error in
                if let error {
                    Log.error("reloadTunnel save failed: \(error.localizedDescription)")
                    self.endTunnelOperation()
                    completion(.failure(error))
                    return
                }
                manager.loadFromPreferences { _ in
                    let status = manager.connection.status
                    let alreadyRunning = status != .disconnected && status != .invalid
                    if alreadyRunning {
                        Log.info("reloadTunnel: stopping (status=\(status.rawValue))")
                        manager.connection.stopVPNTunnel()
                        self.waitForDisconnected(manager) {
                            Self.startTunnel(manager)
                            self.endTunnelOperation()
                            completion(.success(()))
                        }
                    } else {
                        Log.info("reloadTunnel: tunnel not running — starting")
                        Self.startTunnel(manager)
                        self.endTunnelOperation()
                        completion(.success(()))
                    }
                }
            }
        }
    }

    func disable() async {
        beginTunnelOperation()
        await MainActor.run { ProxyActivity.shared.begin() }
        defer {
            endTunnelOperation()
            Task { @MainActor in
                ProxyActivity.shared.reset()
                ProxyActivity.shared.end()
            }
        }
        do {
            let managers = try await NETransparentProxyManager.loadAllFromPreferences()
            guard let manager = managers.first else {
                Log.info("No manager to disable")
                await stopLauncherIfAny()
                return
            }
            // Order matters: on-demand must be off (and saved) BEFORE the
            // stop, or macOS starts the tunnel right back.
            manager.isOnDemandEnabled = false
            manager.isEnabled = false
            try await manager.saveToPreferences()
            manager.connection.stopVPNTunnel()
            Log.info("Proxy disabled")
        } catch {
            Log.error("ProxyManager.disable failed: \(error.localizedDescription)")
        }
        await stopLauncherIfAny()
    }

    /// Health-monitor recovery: bounce the upstream launcher (stop → start)
    /// while leaving the NE tunnel up, so the system extension is never
    /// cycled. Failures surface through `launcherFailedNotification`.
    func restartUpstream() async {
        let settings = settingsStore.load()
        guard !settings.launcher.stages.isEmpty else {
            Log.info("restartUpstream: no launcher stages configured — nothing to restart")
            return
        }
        await MainActor.run {
            ProxyActivity.shared.begin()
            ProxyActivity.shared.seed(from: settings.launcher)
        }
        defer {
            Task { @MainActor in ProxyActivity.shared.end() }
        }
        Log.info("restartUpstream: stopping launcher")
        await stopLauncherIfAny()
        do {
            Log.info("restartUpstream: starting launcher")
            try await AppServices.shared.launcherEngine.startAll(
                launcher: settings.launcher,
                upstream: settings.upstream,
                onEvent: { event in
                    Log.info("launcher restart: stage=\(event.stageIndex + 1) \"\(event.entryName)\" → \(event.state) owned=\(event.ownedByUs)\(event.detail.map { " [\($0)]" } ?? "")")
                    Task { @MainActor in
                        ProxyActivity.shared.record(event)
                    }
                }
            )
            Log.info("restartUpstream: all stages healthy")
        } catch is CancellationError {
            Log.info("restartUpstream: cancelled")
        } catch {
            Log.error("restartUpstream failed: \(error.localizedDescription)")
            await MainActor.run {
                NotificationCenter.default.post(
                    name: Self.launcherFailedNotification,
                    object: nil,
                    userInfo: ["error": error.localizedDescription]
                )
            }
        }
    }

    /// Tears down anything the upstream launcher started. Safe to call even
    /// when no launcher was configured (no-op).
    private func stopLauncherIfAny() async {
        let settings = settingsStore.load()
        guard !settings.launcher.stages.isEmpty else { return }
        Log.info("launcher: stopping (stages=\(settings.launcher.stages.count))")
        await AppServices.shared.launcherEngine.stopAll(
            launcher: settings.launcher,
            onEvent: { event in
                Log.info("launcher stop: stage=\(event.stageIndex + 1) \"\(event.entryName)\" → \(event.state) owned=\(event.ownedByUs)")
                Task { @MainActor in
                    ProxyActivity.shared.record(event)
                }
            }
        )
    }

    func removeConfig(completion: @escaping () -> Void) {
        // Clear BOTH NETransparentProxyManager (current) AND NEAppProxyProviderManager
        // (legacy, left over from earlier sessions) configs.
        Log.info("ProxyManager.removeConfig: scanning both NETransparentProxyManager + NEAppProxyProviderManager")
        let outer = DispatchGroup()

        outer.enter()
        NETransparentProxyManager.loadAllFromPreferences { managers, error in
            if let error {
                let ns = error as NSError
                Log.error("NETransparentProxyManager loadAll failed: domain=\(ns.domain) code=\(ns.code) desc=\(ns.localizedDescription)")
                outer.leave()
                return
            }
            let list = managers ?? []
            Log.info("NETransparentProxyManager: \(list.count)")
            let inner = DispatchGroup()
            for manager in list {
                inner.enter()
                manager.removeFromPreferences { error in
                    if let error {
                        Log.error("remove (transparent) failed: \(error.localizedDescription)")
                    } else {
                        Log.info("removed transparent manager \(manager.localizedDescription ?? "?")")
                    }
                    inner.leave()
                }
            }
            inner.notify(queue: .main) { outer.leave() }
        }

        outer.enter()
        NEAppProxyProviderManager.loadAllFromPreferences { managers, error in
            if let error {
                let ns = error as NSError
                Log.error("NEAppProxyProviderManager loadAll failed: domain=\(ns.domain) code=\(ns.code) desc=\(ns.localizedDescription)")
                outer.leave()
                return
            }
            let list = managers ?? []
            Log.info("NEAppProxyProviderManager: \(list.count)")
            let inner = DispatchGroup()
            for manager in list {
                inner.enter()
                manager.removeFromPreferences { error in
                    if let error {
                        Log.error("remove (app-proxy) failed: \(error.localizedDescription)")
                    } else {
                        Log.info("removed app-proxy manager \(manager.localizedDescription ?? "?")")
                    }
                    inner.leave()
                }
            }
            inner.notify(queue: .main) { outer.leave() }
        }

        outer.notify(queue: .main) {
            Log.info("removeConfig complete")
            completion()
        }
    }

    func status() async -> String {
        do {
            let managers = try await NETransparentProxyManager.loadAllFromPreferences()
            guard let manager = managers.first else { return "no-config" }
            return "enabled=\(manager.isEnabled) status=\(manager.connection.status.rawValue)"
        } catch {
            return "error=\(error.localizedDescription)"
        }
    }

    /// What the status poll needs in one preferences read.
    struct TunnelSnapshot {
        /// NEVPNStatus raw value. 0 if there's no manager configured.
        var statusRaw: Int = 0
        /// The saved configuration is enabled — the user wants routing on.
        var isEnabled: Bool = false
        var connectedSince: Date?
    }

    func snapshot() async -> TunnelSnapshot {
        do {
            let managers = try await NETransparentProxyManager.loadAllFromPreferences()
            guard let manager = managers.first else { return TunnelSnapshot() }
            return TunnelSnapshot(
                statusRaw: manager.connection.status.rawValue,
                isEnabled: manager.isEnabled,
                connectedSince: manager.connection.connectedDate
            )
        } catch {
            return TunnelSnapshot()
        }
    }

    /// Watchdog recovery: the tunnel is down although the configuration says
    /// it should be up (typically the extension process died). Logs why the
    /// last session ended and starts the tunnel again. Leaves the upstream
    /// launcher alone — only the NE session went away.
    func recoverTunnel(attempt: Int) async {
        do {
            let managers = try await NETransparentProxyManager.loadAllFromPreferences()
            guard let manager = managers.first, manager.isEnabled else {
                Log.info("recoverTunnel: nothing to recover (no enabled configuration)")
                return
            }
            let reason = await Self.lastDisconnectReason(manager)
            Log.error("recoverTunnel: attempt \(attempt) — tunnel is down but should be up (last disconnect: \(reason))")
            if !manager.isOnDemandEnabled {
                Self.applyOnDemand(to: manager)
                try await manager.saveToPreferences()
                try await manager.loadFromPreferences()
            }
            Self.startTunnel(manager)
        } catch {
            Log.error("recoverTunnel failed: \(error.localizedDescription)")
        }
    }

    /// Why the previous session ended, for the log ("none" when macOS has
    /// nothing recorded).
    func lastDisconnectReason() async -> String {
        guard let manager = try? await NETransparentProxyManager.loadAllFromPreferences().first else {
            return "no configuration"
        }
        return await Self.lastDisconnectReason(manager)
    }

    private static func lastDisconnectReason(_ manager: NETransparentProxyManager) async -> String {
        await withCheckedContinuation { continuation in
            manager.connection.fetchLastDisconnectError { error in
                guard let ns = error as NSError? else {
                    continuation.resume(returning: "none")
                    return
                }
                continuation.resume(returning: "\(ns.domain) \(ns.code) \(ns.localizedDescription)")
            }
        }
    }

    /// Installs that enabled routing before 0.4.12 have no on-demand rule.
    /// Add it in place (a preferences save does not cycle a running tunnel)
    /// so they get system-level relaunch without toggling routing.
    func ensureOnDemandIfEnabled() async {
        do {
            let managers = try await NETransparentProxyManager.loadAllFromPreferences()
            guard let manager = managers.first, manager.isEnabled, !manager.isOnDemandEnabled else { return }
            Self.applyOnDemand(to: manager)
            try await manager.saveToPreferences()
            Log.info("on-demand relaunch enabled on the existing configuration")
        } catch {
            Log.error("ensureOnDemandIfEnabled failed: \(error.localizedDescription)")
        }
    }

    /// NEVPNStatus raw value. 0 if there's no manager configured.
    func statusRaw() async -> Int {
        do {
            let managers = try await NETransparentProxyManager.loadAllFromPreferences()
            guard let manager = managers.first else { return 0 }
            return manager.connection.status.rawValue
        } catch {
            return 0
        }
    }

    /// Cached synchronous probe. Returns true if a previous status query saw
    /// a manager exist. Used by the menubar to distinguish "no extension" vs
    /// "extension present, tunnel just idle". Updated by the async probes.
    func hasAnyConfig() -> Bool {
        cachedHasConfig
    }

    private var cachedHasConfig = false

    func refreshCachedState() async {
        do {
            let managers = try await NETransparentProxyManager.loadAllFromPreferences()
            cachedHasConfig = !managers.isEmpty
        } catch {
            cachedHasConfig = false
        }
    }
}
