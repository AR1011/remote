import AppKit
import Shared
import RemoteUI

// Remote, one executable with three modes:
//   - a command-line tool (--host-service …, --pair-cli …; ToolModes.swift), which exits before anything below;
//   - the UI: launcher, menu bar item, settings (RemoteUI), when started with no -- flags (Finder, Dock, login);
//   - a client session (Session/ClientSession.swift for the flags), spawned by the UI as a child process.
// Hosting is not in this process: it runs in the nested helper, Remote Host.app (Sources/rhost), started by launchd.
// Top-level state stays here, in its original order: globals in main.swift are initialised eagerly and in order,
// and globals elsewhere lazily.

ToolMode.runIfRequested()
let copts = parseClientArgs()
let netQueue = DispatchQueue(label: "net", qos: .userInteractive)

var clientSignals: [DispatchSourceSignal] = []
let app = NSApplication.shared
let client = Client()
/// Opened from Finder/Dock with no flags: show the launcher window instead of connecting straight away.
let launcherMode = !CommandLine.arguments.dropFirst().contains { $0.hasPrefix("--") }
let launcher = launcherMode ? Launcher() : nil
if let launcher {
    app.delegate = launcher
    app.setActivationPolicy(.regular)
    let main = NSMenu(), item = NSMenuItem(), m = NSMenu()
    main.addItem(item)
    m.addItem(NSMenuItem(title: "Quit Remote", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    item.submenu = m
    // Edit menu so Cmd+C/V/X/A work in the address field.
    let editItem = NSMenuItem(), edit = NSMenu(title: "Edit")
    for (t, sel, k) in [("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
                        ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")] {
        edit.addItem(NSMenuItem(title: t, action: sel, keyEquivalent: k))
    }
    editItem.submenu = edit
    main.addItem(editItem)
    app.mainMenu = main
} else {
    app.delegate = client
    app.setActivationPolicy(copts.headless ? .accessory : .regular)
    if !copts.headless { installMenu() }
}
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler { if launcherMode { NSApp.terminate(nil) } else { client.quit() } }   // terminate: menu bar item goes cleanly
    s.resume()
    clientSignals.append(s)
}
app.run()
