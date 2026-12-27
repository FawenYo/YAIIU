import UIKit
import os

/// Whether the app is in the background, readable from any thread.
final class AppRuntimeState: @unchecked Sendable {
    static let shared = AppRuntimeState()

    // The system can launch the app straight into the background, so assume
    // that until a foreground notification arrives.
    private let background = OSAllocatedUnfairLock(initialState: true)

    var isInBackground: Bool { background.withLock { $0 } }

    private init() {}

    /// Call before the app finishes launching so no transition is missed.
    func startObserving() {
        let center = NotificationCenter.default
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            center.addObserver(forName: name, object: nil, queue: nil) { [background] _ in
                background.withLock { $0 = false }
            }
        }
        center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
        ) { [background] _ in
            // Set the flag first: operations queued behind the drain protect themselves.
            background.withLock { $0 = true }
            SQLiteConnection.shared.dbQueue.preventSuspensionUntilDrained()
        }
    }

    /// Returns early when the calling task is cancelled.
    func waitUntilForeground() async {
        while isInBackground, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }
}
