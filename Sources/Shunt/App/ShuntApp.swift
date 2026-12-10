import SwiftUI
import AppKit

@main
struct ShuntApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // The app lives as a menu-bar utility (LSUIElement=true). We do not
        // use SwiftUI's Settings scene because it does not cooperate with
        // LSUIElement — SettingsWindowController manages the window directly.
        // An App still needs one scene, and this one also answers ⌘, from
        // any context. If macOS ever opens it (it did after the 0.4.12
        // update relaunch: an empty grey "Shunt Settings" window), it closes
        // itself and brings up the real Settings window instead.
        Settings { SettingsSceneRedirect() }
    }
}

/// Content of the placeholder Settings scene: never meant to be seen.
/// As soon as it lands in a window, that window is closed and the real
/// Settings window is shown.
private struct SettingsSceneRedirect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { RedirectView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class RedirectView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let placeholder = window else { return }
            // Hide at once so it never flashes; close on the next turn of
            // the run loop, once SwiftUI has finished presenting it.
            placeholder.alphaValue = 0
            DispatchQueue.main.async {
                placeholder.close()
                SettingsWindowController.shared.show()
            }
        }
    }
}
