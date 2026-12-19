import AppKit
import Foundation
import Testing
@testable import VoiceInk

@MainActor
@Suite(.serialized)
struct NotificationManagerTests {
    @Test
    func rapidlyReplacingToastsOfDifferentWidthsDoesNotCrash() async throws {
        let manager = NotificationManager.shared
        defer {
            manager.dismissNotification()
        }

        let wideTitle = "The fetched fork conflicts with upstream/main. Resolve the shared fork before retrying."
        let narrowTitle = "A verified VoiceInk update is ready."
        let mediumTitle = "VoiceInk could not read credentials."

        // Start from a clean state, then show toasts of differing widths in quick succession
        // across both the re-show path (mid-dismissal while the panel is still visible at the
        // previous width) and the in-place replacement path.
        manager.dismissNotification()
        try await Task.sleep(for: .milliseconds(250))

        for round in 0..<12 {
            let isEven = round.isMultiple(of: 2)
            manager.showNotification(
                title: isEven ? wideTitle : narrowTitle,
                type: isEven ? .warning : .info,
                duration: 5.0,
                actionButton: (isEven ? "Copy fix update prompt" : "View", {})
            )
            try await Task.sleep(for: .milliseconds(60))

            manager.dismissNotification()
            try await Task.sleep(for: .milliseconds(30))

            manager.showNotification(
                title: isEven ? narrowTitle : wideTitle,
                type: isEven ? .info : .warning,
                duration: 5.0,
                actionButton: (isEven ? "View" : "Copy fix update prompt", {})
            )
            try await Task.sleep(for: .milliseconds(60))
        }

        // Also exercise rapid in-place replacements without dismissing in between.
        for round in 0..<12 {
            let (title, type, action): (String, AppNotificationView.NotificationType, String?) = switch round % 3 {
            case 0: (wideTitle, .warning, "Copy fix update prompt")
            case 1: (narrowTitle, .info, "View")
            default: (mediumTitle, .success, "Open Logs")
            }
            manager.showNotification(title: title, type: type, duration: 5.0, actionButton: action.map { ($0, {}) })
            try await Task.sleep(for: .milliseconds(20))
        }

        // Wait for the final replacement to settle, verify the panel is visible and cleanly dismiss it.
        try await Task.sleep(for: .milliseconds(250))
        let toastPanel = NSApp.windows.compactMap { $0 as? NSPanel }.first(where: { $0.level == .mainMenu })
        #expect(toastPanel?.isVisible == true)

        manager.dismissNotification()
        try await Task.sleep(for: .milliseconds(250))
        #expect(toastPanel?.isVisible == false)
    }

    @Test
    func showingDifferentWidthToastsResizesPanelAndHostedView() async throws {
        let manager = NotificationManager.shared
        defer {
            manager.dismissNotification()
        }

        manager.dismissNotification()
        try await Task.sleep(for: .milliseconds(250))

        manager.showNotification(
            title: "A verified VoiceInk update is ready.",
            type: .info,
            duration: 5.0,
            actionButton: ("View", {})
        )
        try await Task.sleep(for: .milliseconds(250))

        let toastPanel = try #require(
            NSApp.windows.compactMap { $0 as? NSPanel }.first(where: { $0.level == .mainMenu })
        )
        #expect(toastPanel.isVisible)
        let narrowWidth = toastPanel.frame.width
        let narrowHostedSize = toastPanel.contentView?.subviews.first?.frame.size
        #expect(narrowHostedSize == toastPanel.contentView?.bounds.size)

        manager.dismissNotification()
        try await Task.sleep(for: .milliseconds(250))

        manager.showNotification(
            title: "The fetched fork conflicts with upstream/main. Resolve the shared fork before retrying.",
            type: .warning,
            duration: 5.0,
            actionButton: ("Copy fix update prompt", {})
        )
        try await Task.sleep(for: .milliseconds(250))

        let wideWidth = toastPanel.frame.width
        let wideHostedSize = toastPanel.contentView?.subviews.first?.frame.size
        #expect(wideWidth > narrowWidth + 100)
        #expect(wideHostedSize == toastPanel.contentView?.bounds.size)

        manager.dismissNotification()
        try await Task.sleep(for: .milliseconds(250))
        #expect(!toastPanel.isVisible)
    }
}
