import AVFoundation
import Darwin
import Foundation
import os

/// Converts a File Mode recording to AAC and places it on the Desktop.
///
/// The `.m4a` is written to a private staging folder first and then moved into the
/// Desktop under a name that is never already taken, so the Desktop never shows a
/// partial file and an existing file is never overwritten.
struct FileModeAudioExporter: Sendable {
    typealias Converter = @Sendable (_ source: URL, _ destination: URL) async throws -> Void

    enum ExportError: Error {
        case conversion(any Error)
        case desktopWrite(any Error)
    }

    var desktopDirectory: @Sendable () throws -> URL
    var stagingRoot: @Sendable () -> URL
    var timeZone: @Sendable () -> TimeZone
    var convert: Converter

    init(
        desktopDirectory: @escaping @Sendable () throws -> URL = FileModeAudioExporter.userDesktopDirectory,
        stagingRoot: @escaping @Sendable () -> URL = { FileManager.default.temporaryDirectory },
        timeZone: @escaping @Sendable () -> TimeZone = { TimeZone.current },
        convert: @escaping Converter = FileModeAudioExporter.convertToM4A
    ) {
        self.desktopDirectory = desktopDirectory
        self.stagingRoot = stagingRoot
        self.timeZone = timeZone
        self.convert = convert
    }

    /// Returns the `.m4a` on the Desktop. Throws `CancellationError` if cancelled before the
    /// file was placed; once it is on the Desktop the export is complete.
    func export(recordingAt source: URL, stoppedAt date: Date) async throws -> URL {
        let staging = stagingRoot().appendingPathComponent("VoiceInk-FileMode-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let converted = staging.appendingPathComponent("recording.m4a")

        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try await convert(source, converted)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw ExportError.conversion(error)
        }
        try Task.checkCancellation()

        do {
            let desktop = try desktopDirectory()
            return try Self.placeExclusively(converted, in: desktop, baseName: Self.baseName(for: date, timeZone: timeZone()))
        } catch {
            throw ExportError.desktopWrite(error)
        }
    }

    // MARK: - Naming

    /// `VoiceInk-YYYY-MM-DD-HH-mm-ss` in the given time zone, whatever the user's locale or calendar.
    static func baseName(for date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        return "VoiceInk-\(formatter.string(from: date))"
    }

    static func fileName(baseName: String, attempt: Int) -> String {
        attempt <= 1 ? "\(baseName).m4a" : "\(baseName)-\(attempt).m4a"
    }

    // MARK: - Placement

    private static let maximumNameAttempts = 999

    /// Moves `source` into `directory` under the first free name, failing instead of replacing.
    static func placeExclusively(_ source: URL, in directory: URL, baseName: String) throws -> URL {
        for attempt in 1...maximumNameAttempts {
            let destination = directory.appendingPathComponent(fileName(baseName: baseName, attempt: attempt))
            switch moveExclusively(source, to: destination) {
            case 0:
                return destination
            case EEXIST:
                continue
            case EXDEV:
                return try placeAcrossVolumes(source, in: directory, baseName: baseName)
            case let code:
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        }
        throw POSIXError(.EEXIST)
    }

    /// Returns 0 or the `errno` of an atomic move that never replaces an existing file.
    private static func moveExclusively(_ source: URL, to destination: URL) -> Int32 {
        source.withUnsafeFileSystemRepresentation { sourcePath in
            destination.withUnsafeFileSystemRepresentation { destinationPath in
                guard let sourcePath, let destinationPath else { return EINVAL }
                if renamex_np(sourcePath, destinationPath, UInt32(RENAME_EXCL)) == 0 { return 0 }
                let renameError = errno
                guard renameError == ENOTSUP else { return renameError }
                // Volumes without exclusive rename: a hard link also fails if the name is taken.
                guard link(sourcePath, destinationPath) == 0 else { return errno }
                unlink(sourcePath)
                return 0
            }
        }
    }

    /// Copies into a hidden file on the destination volume first, then places that file.
    private static func placeAcrossVolumes(_ source: URL, in directory: URL, baseName: String) throws -> URL {
        let hiddenCopy = directory.appendingPathComponent(".\(baseName)-\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: hiddenCopy) }
        try FileManager.default.copyItem(at: source, to: hiddenCopy)
        return try placeExclusively(hiddenCopy, in: directory, baseName: baseName)
    }

    @Sendable
    static func userDesktopDirectory() throws -> URL {
        guard let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        return desktop
    }

    // MARK: - Conversion

    /// Encodes the recording as AAC in an `.m4a`, keeping its sample rate, channels and length.
    @Sendable
    static func convertToM4A(source: URL, destination: URL) async throws {
        let isCancelled = OSAllocatedUnfairLock(initialState: false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try encode(source: source, destination: destination) { isCancelled.withLock { $0 } }
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            isCancelled.withLock { $0 = true }
        }
    }

    private static func encode(source: URL, destination: URL, isCancelled: () -> Bool) throws {
        let input = try AVAudioFile(forReading: source)
        let processingFormat = input.processingFormat
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: input.fileFormat.sampleRate,
            AVNumberOfChannelsKey: input.fileFormat.channelCount,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        let output = try AVAudioFile(
            forWriting: destination,
            settings: settings,
            commonFormat: processingFormat.commonFormat,
            interleaved: processingFormat.isInterleaved
        )
        guard let buffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: 16_384) else {
            throw CocoaError(.fileWriteUnknown)
        }
        while input.framePosition < input.length {
            if isCancelled() { throw CancellationError() }
            try input.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            try output.write(from: buffer)
        }
        output.close()
    }
}
