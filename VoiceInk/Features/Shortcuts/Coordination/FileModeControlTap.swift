import AppKit
import Carbon.HIToolbox

/// A standalone tap of Left or Right Control toggles File Mode while recording.
enum FileModeControlTap {
    static let leftControlKeyCode = UInt16(kVK_Control)
    static let rightControlKeyCode = UInt16(kVK_RightControl)

    /// Taps for each Control side that no VoiceInk shortcut uses on its own.
    static func shortcuts(excludingSidesBoundBy boundShortcuts: [Shortcut]) -> [ShortcutAction: Shortcut] {
        [leftControlKeyCode, rightControlKeyCode].reduce(into: [:]) { result, keyCode in
            guard !isBound(keyCode, by: boundShortcuts) else { return }
            result[.recorderPanelFileMode(keyCode)] = .modifierOnly(keyCode: keyCode, modifierFlags: [.control])
        }
    }

    /// A Control side is bound by a modifier-only shortcut on that side, or on either Control.
    static func isBound(_ keyCode: UInt16, by shortcuts: [Shortcut]) -> Bool {
        shortcuts.contains { shortcut in
            guard shortcut.isModifierOnly else { return false }
            return shortcut.keyCode == keyCode
                || (shortcut.keyCode == UInt16.max && shortcut.modifierFlags == [.control])
        }
    }

    static func oppositeKeyCode(of keyCode: UInt16) -> UInt16? {
        switch keyCode {
        case leftControlKeyCode: return rightControlKeyCode
        case rightControlKeyCode: return leftControlKeyCode
        default: return nil
        }
    }

    /// Whether this Control press starts a standalone tap. Only the modifiers of a recording
    /// shortcut that is still physically held are discounted; anything else is a chord.
    static func isStandalonePress(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        heldRecordingShortcut: Shortcut?
    ) -> Bool {
        guard let opposite = oppositeKeyCode(of: keyCode),
            Shortcut.modifierKeyIsDown(keyCode, flags: modifierFlags)
        else { return false }

        // The other Control may be held for recording, alone or in a combination such as Control-Space.
        let oppositeIsHeldForRecording = heldRecordingShortcut?.modifierFlags.contains(.control) ?? false
        if !oppositeIsHeldForRecording,
            Shortcut.modifierKeyIsDown(opposite, flags: modifierFlags, requiringDeviceBit: true)
        {
            return false
        }

        let heldModifiers = (heldRecordingShortcut?.modifierFlags ?? []).subtracting(.control)
        return Shortcut.normalizedModifierFlags(modifierFlags, forKeyCode: keyCode).subtracting(heldModifiers) == [.control]
    }
}

extension ShortcutAction {
    var isRecorderPanelFileModeTap: Bool {
        if case .recorderPanelFileMode = self { return true }
        return false
    }
}
