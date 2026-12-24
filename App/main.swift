import AppKit

MainActor.assumeIsolated {
    let delegate = AppDelegate()
    NSApplication.shared.delegate = delegate
    // The delegate is not retained by the application
    withExtendedLifetime(delegate) { NSApplication.shared.run() }
}
