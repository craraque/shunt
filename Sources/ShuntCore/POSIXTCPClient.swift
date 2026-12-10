import Foundation
import Darwin
import os

/// Minimal async TCP client using POSIX sockets + DispatchSource.
/// Used by the SOCKS5 bridge because NEProvider.createTCPConnection and Network.NWConnection
/// both end up with their connections interface-scoped to the primary host NIC (e.g. en9/WiFi),
/// which can't reach a Parallels shared-network VM (10.211.55.x lives on bridge100).
/// POSIX connect() uses the host's routing table directly — no scoping.
///
/// Resilience contract (v0.4.12) — nothing here may block a thread or grow
/// without bound, because this runs inside the system extension:
///   • connect is non-blocking with a deadline;
///   • writes are event-driven and fail if the peer accepts nothing for
///     `writeStallTimeout`;
///   • the read buffer is bounded — the socket is not read while the consumer
///     is behind (TCP backpressure reaches the peer);
///   • TCP keepalive detects a peer that vanished without closing;
///   • a peer that closed never raises SIGPIPE;
///   • the descriptor is closed only after its dispatch sources are cancelled.
public final class POSIXTCPClient {

    public struct Options {
        /// Deadline for the TCP handshake.
        public var connectTimeout: TimeInterval = 10
        /// Longest a pending write may go without the peer accepting a byte.
        public var writeStallTimeout: TimeInterval = 60
        /// Stop reading from the socket once this many bytes are buffered.
        public var readHighWaterMark: Int = 1 << 20
        /// Idle seconds before keepalive probes start (0 disables keepalive).
        public var keepAliveIdle: Int32 = 60

        public init() {}
    }

    private let options: Options
    private let logger: Logger
    private let queue = DispatchQueue(label: "com.craraque.shunt.proxy.posix")

    private var fd: Int32 = -1
    /// Tracks live dispatch sources; the fd is closed when the last one has
    /// run its cancel handler.
    private var sourceGroup: DispatchGroup?
    private var readSource: DispatchSourceRead?
    private var readResumed = false
    private var writeSource: DispatchSourceWrite?
    private var writeResumed = false

    private var readBuffer = Data()
    private var pendingReads: [(min: Int, max: Int, completion: (Data?, Error?) -> Void)] = []
    /// Peer closed (or the read failed). Buffered bytes are still delivered;
    /// the connection closes when a read can no longer be satisfied.
    private var readEnded = false
    private var readEndError: Error?

    private var pendingWrites: [(data: Data, offset: Int, completion: (Error?) -> Void)] = []
    private var writeStallToken = 0
    private var writeStallArmed = false

    private var connectCompletion: ((Error?) -> Void)?
    private var didClose = false

    /// Called once, on the client's queue, when the connection closes.
    public var onClose: ((Error?) -> Void)?

    public init(logger: Logger, options: Options = Options()) {
        self.logger = logger
        self.options = options
    }

    deinit {
        // No other reference exists, so touching state off-queue is safe.
        // Normal teardown goes through close(); this only covers a client
        // dropped without it (a suspended dispatch source must be resumed
        // before release, and the fd must not leak).
        if !didClose { teardownSources() }
    }

    // MARK: - Connect

