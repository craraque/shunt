import XCTest
import Darwin
import os
@testable import ShuntCore

/// Loopback tests for the system extension's socket client. Each one pins a
/// way the extension used to be able to hang, bloat or die.
final class POSIXTCPClientTests: XCTestCase {

    private let logger = Logger(subsystem: "com.craraque.shunt.tests", category: "posix")

    // MARK: - Loopback listener helpers

    /// Listening socket on 127.0.0.1 with an ephemeral port.
    private func makeListener(backlog: Int32 = 8) throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, backlog), 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return (fd, UInt16(bigEndian: addr.sin_port))
    }

    private func connectClient(
        to port: UInt16,
        options: POSIXTCPClient.Options = POSIXTCPClient.Options()
    ) -> POSIXTCPClient {
        let client = POSIXTCPClient(logger: logger, options: options)
        let connected = expectation(description: "connected")
        client.connect(host: "127.0.0.1", port: port) { error in
            XCTAssertNil(error)
            connected.fulfill()
        }
        wait(for: [connected], timeout: 5)
        return client
    }

    private func sendAll(_ fd: Int32, _ bytes: [UInt8]) {
        var sent = 0
        while sent < bytes.count {
            let n = bytes.withUnsafeBytes { send(fd, $0.baseAddress! + sent, bytes.count - sent, 0) }
            if n <= 0 { break }
            sent += n
        }
    }

    // MARK: - Tests

    func testRoundTripThroughLoopback() throws {
        let listener = try makeListener()
        defer { close(listener.fd) }
        let client = connectClient(to: listener.port)
        let server = accept(listener.fd, nil, nil)
        defer { close(server) }

        let wrote = expectation(description: "wrote")
        client.write(Data("ping".utf8)) { error in
            XCTAssertNil(error)
            wrote.fulfill()
        }
        wait(for: [wrote], timeout: 5)
        var buf = [UInt8](repeating: 0, count: 4)
        XCTAssertEqual(recv(server, &buf, 4, MSG_WAITALL), 4)
        XCTAssertEqual(buf, Array("ping".utf8))

        sendAll(server, Array("pong".utf8))
        let got = expectation(description: "read")
        client.read(minimum: 4, maximum: 4) { data, error in
            XCTAssertNil(error)
            XCTAssertEqual(data, Data("pong".utf8))
            got.fulfill()
        }
        wait(for: [got], timeout: 5)
        client.close()
    }

    func testConnectToClosedPortFailsWithoutCallingOnClose() throws {
        let listener = try makeListener()
        close(listener.fd)   // nothing listens on that port any more

        let client = POSIXTCPClient(logger: logger)
        client.onClose = { _ in XCTFail("onClose must not fire for a failed connect") }
        let failed = expectation(description: "connect failed")
        client.connect(host: "127.0.0.1", port: listener.port) { error in
            XCTAssertNotNil(error)
            failed.fulfill()
        }
        wait(for: [failed], timeout: 5)
    }

    /// A SYN that is never answered used to park a thread for ~75 s per flow.
    func testConnectTimesOutWhenHandshakeNeverCompletes() throws {
        // 192.0.2.0/24 (TEST-NET-1, RFC 5737) is never routed: the SYN gets
        // no answer, which is what a suspended VM looks like from the host.
        // Offline, the kernel refuses at once instead — also an error, also
        // fast, which is all this test pins.
        var options = POSIXTCPClient.Options()
        options.connectTimeout = 0.5
        let client = POSIXTCPClient(logger: logger, options: options)
        client.onClose = { _ in XCTFail("onClose must not fire for a failed connect") }
        let failed = expectation(description: "connect timed out")
        let started = Date()
        client.connect(host: "192.0.2.1", port: 9) { error in
            XCTAssertNotNil(error)
            failed.fulfill()
        }
        wait(for: [failed], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    /// The 2026-12-10 outage: writing to a peer that already closed.
    func testWriteAfterPeerClosedReportsErrorAndProcessSurvives() throws {
        let previous = signal(SIGPIPE, SIG_DFL)
        defer { signal(SIGPIPE, previous) }

        let listener = try makeListener()
        defer { close(listener.fd) }
        let client = connectClient(to: listener.port)
        let closed = expectation(description: "onClose")
        client.onClose = { _ in closed.fulfill() }

        let server = accept(listener.fd, nil, nil)
        // RST on close so the client's next send hits a dead connection.
        var lin = linger(l_onoff: 1, l_linger: 0)
        setsockopt(server, SOL_SOCKET, SO_LINGER, &lin, socklen_t(MemoryLayout<linger>.size))
        close(server)
        usleep(200_000)

        let failed = expectation(description: "write failed")
        failed.assertForOverFulfill = false
        func writeUntilError(_ remaining: Int) {
            client.write(Data(repeating: 0x41, count: 65536)) { error in
                if error != nil { failed.fulfill() }
                else if remaining > 0 { writeUntilError(remaining - 1) }
            }
        }
        writeUntilError(50)
        wait(for: [failed, closed], timeout: 5)
    }

    /// A peer that stops reading used to pin a thread forever in a retry loop.
    func testWriteToPeerThatNeverReadsFailsAfterStallTimeout() throws {
        let listener = try makeListener()
        defer { close(listener.fd) }
        var options = POSIXTCPClient.Options()
        options.writeStallTimeout = 0.5
        let client = connectClient(to: listener.port, options: options)
        let server = accept(listener.fd, nil, nil)   // accepted, never read
        defer { close(server) }

        let failed = expectation(description: "write stalled")
        let started = Date()
        client.write(Data(repeating: 0x42, count: 32 << 20)) { error in
            XCTAssertNotNil(error)
            failed.fulfill()
        }
        wait(for: [failed], timeout: 10)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    /// With nobody consuming, the client must stop pulling from the socket
    /// instead of buffering the whole transfer in memory.
    func testReadBufferIsBoundedWhenConsumerIsBehind() throws {
        let listener = try makeListener()
        defer { close(listener.fd) }
        var options = POSIXTCPClient.Options()
        options.readHighWaterMark = 64 * 1024
        let client = connectClient(to: listener.port, options: options)
        let server = accept(listener.fd, nil, nil)
        defer { close(server) }
        _ = fcntl(server, F_SETFL, fcntl(server, F_GETFL, 0) | O_NONBLOCK)

        // Push until the kernel refuses: with backpressure the non-blocking
        // sender hits EAGAIN long before 64 MiB went out.
        let chunk = [UInt8](repeating: 0x43, count: 65536)
        var total = 0
        var blocked = false
        let deadline = Date().addingTimeInterval(5)
        while total < 64 << 20, Date() < deadline {
            let n = send(server, chunk, chunk.count, 0)
            if n > 0 {
                total += n
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                usleep(300_000)   // let the client drain whatever it is willing to
                let retry = send(server, chunk, chunk.count, 0)
                if retry > 0 { total += retry } else { blocked = true; break }
            } else {
                break
            }
        }
        XCTAssertTrue(blocked, "sender was never throttled (sent \(total) bytes)")
        XCTAssertLessThan(total, 32 << 20)

        // The consumer catching up releases the backpressure.
        let got = expectation(description: "read resumes")
        client.read(minimum: 1, maximum: 65536) { data, error in
            XCTAssertNil(error)
            XCTAssertFalse(data?.isEmpty ?? true)
            got.fulfill()
        }
        wait(for: [got], timeout: 5)
        client.close()
    }

    /// Bytes that arrived right before the peer's FIN must reach the consumer.
    func testBufferedTailIsDeliveredBeforeEOFClose() throws {
        let listener = try makeListener()
        defer { close(listener.fd) }
        let client = connectClient(to: listener.port)
        let closed = expectation(description: "onClose")
        client.onClose = { _ in closed.fulfill() }

        let server = accept(listener.fd, nil, nil)
        sendAll(server, Array("tail".utf8))
        close(server)
        usleep(200_000)   // data and FIN are both in before the first read

        let got = expectation(description: "tail delivered")
        client.read(minimum: 1, maximum: 65536) { data, error in
            XCTAssertNil(error)
            XCTAssertEqual(data, Data("tail".utf8))
            got.fulfill()
        }
        wait(for: [got], timeout: 5)

        let eof = expectation(description: "next read reports the close")
        client.read(minimum: 1, maximum: 65536) { data, error in
            XCTAssertNil(data)
            XCTAssertNotNil(error)
            eof.fulfill()
        }
        wait(for: [eof, closed], timeout: 5)
    }

    func testReadAndWriteAfterCloseFailImmediately() throws {
        let listener = try makeListener()
        defer { close(listener.fd) }
        let client = connectClient(to: listener.port)
        client.close()

        let readFailed = expectation(description: "read")
        client.read(minimum: 1, maximum: 1) { _, error in
            XCTAssertNotNil(error)
            readFailed.fulfill()
        }
        let writeFailed = expectation(description: "write")
        client.write(Data([0x01])) { error in
            XCTAssertNotNil(error)
            writeFailed.fulfill()
        }
        wait(for: [readFailed, writeFailed], timeout: 5)
    }

    /// Opt-in smoke test against a real SOCKS5 upstream:
    ///   SHUNT_LIVE_UPSTREAM=10.211.55.6:1080 SHUNT_LIVE_BIND_IF=bridge100 swift test --filter testLiveUpstreamGreeting
    func testLiveUpstreamGreeting() throws {
        let env = ProcessInfo.processInfo.environment
        guard let target = env["SHUNT_LIVE_UPSTREAM"] else {
            throw XCTSkip("set SHUNT_LIVE_UPSTREAM=host:port to run")
        }
        let parts = target.split(separator: ":")
        let host = String(parts[0])
        let port = try XCTUnwrap(UInt16(parts.count > 1 ? String(parts[1]) : ""))

        let client = POSIXTCPClient(logger: logger)
        let connected = expectation(description: "connected")
        client.connect(host: host, port: port, bindInterface: env["SHUNT_LIVE_BIND_IF"]) { error in
            XCTAssertNil(error)
            connected.fulfill()
        }
        wait(for: [connected], timeout: 15)

        let replied = expectation(description: "greeting reply")
        client.write(Data([0x05, 0x01, 0x00])) { error in
            XCTAssertNil(error)
            client.read(minimum: 2, maximum: 2) { data, error in
                XCTAssertNil(error)
                XCTAssertEqual(data?.first, 0x05)
                replied.fulfill()
            }
        }
        wait(for: [replied], timeout: 15)
        client.close()
    }
}
