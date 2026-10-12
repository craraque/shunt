import XCTest
import Darwin
@testable import ShuntCore

final class UpstreamHealthTrackerTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testStartsHealthy() {
        let tracker = UpstreamHealthTracker(failureThreshold: 3)
        XCTAssertEqual(tracker.state, .healthy)
        XCTAssertFalse(tracker.isDown)
    }

    func testFailuresBelowThresholdAreSuspectWithoutEvent() {
        var tracker = UpstreamHealthTracker(failureThreshold: 3)
        XCTAssertNil(tracker.record(ok: false, at: t0))
        XCTAssertEqual(tracker.state, .suspect(failures: 1, since: t0))
        XCTAssertNil(tracker.record(ok: false, at: t0.addingTimeInterval(15)))
        XCTAssertEqual(tracker.state, .suspect(failures: 2, since: t0))
        XCTAssertFalse(tracker.isDown)
    }

    func testReachingThresholdEmitsWentDownOnceWithFirstFailureTime() {
        var tracker = UpstreamHealthTracker(failureThreshold: 3)
        _ = tracker.record(ok: false, at: t0)
        _ = tracker.record(ok: false, at: t0.addingTimeInterval(15))
        let event = tracker.record(ok: false, at: t0.addingTimeInterval(30))
        XCTAssertEqual(event, .wentDown(since: t0))
        XCTAssertTrue(tracker.isDown)
        XCTAssertEqual(tracker.downSince, t0)
        // Further failures stay down without re-emitting.
        XCTAssertNil(tracker.record(ok: false, at: t0.addingTimeInterval(45)))
        XCTAssertNil(tracker.record(ok: false, at: t0.addingTimeInterval(60)))
        XCTAssertTrue(tracker.isDown)
    }

    func testSuccessWhileSuspectResetsSilently() {
        var tracker = UpstreamHealthTracker(failureThreshold: 3)
        _ = tracker.record(ok: false, at: t0)
        _ = tracker.record(ok: false, at: t0.addingTimeInterval(15))
        XCTAssertNil(tracker.record(ok: true, at: t0.addingTimeInterval(30)))
        XCTAssertEqual(tracker.state, .healthy)
        // Counter restarts from zero.
        XCTAssertNil(tracker.record(ok: false, at: t0.addingTimeInterval(45)))
        XCTAssertEqual(tracker.state, .suspect(failures: 1, since: t0.addingTimeInterval(45)))
    }

    func testSuccessWhileDownEmitsRecoveredWithDowntime() {
        var tracker = UpstreamHealthTracker(failureThreshold: 2)
        _ = tracker.record(ok: false, at: t0)
        _ = tracker.record(ok: false, at: t0.addingTimeInterval(15))
        let event = tracker.record(ok: true, at: t0.addingTimeInterval(615))
        XCTAssertEqual(event, .recovered(downtime: 615))
        XCTAssertEqual(tracker.state, .healthy)
        XCTAssertNil(tracker.record(ok: true, at: t0.addingTimeInterval(630)))
    }

    func testThresholdOneGoesDownImmediately() {
        var tracker = UpstreamHealthTracker(failureThreshold: 1)
        XCTAssertEqual(tracker.record(ok: false, at: t0), .wentDown(since: t0))
    }

    func testThresholdBelowOneIsClampedToOne() {
        var tracker = UpstreamHealthTracker(failureThreshold: 0)
        XCTAssertEqual(tracker.record(ok: false, at: t0), .wentDown(since: t0))
    }

    func testResetReturnsToHealthyWithoutEvent() {
        var tracker = UpstreamHealthTracker(failureThreshold: 1)
        _ = tracker.record(ok: false, at: t0)
        tracker.reset()
        XCTAssertEqual(tracker.state, .healthy)
        XCTAssertNil(tracker.record(ok: true, at: t0.addingTimeInterval(5)))
    }
}

final class HealthMonitorSettingsTests: XCTestCase {

    func testDefaults() {
        let s = HealthMonitorSettings()
        XCTAssertTrue(s.enabled)
        XCTAssertEqual(s.intervalSeconds, 15)
        XCTAssertEqual(s.failureThreshold, 3)
        XCTAssertEqual(ShuntSettings().healthMonitor, s)
    }

    func testLegacySettingsWithoutKeyDecodeToDefaults() throws {
        let json = #"{"schemaVersion":2,"managedApps":[],"rules":[],"upstream":{"host":"10.0.0.1","port":1080}}"#
        let decoded = try JSONDecoder().decode(ShuntSettings.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.healthMonitor, HealthMonitorSettings())
    }

    func testPartialKeyFillsMissingFieldsWithDefaults() throws {
        let json = #"{"enabled":false}"#
        let decoded = try JSONDecoder().decode(HealthMonitorSettings.self, from: Data(json.utf8))
        XCTAssertFalse(decoded.enabled)
        XCTAssertEqual(decoded.intervalSeconds, 15)
        XCTAssertEqual(decoded.failureThreshold, 3)
    }

    func testRoundTrip() throws {
        var settings = ShuntSettings()
        settings.healthMonitor = HealthMonitorSettings(enabled: false, intervalSeconds: 30, failureThreshold: 5)
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(ShuntSettings.self, from: data)
        XCTAssertEqual(decoded.healthMonitor, settings.healthMonitor)
    }
}

final class Socks5ReachableProbeTests: XCTestCase {

    /// Minimal one-shot loopback server: accepts one client, reads the
    /// greeting, replies with `reply` (or closes when nil). Returns the port.
    private func startFakeServer(reply: [UInt8]?) throws -> (port: UInt16, close: () -> Void) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) }
        }
        XCTAssertEqual(bound, 0)
        listen(fd, 1)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        let port = UInt16(bigEndian: addr.sin_port)
        DispatchQueue.global().async {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            var buf = [UInt8](repeating: 0, count: 16)
            _ = read(client, &buf, buf.count)
            if let reply { _ = write(client, reply, reply.count) }
            usleep(200_000)
            close(client)
        }
        return (port, { close(fd) })
    }

    func testNoAuthReplyIsReachable() async throws {
        let server = try startFakeServer(reply: [0x05, 0x00])
        defer { server.close() }
        let result = await LauncherProbes.socks5Reachable(host: "127.0.0.1", port: server.port, timeout: 2)
        XCTAssertTrue(result.ok, result.detail)
    }

    func testUserPassReplyIsReachable() async throws {
        let server = try startFakeServer(reply: [0x05, 0x02])
        defer { server.close() }
        let result = await LauncherProbes.socks5Reachable(host: "127.0.0.1", port: server.port, timeout: 2)
        XCTAssertTrue(result.ok, result.detail)
    }

    func testNoAcceptableMethodIsUnreachable() async throws {
        let server = try startFakeServer(reply: [0x05, 0xFF])
        defer { server.close() }
        let result = await LauncherProbes.socks5Reachable(host: "127.0.0.1", port: server.port, timeout: 2)
        XCTAssertFalse(result.ok)
    }

    func testServerClosingWithoutReplyIsUnreachable() async throws {
        let server = try startFakeServer(reply: nil)
        defer { server.close() }
        let result = await LauncherProbes.socks5Reachable(host: "127.0.0.1", port: server.port, timeout: 2)
        XCTAssertFalse(result.ok)
    }

    func testClosedPortIsUnreachable() async throws {
        let server = try startFakeServer(reply: nil)
        let port = server.port
        server.close()
        let result = await LauncherProbes.socks5Reachable(host: "127.0.0.1", port: port, timeout: 1)
        XCTAssertFalse(result.ok)
    }
}
