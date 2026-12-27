import UIKit
import os

/// Serial queue for the database in the app group container. iOS kills an app
/// (0xDEAD10CC) that is suspended while it holds a lock on a shared file, so
/// background work here runs under a background task assertion.
final class DatabaseQueue: @unchecked Sendable {
    /// Starts an assertion and returns the closure that ends it.
    typealias BeginAssertion = () -> () -> Void

    private let queue: DispatchQueue
    private let isInBackground: () -> Bool
    private let beginAssertion: BeginAssertion

    init(
        label: String,
        qos: DispatchQoS,
        isInBackground: @escaping () -> Bool = { AppRuntimeState.shared.isInBackground },
        beginAssertion: @escaping BeginAssertion = DatabaseQueue.beginBackgroundTask
    ) {
        queue = DispatchQueue(label: label, qos: qos)
        self.isInBackground = isInBackground
        self.beginAssertion = beginAssertion
    }

    func sync<T>(_ work: () throws -> T) rethrows -> T {
        try queue.sync { try run(work) }
    }

    func async(_ work: @escaping () -> Void) {
        queue.async { self.run(work) }
    }

    /// Covers operations that started in the foreground without an assertion.
    func preventSuspensionUntilDrained() {
        let endAssertion = beginAssertion()
        queue.async(execute: endAssertion)
    }

    private func run<T>(_ work: () throws -> T) rethrows -> T {
        // Checked when the operation starts, not when it is queued.
        guard isInBackground() else { return try work() }
        let endAssertion = beginAssertion()
        defer { endAssertion() }
        return try work()
    }

    private static func beginBackgroundTask() -> () -> Void {
        let identifier = OSAllocatedUnfairLock(initialState: UIBackgroundTaskIdentifier.invalid)
        let end = {
            let current = identifier.withLock { value in
                defer { value = .invalid }
                return value
            }
            if current != .invalid { UIApplication.shared.endBackgroundTask(current) }
        }
        let started = UIApplication.shared.beginBackgroundTask(withName: "Database", expirationHandler: end)
        identifier.withLock { $0 = started }
        return end
    }
}
