import Foundation
import NetworkExtension
import ShuntCore

// A write to an upstream socket whose peer already closed must fail with
// EPIPE, not kill the whole extension (outage of 2026-12-10).
SignalSafety.ignoreSIGPIPE()

NEProvider.startSystemExtensionMode()
dispatchMain()