    public func connect(host: String, port: UInt16, bindInterface: String? = nil, completion: @escaping (Error?) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.doConnect(host: host, port: port, bindInterface: bindInterface, completion: completion)
        }
    }

    private func doConnect(host: String, port: UInt16, bindInterface: String?, completion: @escaping (Error?) -> Void) {
        guard !didClose else {
            completion(Self.errorFor("socket closed"))
            return
        }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var result: UnsafeMutablePointer<addrinfo>?
        let rv = getaddrinfo(host, String(port), &hints, &result)
        guard rv == 0, let info = result else {
            let msg = String(cString: gai_strerror(rv))
            logger.error("getaddrinfo(\(host, privacy: .public)) failed: \(msg, privacy: .public)")
            completion(Self.errorFor("getaddrinfo: \(msg)"))
            return
        }
        defer { freeaddrinfo(info) }

        fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
        guard fd >= 0 else {
            completion(Self.errorFor("socket() errno=\(errno)"))
            return
        }
        if !SignalSafety.disableSIGPIPE(onSocket: fd) {
            logger.error("setsockopt SO_NOSIGPIPE failed errno=\(errno)")
        }
        configureKeepAlive()

        // Bypass NECP scoping — NE providers' outbound sockets are scoped to the primary NIC
        // by default, which blocks reaching Parallels bridge100 (10.211.55.x). Per Quinn
        // thread 736083, IP_BOUND_IF on the raw socket overrides the NECP scoping.
        if let ifName = bindInterface {
            let idx = if_nametoindex(ifName)
            if idx == 0 {
                logger.error("if_nametoindex(\(ifName, privacy: .public)) returned 0 — interface not found")
            } else {
                var value = UInt32(idx)
                let opt: Int32 = info.pointee.ai_family == AF_INET6 ? IPV6_BOUND_IF : IP_BOUND_IF
                let level: Int32 = info.pointee.ai_family == AF_INET6 ? IPPROTO_IPV6 : IPPROTO_IP
                let rc = setsockopt(fd, level, opt, &value, socklen_t(MemoryLayout<UInt32>.size))
                if rc != 0 {
                    logger.error("setsockopt BOUND_IF \(ifName, privacy: .public) failed errno=\(errno)")
                } else {
                    logger.info("bound socket to \(ifName, privacy: .public) (ifindex=\(idx, privacy: .public))")
                }
            }
        }

        // Non-blocking from the start: connect() must never park a thread.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        installSources()

        let cr = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
        let connectErrno = errno
        if cr == 0 {
            finishConnect(host: host, port: port, completion: completion)
            return
        }
        guard connectErrno == EINPROGRESS else {
            logger.error("connect(\(host, privacy: .public):\(port, privacy: .public)) failed errno=\(connectErrno)")
            completion(Self.errorFor("connect errno=\(connectErrno)"))
            closeInternal(error: nil, notify: false)
            return
        }

        // Handshake in flight: the write source fires when it settles.
        connectCompletion = { [weak self] error in
            guard let self else { return }
            if let error {
                self.logger.error("connect(\(host, privacy: .public):\(port, privacy: .public)) failed: \(error.localizedDescription, privacy: .public)")
                completion(error)
                self.closeInternal(error: nil, notify: false)
            } else {
                self.finishConnect(host: host, port: port, completion: completion)
            }
        }
        setWriteSource(resumed: true)
        queue.asyncAfter(deadline: .now() + options.connectTimeout) { [weak self] in
            guard let self, let pending = self.connectCompletion else { return }
            self.connectCompletion = nil
            pending(Self.errorFor("connect timed out after \(Int(self.options.connectTimeout))s"))
        }
    }

    private func finishConnect(host: String, port: UInt16, completion: (Error?) -> Void) {
        setReadSource(resumed: true)
        logger.info("POSIX TCP connected \(host, privacy: .public):\(port, privacy: .public) fd=\(self.fd, privacy: .public)")
        completion(nil)
    }

    private func configureKeepAlive() {
        guard options.keepAliveIdle > 0 else { return }
        var on: Int32 = 1
        var idle = options.keepAliveIdle
        var interval: Int32 = 10
        var count: Int32 = 6
        let size = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, size)
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, size)
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &interval, size)
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &count, size)
    }

    // MARK: - Dispatch sources

    private func installSources() {
        let group = DispatchGroup()
        sourceGroup = group
        let ownedFD = fd

        let read = DispatchSource.makeReadSource(fileDescriptor: ownedFD, queue: queue)
        group.enter()
        read.setCancelHandler { group.leave() }
        read.setEventHandler { [weak self] in self?.handleReadable() }
        readSource = read

        let write = DispatchSource.makeWriteSource(fileDescriptor: ownedFD, queue: queue)
        group.enter()
        write.setCancelHandler { group.leave() }
        write.setEventHandler { [weak self] in self?.handleWritable() }
        writeSource = write

        // Closing the fd while a source still monitors it is undefined
        // behaviour (and risks the number being reused by another
        // connection), so close only after both cancel handlers ran.
        group.notify(queue: queue) { Darwin.close(ownedFD) }
    }

    private func setReadSource(resumed: Bool) {
        guard let readSource, resumed != readResumed else { return }
        readResumed = resumed
        if resumed { readSource.resume() } else { readSource.suspend() }
    }

    private func setWriteSource(resumed: Bool) {
        guard let writeSource, resumed != writeResumed else { return }
        writeResumed = resumed
        if resumed { writeSource.resume() } else { writeSource.suspend() }
    }

    /// Cancels both sources. A suspended source never delivers its cancel
    /// handler (and crashes if released), so each is resumed after cancel.
    private func teardownSources() {
        if let readSource {
            readSource.cancel()
            if !readResumed { readSource.resume() }
        }
        if let writeSource {
            writeSource.cancel()
            if !writeResumed { writeSource.resume() }
        }
        readSource = nil
        writeSource = nil
        if sourceGroup == nil, fd >= 0 {
            Darwin.close(fd)   // sources were never installed
        }
        sourceGroup = nil
        fd = -1
    }

    // MARK: - Read

    private func handleReadable() {
        guard fd >= 0, !didClose else { return }
        var buf = [UInt8](repeating: 0, count: 16384)
        let n = Darwin.read(fd, &buf, buf.count)
        if n > 0 {
            readBuffer.append(contentsOf: buf[0..<n])
        } else if n == 0 {
            endReading(error: nil)
        } else {
            let readErrno = errno
            if readErrno == EAGAIN || readErrno == EWOULDBLOCK || readErrno == EINTR { return }
            endReading(error: Self.errorFor("read errno=\(readErrno)"))
        }
        drainPendingReads()
    }

    private func endReading(error: Error?) {
        readEnded = true
        readEndError = error
        // An EOF'd descriptor is permanently readable; stop the source.
        setReadSource(resumed: false)
    }

    public func read(minimum: Int, maximum: Int, completion: @escaping (Data?, Error?) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            guard !self.didClose else {
                completion(nil, Self.errorFor("connection closed"))
                return
            }
            self.pendingReads.append((minimum, maximum, completion))
            self.drainPendingReads()
        }
    }

    private func drainPendingReads() {
        while let req = pendingReads.first, readBuffer.count >= req.min {
            let take = min(readBuffer.count, req.max)
            let chunk = readBuffer.prefix(take)
            readBuffer.removeFirst(take)
            pendingReads.removeFirst()
            req.completion(Data(chunk), nil)
        }
        guard !didClose else { return }
        if readEnded {
            // Everything deliverable was delivered. A read still waiting can
            // never be satisfied: that is the moment to close.
            if !pendingReads.isEmpty {
                closeInternal(error: readEndError)
            }
            return
        }
        // Backpressure: stop pulling from the socket while the consumer is
        // behind, so the kernel window closes instead of our memory growing.
        setReadSource(resumed: readBuffer.count < options.readHighWaterMark)
    }

    // MARK: - Write

    public func write(_ data: Data, completion: @escaping (Error?) -> Void) {
        queue.async { [weak self] in
            guard let self, self.fd >= 0, !self.didClose else {
                completion(Self.errorFor("socket closed"))
                return
            }
            guard !data.isEmpty else {
                completion(nil)
                return
            }
            self.pendingWrites.append((data, 0, completion))
            if self.pendingWrites.count == 1 {
                self.flushWrites()
            }
        }
    }

    private func handleWritable() {
        if let pending = connectCompletion {
            connectCompletion = nil
            setWriteSource(resumed: false)
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            let rc = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
            if rc != 0 || soError != 0 {
                pending(Self.errorFor("connect errno=\(rc != 0 ? errno : soError)"))
            } else {
                pending(nil)
            }
            return
        }
        flushWrites()
    }

    private func flushWrites() {
        guard fd >= 0, !didClose else { return }
        while !pendingWrites.isEmpty {
            let current = pendingWrites[0]
            let n = current.data.withUnsafeBytes { ptr -> Int in
                Darwin.send(fd, ptr.baseAddress! + current.offset, ptr.count - current.offset, 0)
            }
            if n > 0 {
                if writeStallArmed {
                    // Progress: the armed stall timer is void.
                    writeStallArmed = false
                    writeStallToken &+= 1
                }
                if current.offset + n >= current.data.count {
                    pendingWrites.removeFirst()
                    current.completion(nil)
                    if didClose { return }
                } else {
                    pendingWrites[0].offset = current.offset + n
                }
                continue
            }
            let sendErrno = errno
            if n < 0 && sendErrno == EINTR { continue }
            if n < 0 && (sendErrno == EAGAIN || sendErrno == EWOULDBLOCK) {
                // Kernel buffer full. Wait for writability instead of
                // spinning, and give up if the peer stays stuck.
                setWriteSource(resumed: true)
                armWriteStallTimer()
                return
            }
            closeInternal(error: Self.errorFor(n == 0 ? "send returned 0" : "send errno=\(sendErrno)"))
            return
        }
        setWriteSource(resumed: false)
    }

    private func armWriteStallTimer() {
        // Re-arming on every EAGAIN would let a peer that accepts nothing
        // postpone the deadline forever.
        guard !writeStallArmed else { return }
        writeStallArmed = true
        writeStallToken &+= 1
        let token = writeStallToken
        queue.asyncAfter(deadline: .now() + options.writeStallTimeout) { [weak self] in
            guard let self, !self.didClose, self.writeStallToken == token, !self.pendingWrites.isEmpty else { return }
            self.logger.error("write stalled for \(Int(self.options.writeStallTimeout), privacy: .public)s — closing connection")
            self.closeInternal(error: Self.errorFor("write stalled"))
        }
    }

    // MARK: - Close

    public func close() {
        // Strong capture on purpose: the close must run even if the owner
        // drops its reference right after calling this.
        queue.async { self.closeInternal(error: nil) }
    }

    private func closeInternal(error: Error?, notify: Bool = true) {
        guard !didClose else { return }
        didClose = true
        connectCompletion = nil
        teardownSources()

        let failure = error ?? Self.errorFor("connection closed")
        let reads = pendingReads
        pendingReads.removeAll()
        let writes = pendingWrites
        pendingWrites.removeAll()
        readBuffer.removeAll()
        for req in reads { req.completion(nil, failure) }
        for req in writes { req.completion(failure) }
        if notify { onClose?(error) }
    }

    public static func errorFor(_ message: String) -> Error {
        NSError(domain: "POSIXTCPClient", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
