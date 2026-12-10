import Darwin

/// Guards against SIGPIPE, whose default action terminates the process.
///
/// Writing to a TCP socket whose peer already closed raises SIGPIPE. For the
/// system extension that means one dead upstream connection takes down the
/// whole tunnel ("Plugin failed"). With these guards the write fails with
/// EPIPE instead, and only that one connection is torn down.
public enum SignalSafety {

    /// Process-wide: ignore SIGPIPE. Call once, first thing at startup.
    public static func ignoreSIGPIPE() {
        signal(SIGPIPE, SIG_IGN)
    }

    /// Per-socket: never raise SIGPIPE for writes on `fd`. Belt and braces on
    /// top of `ignoreSIGPIPE()` — it holds even if a library resets the
    /// process-wide disposition.
    @discardableResult
    public static func disableSIGPIPE(onSocket fd: Int32) -> Bool {
        var on: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
    }
}
