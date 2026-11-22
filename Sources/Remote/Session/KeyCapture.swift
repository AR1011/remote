import AppKit
import CoreGraphics
import ApplicationServices
import Shared

/// Global keyboard capture via CGEventTap: grabs every key (Cmd+Tab, Ctrl+arrows, ...) before macOS acts on it,
/// forwards it to the remote, and swallows it locally. Needs Accessibility permission for this app.
///
/// Safety:
///  - Quit hotkey Ctrl+Opt+Shift+Q (as in Moonlight) and escape hotkey Ctrl+Opt+Cmd+Esc (toggles capture off/on)
///    are checked first; neither is ever forwarded.
///  - Keys are only swallowed while capture is on AND this app is frontmost AND connected.
///  - If the tap is disabled by timeout the system already lets keys through; we re-enable it.
final class KeyCapture {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    var active = false {
        didSet { if oldValue != active { onActiveChanged?(active) } }
    }
    var isConnected: () -> Bool = { false }
    var send: ((InputEvent) -> Void)?
    var onActiveChanged: ((Bool) -> Void)?
    var onHotkey: (() -> Void)?
    var onQuit: (() -> Void)?

    static let escapeKeyCode: Int64 = 53     // Esc
    static let escapeMods: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
    static let quitKeyCode: Int64 = 12       // Q
    static let quitMods: CGEventFlags = [.maskControl, .maskAlternate, .maskShift]

    func install() -> Bool {
        // Ask macOS to show the Accessibility prompt / add Remote to the list if it isn't trusted yet.
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) {
            log("Remote is not trusted for Accessibility yet; approve it in System Settings, then restart the client")
        }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: { _, type, ev, refcon in
            let me = Unmanaged<KeyCapture>.fromOpaque(refcon!).takeUnretainedValue()
            return me.handle(type: type, ev: ev)
        }, userInfo: me) else {
            log("event tap failed: grant Accessibility to Remote (System Settings > Privacy & Security > Accessibility)")
            return false
        }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        log("key capture installed; quit with Ctrl+Opt+Shift+Q, toggle capture with Ctrl+Opt+Cmd+Esc")
        return true
    }

    func uninstall() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil; source = nil; active = false
    }

    private func handle(type: CGEventType, ev: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(ev)
        }
        let code = ev.getIntegerValueField(.keyboardEventKeycode)
        let mods = ev.flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift])
        // 1. Quit and escape hotkeys, always first. Quit only while the session is frontmost, so the combo still
        //    works in other apps when you've switched away.
        if type == .keyDown && code == Self.quitKeyCode && mods == Self.quitMods && NSApp.isActive {
            DispatchQueue.main.async { self.onQuit?() }
            return nil
        }
        if code == 1 && mods == Self.quitMods && NSApp.isActive {   // Ctrl+Opt+Shift+S: stats overlay
            if type == .keyDown { DispatchQueue.main.async { NotificationCenter.default.post(name: .toggleStats, object: nil) } }
            return nil
        }
        if type == .keyDown && code == Self.escapeKeyCode && mods == Self.escapeMods {
            DispatchQueue.main.async { self.onHotkey?() }
            return nil
        }
        if type == .keyUp && code == Self.escapeKeyCode && ev.flags.contains(Self.escapeMods) { return nil }
        // Diagnostic: did the tap see Ctrl+arrow (Spaces switching) before the Dock acted on it?
        if type == .keyDown && (123...126).contains(code) && ev.flags.contains(.maskControl) {
            log("tap saw Ctrl+arrow code=\(code) active=\(active) frontmost=\(NSApp.isActive)")
        }
        // 2. Only swallow while capturing, frontmost and connected.
        guard active, NSApp.isActive, isConnected() else { return Unmanaged.passUnretained(ev) }
        var e = InputEvent(kind: type == .flagsChanged ? .flags : .key)
        e.keyCode = UInt16(code)
        e.down = type == .keyDown
        e.modifierFlags = ev.flags.rawValue
        send?(e)
        return nil
    }
}
