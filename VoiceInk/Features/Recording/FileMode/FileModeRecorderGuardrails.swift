import Carbon.HIToolbox
import Foundation

/// Recorder panel rules while File Mode is armed.
enum FileModeRecorderGuardrails {
    /// Plain Return, the Finish & Send key of the recorder panel.
    static let returnShortcut = Shortcut.key(keyCode: UInt16(kVK_Return), modifierFlags: [])

    enum ReturnAction: Equatable {
        /// File Mode is armed: Return is consumed and does nothing, so it never submits an empty message.
        case suppressedForFileMode
        case finishAndSend
        case ignored
    }

    /// The panel monitor consumes every shortcut it registers. Return is registered while
    /// recording with Finish & Send on, and always while File Mode is armed.
    static func registersReturn(
        isActivelyRecording: Bool,
        isFileModeArmed: Bool,
        finishAndSendEnabled: Bool
    ) -> Bool {
        isActivelyRecording && (finishAndSendEnabled || isFileModeArmed)
    }

    static func returnAction(isFileModeArmed: Bool, finishAndSendEnabled: Bool) -> ReturnAction {
        if isFileModeArmed { return .suppressedForFileMode }
        return finishAndSendEnabled ? .finishAndSend : .ignored
    }
}

/// An explicit mode choice in the recorder, from Option+1 to 0 or the recorder's mode picker.
/// It turns File Mode off first, so stopping transcribes in the chosen mode. Automatic app and
/// URL detection activate modes through `ModeManager` directly and never turn File Mode off.
@MainActor
struct RecorderModeChoice {
    var disarmFileMode: @MainActor () -> Bool
    var activate: @MainActor (ModeConfig) -> Void = { ModeManager.shared.setActiveConfiguration($0) }

    /// Returns whether File Mode was turned off.
    @discardableResult
    func choose(_ config: ModeConfig) -> Bool {
        let disarmed = disarmFileMode()
        activate(config)
        return disarmed
    }

    /// The recorder panels' mode picker.
    static func recorderPicker(for fileMode: some RecorderStateProvider) -> RecorderModeChoice {
        RecorderModeChoice(disarmFileMode: { [weak fileMode] in fileMode?.disarmFileMode() ?? false })
    }
}

/// The saving indicator of an armed stop stays up long enough to notice. The clipboard
/// already holds the file when the hold begins.
enum FileModeSavingIndicator {
    static let minimumDuration: Duration = .milliseconds(600)

    static func remainingHold(elapsed: Duration) -> Duration {
        max(.zero, minimumDuration - elapsed)
    }

    static func holdUntilNoticeable(since start: ContinuousClock.Instant) async {
        let remaining = remainingHold(elapsed: start.duration(to: .now))
        guard remaining > .zero else { return }
        try? await Task.sleep(for: remaining)
    }
}
