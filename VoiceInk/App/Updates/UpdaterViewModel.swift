import Combine
import Foundation
import SwiftUI

struct SourceProvenance: Equatable, Sendable {
    static let forkCommitInfoKey = "VoiceInkForkCommit"
    static let upstreamCommitInfoKey = "VoiceInkUpstreamCommit"

    let forkCommit: String
    let upstreamCommit: String

    static func from(bundle: Bundle) -> SourceProvenance? {
        guard
            let forkCommit = bundle.object(forInfoDictionaryKey: forkCommitInfoKey) as? String,
            let upstreamCommit = bundle.object(forInfoDictionaryKey: upstreamCommitInfoKey) as? String,
            isCommitSHA(forkCommit),
            isCommitSHA(upstreamCommit)
        else {
            return nil
        }

        return SourceProvenance(forkCommit: forkCommit, upstreamCommit: upstreamCommit)
    }

    private static func isCommitSHA(_ value: String) -> Bool {
        value.utf8.count == 40 && value.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (65 ... 70).contains(byte) || (97 ... 102).contains(byte)
        }
    }
}

struct UpdaterState: Equatable {
    struct AvailableUpdate: Equatable {
        let versionIdentifier: String
        let displayVersion: String
    }

    var canCheckForUpdates: Bool
    var checksForUpdatesWhenDashboardAppears: Bool
    var availableUpdate: AvailableUpdate?
    var sourceProvenance: SourceProvenance?
    var canRestorePreviousVersion: Bool
    var isPresentingRestorePreviousVersion: Bool
    var stagedUpdate: StagedForkCandidate?
    var isPreparingUpdate: Bool
    var isPresentingStagedUpdate: Bool
    var preparationError: String?
    var failure: ForkUpdateFailure?
    var recoveryWarning: String?
    var lastUpdateCheckDate: Date? = nil
    var nextAutomaticUpdateCheckDate: Date? = nil

    /// A deterministic failure will not fix itself on the next automatic check.
    var needsAttention: Bool { failure?.kind == .deterministic }
    /// Why "Restart and Update" is unavailable right now; nil while the engine is idle.
    var restartBlockedReason: String?
    /// Why the last restart request did not start the update.
    var restartMessage: String?
    /// Presents `restartMessage` right after the user's restart request was rejected.
    var isPresentingRestartMessage = false
    var sessionActivity: UpdaterSessionActivity? = nil
}

/// What an in-progress update session is doing, so the UI can label it and offer
/// Cancel only while it is safe to stop.
enum UpdaterSessionActivity: Equatable, Sendable {
    case preparing(stage: ForkUpdateStage, startedAt: Date)
    case installing
    case restoring

    var isPreparing: Bool {
        if case .preparing = self { return true }
        return false
    }

    /// The label Settings shows, e.g. "Building… 2:05".
    func statusText(at date: Date) -> String {
        switch self {
        case .preparing(let stage, let startedAt):
            let seconds = max(0, Int(date.timeIntervalSince(startedAt)))
            let elapsed = String(format: "%d:%02d", seconds / 60, seconds % 60)
            return "\(Self.label(for: stage)) \(elapsed)"
        case .installing:
            return "Installing…"
        case .restoring:
            return "Restoring…"
        }
    }

    private static func label(for stage: ForkUpdateStage) -> String {
        switch stage {
        case .fetch: "Fetching…"
        case .merge: "Merging…"
        case .test: "Testing…"
        case .build: "Building…"
        case .staging: "Staging…"
        default: "Preparing…"
        }
    }
}

@MainActor
protocol UpdaterModule: AnyObject {
    var state: UpdaterState { get }

    func setChecksForUpdatesWhenDashboardAppears(_ value: Bool)
    func checkForUpdatesIfDue()
    func checkForUpdates()
    func showStagedUpdate()
    func deferStagedUpdate()
    func restartAndUpdate()
    func restartWhenIdle()
    func dismissRestartMessage()
    func showRestorePreviousVersion()
    func cancelRestorePreviousVersion()
    func cancelUpdateCheck()
    func restorePreviousVersion()
    func openUpdateLogs()
    func copyFixUpdatePrompt()
}

