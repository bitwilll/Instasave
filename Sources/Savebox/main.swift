import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(delegate.automation.keepsWindowOffscreen ? .accessory : .regular)
    withExtendedLifetime(delegate) {
        app.run()
    }
}
