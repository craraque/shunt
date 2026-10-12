# Upstream health monitor — design

Date: 2026-10-12 · Status: approved (chat) · Target: v0.4.11 (app-only, no SE change)

## Problem

On 2026-10-11 22:10 the Parallels VM process was killed (stray `pkill`). The
system extension kept claiming Edge/Teams/Outlook flows and failing them with
`connect(10.211.55.6:1080) failed errno=64/60` for ~12 hours. Nothing told the
user. Launcher health probes only run during `enable()`; once the tunnel is up
nobody watches the upstream.

## Goal

While the tunnel is connected, Shunt detects that the SOCKS upstream stopped
answering, tells the user (notification + menu-bar icon + popover), and offers
a one-click "Restart upstream". Nothing runs without the user's click.

Success: kill/suspend the VM with Shunt routing → within ~45 s a macOS
notification appears; clicking "Restart upstream" brings the VM back and the
icon returns to routing; a "recovered" notification follows.

## Design

### Detection — `ShuntCore`
- `HealthMonitorSettings { enabled = true, intervalSeconds = 15, failureThreshold = 3 }`
  stored in `ShuntSettings.healthMonitor`; tolerant decode (missing → defaults).
  The running v0.4.10 SE ignores the unknown key.
- `LauncherProbes.socks5Reachable(host:port:timeout:)`: TCP connect + greeting
  `05 02 00 02`; `ok` when reply is `05 00` or `05 02` (server alive with or
  without auth). Timeout 3 s.
- `UpstreamHealthTracker` (pure value type): states `healthy | suspect(n) | down(since)`.
  `record(ok:at:) -> Event?` where Event ∈ {`wentDown(since)`, `recovered(downtime)`}.
  N consecutive failures → `down` (emits `wentDown` once). One success from any
  state → `healthy` (emits `recovered` only when leaving `down`).
  `reset()` on tunnel stop.

### Monitor — app (`UpstreamHealthMonitor`, @MainActor)
- Started when NE status becomes `connected` (3), stopped on anything else.
- Loop: sleep interval → probe → feed tracker → publish `isDown`, `downSince`.
- Skips probing while `ProxyActivity.busy` (launcher start/stop in progress)
  so a user-initiated restart doesn't count as failures.
- "Ignore" silences notifications until the next `recovered`; icon/popover
  still show degraded state.

### Alerting
- `HealthNotifier` wraps `UNUserNotificationCenter`: requests authorization
  lazily on first `wentDown`; category `UPSTREAM_DOWN` with actions
  "Restart upstream" and "Ignore". Body names `host:port`.
  Recovery posts a plain "Upstream recovered (down N min)" notification.
- Menu-bar icon: new `MenubarIcons.degraded()` — routing silhouette with
  junction LEDs in `NSColor.systemRed` (DESIGN.md: error states use system
  colors), static, no animation.
- Popover: status pill "Upstream down" (`.warn`) + a row "No response since
  HH:MM" with buttons "Restart upstream" / "Ignore". Hidden when healthy.
- If no launcher stages are configured, "Restart upstream" is replaced by
  "Open settings".

### Recovery — `ProxyManager.restartUpstream()`
- Runs `launcherEngine.stopAll` then `startAll` (same events/ProxyActivity as
  enable/disable). The NE tunnel is NOT touched (no SE cycle).
- Failure → existing `launcherFailedNotification` path + log.
- Known limit: a VM that is "running" but hung may need `prlctl restart`;
  out of scope for v1 (would be an optional per-entry restart command).

### Settings UI
- Advanced tab: "Upstream health monitor" toggle, interval (5–120 s) and
  failure threshold (1–10) steppers.

## Out of scope
SE-side failure counters, automatic restart, IPv6/DNS checks, egress checks.

## Testing
- Unit (ShuntCoreTests): tracker transitions (threshold, single emission,
  recovery, reset), settings decode defaults/round-trip, `socks5Reachable`
  against a local loopback fake server (00 / 02 / FF replies, closed port).
- Manual E2E on the installed update: `prlctl suspend macOS` while routing →
  notification ≤ ~45 s → "Restart upstream" → VM back, recovered notification.
  Warn the user first (cuts routed traffic briefly).

## Release
Bump `CFBundleShortVersionString` to 0.4.11 (app + SE plist for consistency),
leave `MIN_REQUIRED_EXTENSION_BUILD` unset → no SE replacement prompt.
Publish via `Scripts/release.sh`; do NOT install locally — the user tests the
in-app "Check for updates" path.