struct UpdaterAdapterState: Equatable {
    let canCheckForUpdates: Bool
    let sessionInProgress: Bool
    let lastUpdateCheckDate: Date?
    let updateCheckInterval: TimeInterval
    var activity: UpdaterSessionActivity? = nil

    static let unavailable = UpdaterAdapterState(
        canCheckForUpdates: false,
        sessionInProgress: false,
        lastUpdateCheckDate: nil,
        updateCheckInterval: 0
    )
}

enum UpdaterAdapterEvent: Equatable {
    case stateChanged(UpdaterAdapterState)
    case foundUpdate(versionIdentifier: String, displayVersion: String)
    case didNotFindUpdate
    case didFinishUpdateCycle
    case forkUpToDate(SourceProvenance)
    case stagedCandidate(StagedForkCandidate)
    case preparationFailed(ForkUpdateFailure)
    case failedAttemptCleared
    case rollbackReported(LocalUpdateRollbackNotice)
    case rollbackCompleted
    case restartCancelled(StagedForkCandidate, reason: String)
    /// A cancelled retry left the persisted failure unresolved; show it again.
    case persistedFailureRestored(ForkUpdateFailure)
}

@MainActor
protocol UpdaterAdapter: AnyObject {
    var state: UpdaterAdapterState { get }
    var onEvent: ((UpdaterAdapterEvent) -> Void)? { get set }
    var canRestorePreviousVersion: Bool { get }

    func start()
    func checkForUpdateInformation()
    func checkForUpdates()
    func cancelUpdateCheck()
    /// Throws when the adapter rejects the request; the staged update stays available.
    func requestRestart(for candidate: StagedForkCandidate) throws
    func restorePreviousVersion()
}

extension UpdaterAdapter {
    var canRestorePreviousVersion: Bool { false }
    func cancelUpdateCheck() {}
    func requestRestart(for candidate: StagedForkCandidate) throws {}
    func restorePreviousVersion() {}
}

@MainActor
enum ProductionUpdaterAdapter {
    /// A test host shares the installed app's updater files and preferences, so it gets an adapter
    /// that never checks, resumes, or records an update.
    static func make(
        defaults: UserDefaults = .standard,
        isTestHost: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    ) -> any UpdaterAdapter {
        #if LOCAL_BUILD
            if !isTestHost, let transaction = ForkUpdateTransaction.production() {
                ForkUpdaterAdapter(transaction: transaction, defaults: defaults)
            } else {
                ForkUpdaterAdapter()
            }
        #else
            SparkleUpdaterAdapter()
        #endif
    }
}

@MainActor
final class UpdaterViewModel: ObservableObject, UpdaterModule {
    private enum DefaultsKey {
        // Keep the existing persisted key strings so current user preferences migrate automatically.
        static let automaticUpdateChecks = "VoiceInkChecksForUpdatesOnLaunch"
        static let interactedUpdateVersions = "VoiceInkInteractedUpdateVersions"
        static let sparkleAutomaticChecks = "SUEnableAutomaticChecks"
        static let notifiedCandidateCommits = "VoiceInkForkUpdaterNotifiedCandidateCommits"
        static let activeFailureNotification = "VoiceInkForkUpdaterActiveFailureNotification"
        static let notifiedAndroidAppNotice = "VoiceInkForkUpdaterNotifiedAndroidAppNotice"
    }

    private let defaults: UserDefaults
    private let adapter: any UpdaterAdapter
    private let automaticUpdateScheduler: (any AutomaticUpdateScheduling)?
    private let notificationDeliverer: any ForkUpdateNotificationDelivering
    private let logOpener: any ForkUpdateLogOpening
    private let contextStore: ForkUpdateAttemptContextStore
    private let promptCopier: any ForkUpdatePromptCopying
    private let applicationExecutableURL: URL?
    private let windowPresenter: any UpdaterWindowPresenting
    private let repositoryOpener: any ForkUpdateRepositoryOpening
    private let restartGate: UpdateRestartGate
    private var isUserInitiatedUpdateCheck = false
    private var presentsStagedUpdateWhenIdle = false
    private var engineActivityObservation: AnyCancellable?

