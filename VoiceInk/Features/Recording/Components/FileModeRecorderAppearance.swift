import SwiftUI

/// How the recorder panels look while File Mode is armed or saving.
struct FileModeRecorderAppearance: Equatable {
    let recordingState: RecordingState
    let isFileModeArmed: Bool

    init(recordingState: RecordingState, isFileModeArmed: Bool) {
        self.recordingState = recordingState
        self.isFileModeArmed = isFileModeArmed
    }

    @MainActor
    init(_ provider: some RecorderStateProvider) {
        self.init(recordingState: provider.recordingState, isFileModeArmed: provider.isFileModeArmed)
    }

    /// The badge and accent tint show while armed and recording, and while the armed stop is saved.
    var isActive: Bool {
        (isFileModeArmed && recordingState == .recording) || recordingState == .saving
    }

    /// Live transcription keeps running while armed, but its text stays hidden until File Mode is off.
    var hidesLiveTranscript: Bool {
        isFileModeArmed
    }
}

/// An audio-file badge for the recorder panels: a document with a waveform.
struct FileModeBadge: View {
    var size: CGFloat = 14

    var body: some View {
        ZStack {
            Image(systemName: "doc.fill")
                .font(.system(size: size, weight: .regular))
                .foregroundColor(AppTheme.HUD.fileModeAccent)
            // A filled shape, because the Notch's HUD window draws a black symbol in white.
            AppTheme.HUD.background
                .mask {
                    Image(systemName: "waveform")
                        .font(.system(size: size * 0.46, weight: .heavy))
                        .offset(y: size * 0.1)
                }
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("File Mode"))
        .accessibilityHint(Text("Saves this recording as an audio file"))
        .help(Text("Saves this recording as an audio file"))
    }
}
