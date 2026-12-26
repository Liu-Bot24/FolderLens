import AppKit

if CommandLine.arguments.dropFirst().first == "--decode-raw-original" {
    exit(OriginalWorker.serve())
}

if CommandLine.arguments.dropFirst().first == "--measure-raw" {
    try measureRaw(CommandLine.arguments)
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) {
        app.run()
    }
}
