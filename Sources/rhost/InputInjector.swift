import Foundation
import CoreGraphics
import ApplicationServices
import Shared

/// Replays client input on this Mac. Needs Accessibility permission, otherwise events are silently dropped.
final class InputInjector {
    private let src = CGEventSource(stateID: .hidSystemState)
    private var buttonsDown = Set<UInt8>()
    private var keysDown = Set<UInt16>()
    var displayBounds: (Int) -> CGRect? = { _ in nil }

    static func checkTrusted(prompt: Bool) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    func handle(_ e: InputEvent) {
        switch e.kind {
        case .mouseMove: mouse(e, type: dragType() ?? .mouseMoved, button: .left)
        case .mouseButton:
            let (t, b) = buttonTypes(e.button, down: e.down)
            if e.down { buttonsDown.insert(e.button) } else { buttonsDown.remove(e.button) }
            mouse(e, type: t, button: b)
        case .scroll:
            if let ev = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2,
                                wheel1: Int32(e.scrollY.rounded()), wheel2: Int32(e.scrollX.rounded()), wheel3: 0) {
                ev.flags = CGEventFlags(rawValue: e.modifierFlags)
                ev.post(tap: .cghidEventTap)
            }
        case .key:
            if e.down { keysDown.insert(e.keyCode) } else { keysDown.remove(e.keyCode) }
            if let ev = CGEvent(keyboardEventSource: src, virtualKey: e.keyCode, keyDown: e.down) {
                ev.flags = CGEventFlags(rawValue: e.modifierFlags)
                ev.post(tap: .cghidEventTap)
            }
        case .flags:
            if let ev = CGEvent(keyboardEventSource: src, virtualKey: e.keyCode, keyDown: true) {
                ev.type = .flagsChanged
                ev.flags = CGEventFlags(rawValue: e.modifierFlags)
                ev.post(tap: .cghidEventTap)
            }
        case .releaseAll: releaseAll()
        }
    }

    /// Lift every held key/button, e.g. when the client disconnects or leaves capture mode.
    func releaseAll() {
        for k in keysDown { CGEvent(keyboardEventSource: src, virtualKey: k, keyDown: false)?.post(tap: .cghidEventTap) }
        keysDown.removeAll()
        let pos = CGEvent(source: nil)?.location ?? .zero
        for b in buttonsDown {
            let (t, mb) = buttonTypes(b, down: false)
            CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: pos, mouseButton: mb)?.post(tap: .cghidEventTap)
        }
        buttonsDown.removeAll()
        // Clear modifiers.
        if let ev = CGEvent(keyboardEventSource: src, virtualKey: 0x38, keyDown: false) {
            ev.type = .flagsChanged; ev.flags = []; ev.post(tap: .cghidEventTap)
        }
    }

    private func dragType() -> CGEventType? {
        if buttonsDown.contains(0) { return .leftMouseDragged }
        if buttonsDown.contains(1) { return .rightMouseDragged }
        if !buttonsDown.isEmpty { return .otherMouseDragged }
        return nil
    }

    private func buttonTypes(_ b: UInt8, down: Bool) -> (CGEventType, CGMouseButton) {
        switch b {
        case 0: return (down ? .leftMouseDown : .leftMouseUp, .left)
        case 1: return (down ? .rightMouseDown : .rightMouseUp, .right)
        default: return (down ? .otherMouseDown : .otherMouseUp, .center)
        }
    }

    private func mouse(_ e: InputEvent, type: CGEventType, button: CGMouseButton) {
        guard let b = displayBounds(Int(e.display)) else { return }
        let x = b.minX + CGFloat(min(max(e.x, 0), 0.9999)) * b.width
        let y = b.minY + CGFloat(min(max(e.y, 0), 0.9999)) * b.height
        guard let ev = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: CGPoint(x: x, y: y),
                               mouseButton: button) else { return }
        ev.flags = CGEventFlags(rawValue: e.modifierFlags)
        if e.kind == .mouseButton { ev.setIntegerValueField(.mouseEventClickState, value: Int64(e.clickCount)) }
        ev.post(tap: .cghidEventTap)
    }
}
