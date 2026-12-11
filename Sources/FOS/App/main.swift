import AppKit
import Darwin

// Pure AppKit application entry point (no SwiftUI App lifecycle).
// Dispatches ephemeral out-of-process UI helper modes before initializing daemon services.
MainActor.assumeIsolated {
    if HelperModeRunner.runIfHelperMode(arguments: CommandLine.arguments) {
        Darwin.exit(0)
    }

    signal(SIGPIPE, SIG_IGN)
    let app = NSApplication.shared
    let dependencies = AppDependencies.makeDefault(settings: .shared, useOutOfProcessUI: true)
    let delegate = AppDelegate(dependencies: dependencies)
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