    @Published private(set) var state: UpdaterState

    convenience init() {
        self.init(defaults: .standard)
    }

    convenience init(defaults: UserDefaults) {
        self.init(
            defaults: defaults,
            adapter: ProductionUpdaterAdapter.make(defaults: defaults),
            automaticUpdateScheduler: AutomaticUpdateScheduler()
        )
    }

    init(
        defaults: UserDefaults,
        adapter: any UpdaterAdapter,
        sourceProvenance: SourceProvenance? = SourceProvenance.from(bundle: .main),
        automaticUpdateScheduler: (any AutomaticUpdateScheduling)? = nil,
        notificationDeliverer: any ForkUpdateNotificationDelivering = AppForkUpdateNotificationDeliverer(),
        logOpener: any ForkUpdateLogOpening = WorkspaceForkUpdateLogOpener(),
        contextStore: ForkUpdateAttemptContextStore = ForkUpdateAttemptContextStore(),
        promptCopier: (any ForkUpdatePromptCopying)? = nil,
        applicationExecutableURL: URL? = Bundle.main.executableURL,
        windowPresenter: any UpdaterWindowPresenting = AppUpdaterWindowPresenter(),
        repositoryOpener: any ForkUpdateRepositoryOpening = WorkspaceForkUpdateRepositoryOpener(),
        restartGate: UpdateRestartGate? = nil
    ) {
        self.defaults = defaults
        self.adapter = adapter
        self.automaticUpdateScheduler = automaticUpdateScheduler
        self.notificationDeliverer = notificationDeliverer
        self.logOpener = logOpener
        self.contextStore = contextStore
        self.promptCopier = promptCopier ?? PasteboardForkUpdatePromptCopier()
        self.applicationExecutableURL = applicationExecutableURL
        self.windowPresenter = windowPresenter
        self.repositoryOpener = repositoryOpener
        let restartGate = restartGate ?? .shared
        self.restartGate = restartGate
        state = UpdaterState(
            canCheckForUpdates: adapter.state.canCheckForUpdates,
            checksForUpdatesWhenDashboardAppears: Self.initialAutomaticCheckPreference(in: defaults),
            availableUpdate: nil,
            sourceProvenance: sourceProvenance,
            canRestorePreviousVersion: adapter.canRestorePreviousVersion,
            isPresentingRestorePreviousVersion: false,
            stagedUpdate: nil,
            isPreparingUpdate: adapter.state.sessionInProgress,
            isPresentingStagedUpdate: false,
            preparationError: nil,
            failure: nil,
            recoveryWarning: nil,
            restartBlockedReason: restartGate.blockingReason,
            restartMessage: nil
        )

        adapter.onEvent = { [weak self] event in
            self?.handle(event)
        }
        adapter.start()
        apply(adapter.state)
        automaticUpdateScheduler?.start { [weak self] in
            self?.checkForUpdatesIfDue()
        }
    }

    func setChecksForUpdatesWhenDashboardAppears(_ value: Bool) {
        guard state.checksForUpdatesWhenDashboardAppears != value else { return }

        state.checksForUpdatesWhenDashboardAppears = value
        defaults.set(value, forKey: DefaultsKey.automaticUpdateChecks)

        if value {
            checkForUpdateInformationIfPossible()
        } else {
            state.availableUpdate = nil
        }
        apply(adapter.state)
    }

    func checkForUpdatesIfDue() {
        guard state.checksForUpdatesWhenDashboardAppears else { return }

        let adapterState = adapter.state
        guard !adapterState.sessionInProgress else { return }

        if let lastCheckDate = adapterState.lastUpdateCheckDate {
            let elapsed = Date().timeIntervalSince(lastCheckDate)
            guard elapsed < 0 || elapsed >= adapterState.updateCheckInterval else { return }
        }

        checkForUpdateInformationIfPossible()
    }

