import XCTest
import Darwin
@testable import ShuntCore

final class SignalSafetyTests: XCTestCase {

    /// Regression for the 2026-12-10 outage: the system extension died with
    /// SIGPIPE after sending on an upstream socket whose peer had closed.
    /// Without the per-socket guard this test kills the test runner itself.
    func testSendToClosedPeerReturnsEPIPEInsteadOfKillingTheProcess() {
        // Make sure the process-wide default (terminate) is in force, so the
        // test proves the per-socket option alone is enough.
        let previous = signal(SIGPIPE, SIG_DFL)
        defer { signal(SIGPIPE, previous) }

        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]) }

        XCTAssertTrue(SignalSafety.disableSIGPIPE(onSocket: fds[0]))
        close(fds[1])   // peer goes away

        let byte: [UInt8] = [0x05]
        let n = send(fds[0], byte, 1, 0)
        let err = errno

        XCTAssertEqual(n, -1)
        XCTAssertEqual(err, EPIPE)
    }

    func testIgnoreSIGPIPESetsProcessWideDisposition() {
        let previous = signal(SIGPIPE, SIG_DFL)
        defer { signal(SIGPIPE, previous) }

        SignalSafety.ignoreSIGPIPE()

        // signal() returns the disposition it replaced.
        let installed = signal(SIGPIPE, SIG_IGN)
        XCTAssertEqual(
            unsafeBitCast(installed, to: Int.self),
            unsafeBitCast(SIG_IGN, to: Int.self)
        )
    }
}
