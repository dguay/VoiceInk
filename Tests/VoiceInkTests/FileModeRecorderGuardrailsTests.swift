import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import os
import SwiftUI
import Testing
@testable import VoiceInk

// MARK: - Fixtures

/// Stands in for the engine in the recorder panels: no microphone, no transcription.
@MainActor
final class StubRecorderState: ObservableObject, RecorderStateProvider {
    @Published var recordingState: RecordingState
    @Published var partialTranscript: String
    @Published var isFileModeArmed: Bool
    private(set) var events: [String] = []

    init(recordingState: RecordingState = .recording, partialTranscript: String = "", isFileModeArmed: Bool = false) {
        self.recordingState = recordingState
        self.partialTranscript = partialTranscript
        self.isFileModeArmed = isFileModeArmed
    }

    @discardableResult
    func disarmFileMode() -> Bool {
        events.append("disarm")
        guard isFileModeArmed else { return false }
        isFileModeArmed = false
        return true
    }

    func record(_ event: String) {
        events.append(event)
    }
}

private func makeMode(_ name: String) -> ModeConfig {
    ModeConfig(name: name, isAIEnhancementEnabled: false)
}

// MARK: - Return (Finish & Send)

struct FileModeReturnRuleTests {
    @Test
    func armedRecordingRegistersReturnEvenWithFinishAndSendOff() {
        for finishAndSendEnabled in [false, true] {
            #expect(FileModeRecorderGuardrails.registersReturn(
                isActivelyRecording: true, isFileModeArmed: true, finishAndSendEnabled: finishAndSendEnabled))
        }
    }

    @Test
    func unarmedRecordingRegistersReturnOnlyForFinishAndSend() {
        #expect(FileModeRecorderGuardrails.registersReturn(
            isActivelyRecording: true, isFileModeArmed: false, finishAndSendEnabled: true))
        #expect(!FileModeRecorderGuardrails.registersReturn(
            isActivelyRecording: true, isFileModeArmed: false, finishAndSendEnabled: false))
    }

    @Test
    func returnIsNeverRegisteredOutsideARecording() {
        for armed in [false, true] {
            for finishAndSendEnabled in [false, true] {
                #expect(!FileModeRecorderGuardrails.registersReturn(
                    isActivelyRecording: false, isFileModeArmed: armed, finishAndSendEnabled: finishAndSendEnabled))
            }
        }
    }

    @Test
    func armedReturnIsSuppressedAndUnarmedReturnBehavesAsBefore() {
        #expect(FileModeRecorderGuardrails.returnAction(isFileModeArmed: true, finishAndSendEnabled: true) == .suppressedForFileMode)
        #expect(FileModeRecorderGuardrails.returnAction(isFileModeArmed: true, finishAndSendEnabled: false) == .suppressedForFileMode)
        #expect(FileModeRecorderGuardrails.returnAction(isFileModeArmed: false, finishAndSendEnabled: true) == .finishAndSend)
        #expect(FileModeRecorderGuardrails.returnAction(isFileModeArmed: false, finishAndSendEnabled: false) == .ignored)
    }

    @Test
    func theReturnShortcutIsPlainReturn() {
        #expect(FileModeRecorderGuardrails.returnShortcut == .key(keyCode: UInt16(kVK_Return), modifierFlags: []))
    }
}

// MARK: - Return through the shortcut monitor

private final class ReturnTestEventTap: ShortcutEventTap {
    var isValid = true
    var isEnabled = true
    func enable() { isEnabled = true }
    func stop() {
        isValid = false
        isEnabled = false
    }
}

/// Feeds synthetic events straight to the monitor and reports whether each was consumed.
/// Nothing is posted to the system.
private final class ReturnTapHarness: @unchecked Sendable {
    private let handler = OSAllocatedUnfairLock<(@Sendable (CGEventType, CGEvent) -> Bool)?>(initialState: nil)