    func checkForUpdates() {
        guard state.canCheckForUpdates else { return }

        state.preparationError = nil
        state.failure = nil
        state.recoveryWarning = nil
        defaults.removeObject(forKey: DefaultsKey.activeFailureNotification)

        // Any explicit check is interaction with the currently advertised update.
        // Persist it before presenting the adapter's update UI so dismissing or closing
        // that UI cannot make the Dashboard button reappear for the same build.
        if let availableUpdate = state.availableUpdate {
            rememberInteraction(with: availableUpdate.versionIdentifier)
            state.availableUpdate = nil
        }

        if !adapter.state.sessionInProgress {
            isUserInitiatedUpdateCheck = true
        }
        adapter.checkForUpdates()
    }

    func showStagedUpdate() {
        guard state.stagedUpdate != nil else { return }
        state.isPresentingStagedUpdate = true
    }

    func deferStagedUpdate() {
        state.isPresentingStagedUpdate = false
    }

    func restartAndUpdate() {
        guard let candidate = state.stagedUpdate else { return }
        state.isPresentingStagedUpdate = false
        // Never interrupt a recording, transcription, or enhancement; the visible
        // busy reason explains why, and the update is offered again once idle.
        guard state.restartBlockedReason == nil else {
            presentsStagedUpdateWhenIdle = true
            return
        }
        do {
            try adapter.requestRestart(for: candidate)
        } catch {
            // Keep the staged update so the user can retry once the cause is resolved.
            state.restartMessage = error.localizedDescription
            state.isPresentingRestartMessage = true
            presentsStagedUpdateWhenIdle = false
            return
        }
        // Clear the staged update only after the adapter accepted the request.
        state.restartMessage = nil
        state.isPresentingRestartMessage = false
        presentsStagedUpdateWhenIdle = false
        state.stagedUpdate = nil
    }

