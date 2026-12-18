import Foundation

enum RecordingState: Equatable {
    case idle
    case starting
    case recording
    case transcribing
    case enhancing
    case busy
    /// A File Mode recording is being exported to an audio file.
    case saving
}