    func install(_ newHandler: @escaping @Sendable (CGEventType, CGEvent) -> Bool) {
        handler.withLock { $0 = newHandler }
    }

    /// Returns whether the monitor consumed the event.
    func key(_ keyCode: UInt16, down: Bool) -> Bool {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: down)!
        event.flags = []
        guard let installed = handler.withLock({ $0 }) else { return false }
        return ShortcutEventTapThread.shared.performAndWait { installed(down ? .keyDown : .keyUp, event) }
    }
}

/// The recorder panel's Return handling: the shortcut set the panel registers, then the
/// action it takes for a dispatched Return.
@MainActor
private final class ReturnPanel {
    let harness = ReturnTapHarness()
    private var monitor: ShortcutMonitor?
    private(set) var outcomes: [FileModeRecorderGuardrails.ReturnAction] = []
    private(set) var finishAndSendRequests = 0

    init(isFileModeArmed: Bool, finishAndSendEnabled: Bool) {
        let harness = harness
        let monitor = ShortcutMonitor(
            owner: "file-mode-return-tests",
            makeEventTap: { _, _, handler in
                harness.install(handler)
                return ReturnTestEventTap()
            },
            isKeyDown: { _ in false },
            isShortcutPressed: { _ in false },
            mouseButtonDownCount: { 0 },
            allowsInput: { true },
            allowsDispatch: { true },
            workspaceNotificationCenter: NotificationCenter()
        )
        var shortcuts: [ShortcutAction: Shortcut] = [:]
        if FileModeRecorderGuardrails.registersReturn(
            isActivelyRecording: true,
            isFileModeArmed: isFileModeArmed,
            finishAndSendEnabled: finishAndSendEnabled
        ) {
            shortcuts[.recorderPanelReturn] = FileModeRecorderGuardrails.returnShortcut
        }
        monitor.start(
            shortcuts: shortcuts,
            onShortcutDown: { [weak self] action, _ in
                guard let self, action == .recorderPanelReturn else { return }
                let outcome = FileModeRecorderGuardrails.returnAction(
                    isFileModeArmed: isFileModeArmed,
                    finishAndSendEnabled: finishAndSendEnabled
                )
                self.outcomes.append(outcome)
                if outcome == .finishAndSend { self.finishAndSendRequests += 1 }
            },
            onShortcutUp: { _, _ in }
        )
        self.monitor = monitor
    }

    func stop() {
        monitor?.stop()
        monitor = nil
    }

