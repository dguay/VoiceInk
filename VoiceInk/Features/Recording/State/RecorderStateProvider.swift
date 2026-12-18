import Foundation

// Protocol for objects that provide live recorder state to the UI.
@MainActor
protocol RecorderStateProvider: AnyObject {
    var recordingState: RecordingState { get }
    var partialTranscript: String { get }
    /// Whether the recording in progress is saved as an audio file instead of transcribed.
    var isFileModeArmed: Bool { get }
    /// Turns File Mode off for the recording in progress. Returns whether it was on.
    @discardableResult
    func disarmFileMode() -> Bool
}
