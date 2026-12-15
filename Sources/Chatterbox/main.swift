import AppKit
import OSLog

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["install-hooks"] {
    do { exit(try HookInstaller.runScript()) }
    catch {
        FileHandle.standardError.write(Data("Chatterbox: could not run the hook installer.\n".utf8))
        exit(1)
    }
}
if arguments.count == 2, let provider = Provider(rawValue: arguments[1]) {
    if arguments[0] == "install-hook" {
        do {
            try HookInstaller.install(provider)
            print("Chatterbox hooks installed for \(provider.title).")
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("Chatterbox: \(provider.title): \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
    if arguments[0] == "hook" {
        do { try HookRecord.receive(provider) }
        catch { Logger(subsystem: "local.chatterbox.app", category: "hook").error("Could not store hook metadata") }
        exit(0)
    }
    if arguments[0] == "hook-config" {
        do {
            try FileHandle.standardOutput.write(contentsOf: HookRecord.configuration(provider))
            try FileHandle.standardOutput.write(contentsOf: Data([10]))
            exit(0)
        } catch { exit(1) }
    }
}
if arguments == ["scan"] {
    for chat in Discovery.scanOnce().sorted(by: { $0.id < $1.id }) {
        print([chat.provider.rawValue, chat.primary.host.rawValue, chat.activity.rawValue,
               chat.primary.destination.action].joined(separator: "\t"))
    }
    exit(0)
}
if arguments == ["--help"] {
    print("Chatterbox [--demo | scan | install-hooks | hook-config claude|codex]")
    exit(0)
}
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = ChatterboxController(demo: arguments.contains("--demo"))
    app.delegate = controller
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(controller) { app.run() }
}
