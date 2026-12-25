import AppKit

MainActor.assumeIsolated {
    // Before AppKit looks at the defaults
    _ = AppSettings.shared
    // The first one made is the shared one
    _ = DocumentController()
    let delegate = AppDelegate()
    NSApplication.shared.delegate = delegate
    // The delegate is not retained by the application
    withExtendedLifetime(delegate) { NSApplication.shared.run() }
}