    /// Dismisses the Update Ready alert while VoiceInk is busy and presents it again
    /// as soon as the engine becomes idle.
    func restartWhenIdle() {
        state.isPresentingStagedUpdate = false
        guard state.stagedUpdate != nil else { return }
        if state.restartBlockedReason == nil {
            // The engine became idle while the alert was open; offer it again after
            // the current alert finishes dismissing.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.state.stagedUpdate != nil else { return }
                self.state.isPresentingStagedUpdate = true
            }
        } else {
            presentsStagedUpdateWhenIdle = true
        }
    }

    func dismissRestartMessage() {
        state.isPresentingRestartMessage = false
    }

    /// Keeps "Restart and Update" unavailable while the engine records, transcribes,
    /// or enhances, and lets the installer's quit request see the same state.
    /// Audio-file transcriptions (imported audio, history retranscription) block it too.
    func observeEngineActivity(
        _ activity: AnyPublisher<RecordingState, Never>,
        fileTranscriptionActivity: AnyPublisher<Bool, Never> = Just(false).eraseToAnyPublisher()
    ) {
        engineActivityObservation = activity
            .combineLatest(fileTranscriptionActivity.prepend(false).removeDuplicates())
            .removeDuplicates { $0 == $1 }
            .sink { [weak self] recordingState, fileTranscriptionActive in
                MainActor.assumeIsolated {
                    self?.applyEngineActivity(recordingState, fileTranscriptionActive: fileTranscriptionActive)
                }
            }
    }

    private func applyEngineActivity(_ recordingState: RecordingState, fileTranscriptionActive: Bool) {
        let reason = UpdateRestartGuard.blockingReason(
            for: recordingState,
            fileTranscriptionActive: fileTranscriptionActive
        )
        restartGate.blockingReason = reason
        guard state.restartBlockedReason != reason else { return }
        state.restartBlockedReason = reason
        guard reason == nil, presentsStagedUpdateWhenIdle else { return }
        // The user asked to try again once idle; offer the update again.
        presentsStagedUpdateWhenIdle = false
        guard state.stagedUpdate != nil else { return }
        state.isPresentingStagedUpdate = true
    }

    func restorePreviousVersion() {
        guard state.canRestorePreviousVersion else { return }
        state.isPresentingRestorePreviousVersion = false
        adapter.restorePreviousVersion()
    }

    func showRestorePreviousVersion() {
        guard state.canRestorePreviousVersion else { return }
        state.isPresentingRestorePreviousVersion = true
    }

    func cancelRestorePreviousVersion() {
        state.isPresentingRestorePreviousVersion = false
    }

    /// Stops an in-progress preparation. Installation and restoration cannot be
    /// cancelled once they start.
    func cancelUpdateCheck() {
        guard state.sessionActivity?.isPreparing == true else { return }
        adapter.cancelUpdateCheck()
    }

    func openUpdateLogs() {
        logOpener.openLogs()
    }

    func showUpdateSettings() {
        windowPresenter.showUpdateSettings()
    }

    func openUpdateRepository() {
        guard let repositoryURL = state.failure?.repositoryURL else { return }
        repositoryOpener.openRepository(at: repositoryURL)
    }

    func copyFixUpdatePrompt() {
        guard let context = state.failure?.attemptContext else {
            state.recoveryWarning = "VoiceInk could not find the saved failed update attempt. Retry the update first."
            return
        }
        let resumeCommand = applicationExecutableURL.map {
            ForkUpdateRecoveryPrompt.resumeCommand(
                executableURL: $0,
                contextURL: contextStore.contextURL
            )
        }
        let prompt = ForkUpdateRecoveryPrompt.make(
            context: context,
            contextURL: contextStore.contextURL,
            resumeCommand: resumeCommand
        )
        do {
            try promptCopier.copy(prompt)
            state.recoveryWarning = nil
        } catch {
            state.recoveryWarning = error.localizedDescription
        }
    }

    private func handle(_ event: UpdaterAdapterEvent) {
        switch event {
        case .stateChanged(let adapterState):
            apply(adapterState)
        case .foundUpdate(let versionIdentifier, let displayVersion):
            handleFoundUpdate(versionIdentifier: versionIdentifier, displayVersion: displayVersion)
        case .didNotFindUpdate:
            state.availableUpdate = nil
        case .didFinishUpdateCycle:
            isUserInitiatedUpdateCheck = false
        case .forkUpToDate(let provenance):
            state.sourceProvenance = provenance
            state.stagedUpdate = nil
            state.isPresentingStagedUpdate = false
            state.preparationError = nil
            state.failure = nil
            state.recoveryWarning = nil
            state.restartMessage = nil
            defaults.removeObject(forKey: DefaultsKey.activeFailureNotification)
        case .stagedCandidate(let candidate):
            guard candidate.forkCommit != state.sourceProvenance?.forkCommit else {
                state.stagedUpdate = nil
                state.isPresentingStagedUpdate = false
                return
            }
            state.stagedUpdate = candidate
            state.isPresentingStagedUpdate = true
            state.preparationError = nil
            state.failure = nil
            state.recoveryWarning = nil
            state.restartMessage = nil
            defaults.removeObject(forKey: DefaultsKey.activeFailureNotification)
            notifyCandidateIfNeeded(candidate)
            notifyAndroidAppNoticeIfNeeded(candidate)
        case .preparationFailed(let failure):
            state.stagedUpdate = nil
            state.isPresentingStagedUpdate = false
            state.preparationError = failure.message
            state.failure = failure
            state.recoveryWarning = nil
            notifyFailureIfNeeded(failure)
        case .persistedFailureRestored(let failure):
            // The failure was already announced; restore it without notifying again.
            state.preparationError = failure.message
            state.failure = failure
            state.recoveryWarning = nil
            defaults.set(
                "\(failure.candidateIdentifier ?? "unknown"):\(failure.stage.rawValue)",
                forKey: DefaultsKey.activeFailureNotification
            )
        case .failedAttemptCleared:
            state.preparationError = nil
            state.failure = nil
            state.recoveryWarning = nil
            defaults.removeObject(forKey: DefaultsKey.activeFailureNotification)
        case .rollbackReported(let notice):
            if notice.initiator == .manual, notice.outcome == .succeeded {
                state.failure = nil
                state.preparationError = nil
                state.recoveryWarning = nil
            }
            let title: String
            switch (notice.initiator, notice.outcome) {
            case (.automatic, .succeeded):
                title = "VoiceInk restored the previous version after the update failed."
            case (.automatic, _):
                title = "VoiceInk could not complete the automatic rollback."
            case (.manual, .succeeded):
                title = "VoiceInk restored the previous version."
            case (.manual, _):
                title = "VoiceInk could not restore the previous version."
            }
            notificationDeliverer.deliver(
                ForkUpdateUserNotification(
                    identifier: "rollback-\(notice.initiator.rawValue)-\(notice.candidateIdentifier)-\(notice.outcome.rawValue)",
                    kind: notice.outcome == .succeeded ? .rollbackSucceeded : .rollbackFailed,
                    title: title,
                    actionLabel: "Open Logs"
                ),
                action: { [weak self] in self?.openUpdateLogsFromNotification() }
            )
        case .restartCancelled(let candidate, let reason):
            // The installer stopped before quitting because VoiceInk became busy.
            // Nothing was installed, so keep offering the same update once idle.
            state.stagedUpdate = candidate
            state.isPresentingStagedUpdate = false
            state.restartMessage = reason
            if state.restartBlockedReason == nil {
                state.isPresentingStagedUpdate = true
            } else {
                presentsStagedUpdateWhenIdle = true
            }
        case .rollbackCompleted:
            state.failure = nil
            state.preparationError = nil
            state.recoveryWarning = nil
            defaults.removeObject(forKey: DefaultsKey.activeFailureNotification)
            notificationDeliverer.deliver(
                ForkUpdateUserNotification(
                    identifier: "rollback-completed",
                    kind: .rollbackSucceeded,
                    title: "VoiceInk restored the previous version.",
                    actionLabel: "Open Logs"
                ),
                action: { [weak self] in self?.openUpdateLogsFromNotification() }
            )
        }
    }

    private func notifyCandidateIfNeeded(_ candidate: StagedForkCandidate) {
        var commits = defaults.stringArray(forKey: DefaultsKey.notifiedCandidateCommits) ?? []
        guard !commits.contains(candidate.forkCommit) else { return }
        commits.append(candidate.forkCommit)
        defaults.set(Array(commits.suffix(20)), forKey: DefaultsKey.notifiedCandidateCommits)
        notificationDeliverer.deliver(
            ForkUpdateUserNotification(
                identifier: "candidate-\(candidate.forkCommit)",
                kind: .candidateReady,
                title: "A verified VoiceInk update is ready.",
                actionLabel: "View"
            ),
            action: { [weak self] in
                self?.showStagedUpdate()
                self?.windowPresenter.showMainWindow()
            }
        )
    }

    /// The helper includes the notice only the first time it reports it, so it
    /// is announced once; it never blocks the Mac update.
    private func notifyAndroidAppNoticeIfNeeded(_ candidate: StagedForkCandidate) {
        guard let notice = candidate.androidAppNotice, !notice.isEmpty else { return }
        let identifier = "android-app-\(candidate.forkCommit)-\(candidate.preparedAt.timeIntervalSince1970)"
        guard defaults.string(forKey: DefaultsKey.notifiedAndroidAppNotice) != identifier else { return }
        defaults.set(identifier, forKey: DefaultsKey.notifiedAndroidAppNotice)
        notificationDeliverer.deliver(
            ForkUpdateUserNotification(
                identifier: identifier,
                kind: .androidAppNotice,
                title: notice,
                actionLabel: "Open Logs"
            ),
            action: { [weak self] in self?.openUpdateLogsFromNotification() }
        )
    }

    private func openUpdateLogsFromNotification() {
        openUpdateLogs()
        windowPresenter.showUpdateSettings()
    }

    private func notifyFailureIfNeeded(_ failure: ForkUpdateFailure) {
        let identifier = "\(failure.candidateIdentifier ?? "unknown"):\(failure.stage.rawValue)"
        guard defaults.string(forKey: DefaultsKey.activeFailureNotification) != identifier else {
            return
        }
        defaults.set(identifier, forKey: DefaultsKey.activeFailureNotification)
        let kind: ForkUpdateUserNotification.Kind
        switch failure.stage {
        case .permission:
            kind = .permissionRegression
        case .rollback:
            kind = .rollbackFailed
        default:
            kind = .persistentFailure
        }
        notificationDeliverer.deliver(
            ForkUpdateUserNotification(
                identifier: identifier,
                kind: kind,
                title: failure.message,
                actionLabel: failure.attemptContext == nil ? "Open Logs" : "Copy fix update prompt"
            ),
            action: { [weak self] in
                if failure.attemptContext == nil {
                    self?.openUpdateLogs()
                } else {
                    self?.copyFixUpdatePrompt()
                }
                self?.windowPresenter.showUpdateSettings()
            }
        )
    }

    private func apply(_ adapterState: UpdaterAdapterState) {
        state.canCheckForUpdates = adapterState.canCheckForUpdates
        state.isPreparingUpdate = adapterState.sessionInProgress
        state.lastUpdateCheckDate = adapterState.lastUpdateCheckDate
        state.nextAutomaticUpdateCheckDate = state.checksForUpdatesWhenDashboardAppears
            && adapterState.updateCheckInterval > 0
            ? adapterState.lastUpdateCheckDate?.addingTimeInterval(adapterState.updateCheckInterval)
            : nil
        state.sessionActivity = adapterState.sessionInProgress ? adapterState.activity : nil
    }

    private func handleFoundUpdate(versionIdentifier: String, displayVersion: String) {
        let update = UpdaterState.AvailableUpdate(
            versionIdentifier: versionIdentifier,
            displayVersion: displayVersion
        )

        if isUserInitiatedUpdateCheck {
            rememberInteraction(with: update.versionIdentifier)
            state.availableUpdate = nil
        } else if state.checksForUpdatesWhenDashboardAppears && !hasInteracted(with: update.versionIdentifier) {
            state.availableUpdate = update
        } else {
            state.availableUpdate = nil
        }
    }

    private func checkForUpdateInformationIfPossible() {
        guard !adapter.state.sessionInProgress else { return }
        adapter.checkForUpdateInformation()
    }

    private func hasInteracted(with versionIdentifier: String) -> Bool {
        defaults.stringArray(forKey: DefaultsKey.interactedUpdateVersions)?
            .contains(versionIdentifier) == true
    }

    private func rememberInteraction(with versionIdentifier: String) {
        var versions = defaults.stringArray(forKey: DefaultsKey.interactedUpdateVersions) ?? []
        guard !versions.contains(versionIdentifier) else { return }
        versions.append(versionIdentifier)
        defaults.set(versions, forKey: DefaultsKey.interactedUpdateVersions)
    }

    private static func initialAutomaticCheckPreference(in defaults: UserDefaults) -> Bool {
        if let preference = defaults.object(forKey: DefaultsKey.automaticUpdateChecks) as? Bool {
            return preference
        }

        // Preserve an explicit choice made through VoiceInk's previous Sparkle-backed
        // setting. With no saved choice, keep VoiceInk's existing opt-in default.
        let preference = (defaults.object(forKey: DefaultsKey.sparkleAutomaticChecks) as? Bool) ?? true

        defaults.set(preference, forKey: DefaultsKey.automaticUpdateChecks)
        return preference
    }
}

struct CheckForUpdatesView: View {
    @ObservedObject var updaterViewModel: UpdaterViewModel

    var body: some View {
        Button("Check for Updates…", action: updaterViewModel.checkForUpdates)
            .disabled(!updaterViewModel.state.canCheckForUpdates)
    }
}
