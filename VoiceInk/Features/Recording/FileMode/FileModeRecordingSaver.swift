import AppKit
import Foundation
import os

/// File Mode belongs to one recording: every recording starts unarmed and only an
/// in-progress recording can be armed or disarmed.
struct FileModeArming: Equatable {
    private(set) var isArmed = false

    @discardableResult
    mutating func toggle(during state: RecordingState) -> Bool {
        guard state == .recording else { return false }
        isArmed.toggle()
        return true
    }

    mutating func reset() {
        isArmed = false
    }
}

enum FileModeExportFailure: Equatable {
    case conversion
    case desktopWrite
}

enum FileModeSaveOutcome: Equatable {
    case saved(URL)
    /// The `.m4a` is on the Desktop but the pasteboard write failed.
    case savedWithoutClipboard(URL)
    /// Nothing was placed on the Desktop; the raw recording was kept.
    case failed(FileModeExportFailure, keptRecording: URL)
    /// Cancelled before the file reached the Desktop; the recording was deleted.
    case cancelled
}

/// One armed stop. Cancelling it aborts the export unless the file is already on the Desktop.
@MainActor
final class FileModeExportJob {
    private(set) var isCancelled = false
    var task: Task<FileModeSaveOutcome, Never>? {
        didSet { if isCancelled { task?.cancel() } }
    }

    func cancel() {
        isCancelled = true
        task?.cancel()
    }
}

struct FileModeToast {
    let title: String
    let isError: Bool
    let revealURL: URL
    let reveal: @MainActor () -> Void
}

struct FileModeFeedback {
    var playStopSound: @MainActor () -> Void
    var showToast: @MainActor (FileModeToast) -> Void
    var revealInFinder: @MainActor ([URL]) -> Void

    @MainActor
    static let live = FileModeFeedback(
        playStopSound: { SoundManager.shared.playStopSound() },
        showToast: { toast in
            NotificationManager.shared.showNotification(
                title: toast.title,
                type: toast.isError ? .error : .copied,
                duration: toast.isError ? 7.0 : 4.0,
                actionButton: (String(localized: "Reveal in Finder"), toast.reveal)
            )
        },
        revealInFinder: { NSWorkspace.shared.activateFileViewerSelecting($0) }
    )
}

/// Saves a stopped File Mode recording: export, clipboard, cleanup and feedback.
@MainActor
struct FileModeRecordingSaver {
    var exporter: FileModeAudioExporter
    var copyToPasteboard: @MainActor (URL) -> Bool
    var feedback: FileModeFeedback

    private static let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "FileMode")

    static var live: FileModeRecordingSaver {
        FileModeRecordingSaver(
            exporter: FileModeAudioExporter(),
            copyToPasteboard: { copyFileURL($0, to: .general) },
            feedback: .live
        )
    }

    /// Exports the whole recording. On success the `.m4a` is on the Desktop, its URL is on the
    /// pasteboard and `recording` is deleted. On failure `recording` is kept untouched.
    func save(recordingAt recording: URL, stoppedAt date: Date) async -> FileModeSaveOutcome {
        let exported: URL
        do {
            exported = try await exporter.export(recordingAt: recording, stoppedAt: date)
        } catch is CancellationError {
            Self.logger.notice("File Mode export cancelled; discarding \(recording.lastPathComponent, privacy: .public)")
            try? FileManager.default.removeItem(at: recording)
            return .cancelled
        } catch FileModeAudioExporter.ExportError.conversion(let error) {
            Self.logger.error("File Mode conversion failed; kept \(recording.lastPathComponent, privacy: .public): \(error, privacy: .public)")
            return .failed(.conversion, keptRecording: recording)
        } catch {
            Self.logger.error("File Mode Desktop write failed; kept \(recording.lastPathComponent, privacy: .public): \(error, privacy: .public)")
            return .failed(.desktopWrite, keptRecording: recording)
        }

        // The file is on the Desktop, so the export is done even if a cancel arrives now.
        let copied = copyToPasteboard(exported)
        if !copied {
            Self.logger.error("File Mode could not copy \(exported.lastPathComponent, privacy: .public) to the clipboard")
        }
        do {
            try FileManager.default.removeItem(at: recording)
        } catch {
            Self.logger.error("File Mode could not delete \(recording.lastPathComponent, privacy: .public): \(error, privacy: .public)")
        }
        Self.logger.notice("File Mode saved \(exported.lastPathComponent, privacy: .public) copied=\(copied, privacy: .public)")
        return copied ? .saved(exported) : .savedWithoutClipboard(exported)
    }

    /// Completes an armed stop: stop sound, dismiss, then the toast.
    func finish(_ outcome: FileModeSaveOutcome, dismissPanel: @MainActor () async -> Void) async {
        if case .saved = outcome {
            feedback.playStopSound()
        }
        await dismissPanel()
        if let toast = toast(for: outcome) {
            feedback.showToast(toast)
        }
    }

    /// The recording was cancelled while saving. A file already on the Desktop counts as
    /// done and is announced without a sound; otherwise the recording is discarded.
    func finishAfterCancellation(_ outcome: FileModeSaveOutcome) {
        switch outcome {
        case .saved, .savedWithoutClipboard:
            if let toast = toast(for: outcome) { feedback.showToast(toast) }
        case .failed(_, let recording):
            try? FileManager.default.removeItem(at: recording)
        case .cancelled:
            break
        }
    }

    func toast(for outcome: FileModeSaveOutcome) -> FileModeToast? {
        let content: (title: String, isError: Bool, revealURL: URL)
        switch outcome {
        case .saved(let url):
            content = (String(localized: "Audio file copied to clipboard"), false, url)
        case .savedWithoutClipboard(let url):
            content = (
                String(localized: "The audio file was saved to the Desktop but could not be copied to the clipboard"),
                true, url
            )
        case .failed(.conversion, let recording):
            content = (
                String(localized: "Could not convert the recording to an audio file. The recording was kept in VoiceInk."),
                true, recording
            )
        case .failed(.desktopWrite, let recording):
            content = (
                String(localized: "Could not save the audio file to the Desktop. The recording was kept in VoiceInk."),
                true, recording
            )
        case .cancelled:
            return nil
        }
        let revealInFinder = feedback.revealInFinder
        let revealURL = content.revealURL
        return FileModeToast(title: content.title, isError: content.isError, revealURL: revealURL) {
            revealInFinder([revealURL])
        }
    }

    /// Puts the file on the pasteboard the way a Finder copy does, without marker types.
    static func copyFileURL(_ url: URL, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        guard pasteboard.writeObjects([url as NSURL]) else { return false }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls?.first?.standardizedFileURL == url.standardizedFileURL
    }
}