    func waitForOutcomes(_ count: Int) async {
        for _ in 0..<400 where outcomes.count < count {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

@MainActor
@Suite(.serialized)
struct FileModeReturnMonitorTests {
    private let returnKey = UInt16(kVK_Return)

    @Test
    func armedReturnIsConsumedAndNeitherStopsNorSends() async {
        for finishAndSendEnabled in [false, true] {
            let panel = ReturnPanel(isFileModeArmed: true, finishAndSendEnabled: finishAndSendEnabled)
            defer { panel.stop() }

            let downConsumed = panel.harness.key(returnKey, down: true)
            let upConsumed = panel.harness.key(returnKey, down: false)
            await panel.waitForOutcomes(1)

            #expect(downConsumed)
            #expect(upConsumed)
            #expect(panel.outcomes == [.suppressedForFileMode])
            #expect(panel.finishAndSendRequests == 0)
        }
    }

    @Test
    func unarmedReturnStillFinishesAndSends() async {
        let panel = ReturnPanel(isFileModeArmed: false, finishAndSendEnabled: true)
        defer { panel.stop() }

        let consumed = panel.harness.key(returnKey, down: true)
        _ = panel.harness.key(returnKey, down: false)
        await panel.waitForOutcomes(1)

        #expect(consumed)
        #expect(panel.outcomes == [.finishAndSend])
        #expect(panel.finishAndSendRequests == 1)
    }

    @Test
    func unarmedReturnWithoutFinishAndSendReachesTheApp() async {
        let panel = ReturnPanel(isFileModeArmed: false, finishAndSendEnabled: false)
        defer { panel.stop() }

        let consumed = panel.harness.key(returnKey, down: true)
        _ = panel.harness.key(returnKey, down: false)
        try? await Task.sleep(for: .milliseconds(50))

        #expect(!consumed)
        #expect(panel.outcomes.isEmpty)
    }
}

// MARK: - Mode switch

@MainActor
struct FileModeModeSwitchTests {
    @Test
    func aShortcutModeChoiceTurnsFileModeOffBeforeActivatingTheMode() {
        let state = StubRecorderState(isFileModeArmed: true)
        let chosen = makeMode("Email")
        var activated: [UUID] = []
        let choice = RecorderModeChoice(
            disarmFileMode: { state.disarmFileMode() },
            activate: { config in
                state.record("activate")
                activated.append(config.id)
            }
        )

        let disarmed = choice.choose(chosen)

        #expect(disarmed)
        #expect(!state.isFileModeArmed)
        #expect(state.events == ["disarm", "activate"])
        #expect(activated == [chosen.id])
        #expect(state.recordingState == .recording)
    }

    @Test
    func aPickerChoiceTurnsFileModeOffEvenForTheActiveMode() {
        let state = StubRecorderState(isFileModeArmed: true)
        let active = makeMode("Default")
        var activated: [UUID] = []
        var picker = RecorderModeChoice.recorderPicker(for: state)
        picker.activate = { activated.append($0.id) }

        picker.choose(active)
        #expect(!state.isFileModeArmed)

        // Choosing it again with File Mode already off changes nothing else.
        let disarmedAgain = picker.choose(active)
        #expect(!disarmedAgain)
        #expect(activated == [active.id, active.id])
        #expect(state.recordingState == .recording)
    }

    @Test
    func aModeChoiceWithFileModeOffOnlyActivatesTheMode() {
        let state = StubRecorderState(isFileModeArmed: false)
        let chosen = makeMode("Notes")
        var activated: [UUID] = []
        var picker = RecorderModeChoice.recorderPicker(for: state)
        picker.activate = { activated.append($0.id) }

        let disarmed = picker.choose(chosen)

        #expect(!disarmed)
        #expect(activated == [chosen.id])
    }

    @Test
    func automaticModeResolutionKeepsFileModeArmed() {
        // App and URL detection activate the mode directly, never through a recorder choice.
        let state = StubRecorderState(isFileModeArmed: true)
        var activated: [UUID] = []
        let choice = RecorderModeChoice(disarmFileMode: { state.disarmFileMode() }, activate: { activated.append($0.id) })
        let detected = makeMode("Browser")

        choice.activate(detected)

        #expect(state.isFileModeArmed)
        #expect(!state.events.contains("disarm"))
        #expect(activated == [detected.id])
    }
}

// MARK: - Panel appearance

struct FileModeRecorderAppearanceTests {
    @Test
    func armedRecordingShowsFileModeAndHidesTheLiveTranscript() {
        let armed = FileModeRecorderAppearance(recordingState: .recording, isFileModeArmed: true)
        #expect(armed.isActive)
        #expect(armed.hidesLiveTranscript)
    }

    @Test
    func disarmingRestoresTheNormalLookAndTheTranscript() {
        let normal = FileModeRecorderAppearance(recordingState: .recording, isFileModeArmed: false)
        #expect(!normal.isActive)
        #expect(!normal.hidesLiveTranscript)
    }

    @Test
    func savingKeepsTheFileModeLookAndOtherStatesDoNot() {
        #expect(FileModeRecorderAppearance(recordingState: .saving, isFileModeArmed: false).isActive)
        for state in [RecordingState.idle, .starting, .transcribing, .enhancing, .busy] {
            #expect(!FileModeRecorderAppearance(recordingState: state, isFileModeArmed: false).isActive)
        }
    }
}

// MARK: - Saving indicator

struct FileModeSavingIndicatorTests {
    @Test
    func aQuickExportHoldsTheSavingIndicatorUntilItIsNoticeable() {
        #expect(FileModeSavingIndicator.remainingHold(elapsed: .zero) == FileModeSavingIndicator.minimumDuration)
        #expect(FileModeSavingIndicator.remainingHold(elapsed: .milliseconds(100))
            == FileModeSavingIndicator.minimumDuration - .milliseconds(100))
        #expect(FileModeSavingIndicator.minimumDuration >= .milliseconds(400))
        #expect(FileModeSavingIndicator.minimumDuration <= .seconds(1))
    }

    @Test
    func aLongExportIsNotHeldFurther() async {
        #expect(FileModeSavingIndicator.remainingHold(elapsed: .seconds(3)) == .zero)

        let clock = ContinuousClock()
        let started = clock.now
        await FileModeSavingIndicator.holdUntilNoticeable(since: started - .seconds(3))
        #expect(started.duration(to: clock.now) < .milliseconds(200))
    }

    @Test
    func theHoldWaitsOutTheRemainder() async {
        let clock = ContinuousClock()
        let started = clock.now
        await FileModeSavingIndicator.holdUntilNoticeable(since: started)
        #expect(started.duration(to: clock.now) >= FileModeSavingIndicator.minimumDuration - .milliseconds(20))
    }
}

// MARK: - Panel rendering

/// Renders both recorder panels from a stub state, without a microphone. Set
/// `VOICEINK_PANEL_SNAPSHOT_DIR` (`TEST_RUNNER_VOICEINK_PANEL_SNAPSHOT_DIR` with xcodebuild)
/// to also write the images as PNG files.
@MainActor
@Suite(.serialized)
struct FileModeRecorderPanelRenderingTests {
    private static let snapshotDirectory: URL? = ProcessInfo.processInfo.environment["VOICEINK_PANEL_SNAPSHOT_DIR"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }

    private static let scenarios: [(name: String, state: RecordingState, transcript: String, armed: Bool)] = [
        ("recording", .recording, "Testing the recorder panel", false),
        ("file-mode-armed", .recording, "Testing the recorder panel", true),
        ("file-mode-saving", .saving, "", false),
    ]

    private func render(_ view: some View, size: CGSize, name: String) throws {
        let framed = view
            .frame(width: size.width, height: size.height)
            .background(Color(white: 0.45))
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        #expect(image.width == Int(size.width * 2))

        guard let directory = Self.snapshotDirectory else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bitmap = NSBitmapImageRep(cgImage: image)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent("\(name).png"))
    }

    @Test
    func notchPanelRendersEveryFileModeState() throws {
        let recorder = Recorder()
        for scenario in Self.scenarios {
            let state = StubRecorderState(
                recordingState: scenario.state,
                partialTranscript: scenario.transcript,
                isFileModeArmed: scenario.armed
            )
            let view = NotchRecorderView(
                stateProvider: state,
                recorder: recorder,
                assistantSession: AssistantSession(),
                screenMetrics: NotchRecorderScreenMetrics(),
                onRecordButtonTapped: {},
                onCloseTapped: {},
                onAssistantFollowUp: { _ in }
            )
            try render(view, size: CGSize(width: 520, height: 110), name: "notch-\(scenario.name)")
        }
    }

    @Test
    func miniPanelRendersEveryFileModeState() throws {
        let recorder = Recorder()
        for scenario in Self.scenarios {
            let state = StubRecorderState(
                recordingState: scenario.state,
                partialTranscript: scenario.transcript,
                isFileModeArmed: scenario.armed
            )
            let view = MiniRecorderView(
                stateProvider: state,
                recorder: recorder,
                assistantSession: AssistantSession(),
                onRecordButtonTapped: {},
                onCloseTapped: {},
                onAssistantFollowUp: { _ in }
            )
            try render(view, size: CGSize(width: 340, height: 120), name: "mini-\(scenario.name)")
        }
    }
}
