import XCTest
@testable import YAIIU

final class DatabaseQueueTests: XCTestCase {
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var _background: Bool
        private var _held = 0
        private var _started = 0

        init(background: Bool) { _background = background }

        var background: Bool {
            get { lock.withLock { _background } }
            set { lock.withLock { _background = newValue } }
        }
        var held: Int { lock.withLock { _held } }
        var started: Int { lock.withLock { _started } }

        func makeQueue() -> DatabaseQueue {
            DatabaseQueue(label: "test.database", qos: .userInitiated, isInBackground: { self.background }) {
                self.lock.withLock { self._held += 1; self._started += 1 }
                return { self.lock.withLock { self._held -= 1 } }
            }
        }
    }

    private struct Failure: Error {}

    func testBackgroundOperationsHoldAnAssertionOnlyWhileRunning() {
        let probe = Probe(background: true)
        let queue = probe.makeQueue()

        XCTAssertEqual(queue.sync { probe.held }, 1)
        XCTAssertEqual(probe.held, 0)

        XCTAssertThrowsError(try queue.sync { throw Failure() })
        XCTAssertEqual(probe.held, 0)

        let finished = expectation(description: "async operation")
        queue.async {
            XCTAssertEqual(probe.held, 1)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 5)
        queue.sync {}
        XCTAssertEqual(probe.held, 0)
    }

    func testForegroundOperationsSkipTheAssertion() {
        let probe = Probe(background: false)
        probe.makeQueue().sync {}
        XCTAssertEqual(probe.started, 0)
    }

    func testEnteringBackgroundCoversRunningAndQueuedOperations() {
        let probe = Probe(background: false)
        let queue = probe.makeQueue()
        let running = expectation(description: "first operation running")
        let release = DispatchSemaphore(value: 0)
        let drained = expectation(description: "queue drained")

        queue.async {
            running.fulfill()
            release.wait()
        }
        wait(for: [running], timeout: 5)
        queue.async { XCTAssertGreaterThanOrEqual(probe.held, 1) }

        probe.background = true
        queue.preventSuspensionUntilDrained()
        XCTAssertEqual(probe.held, 1)
        queue.async {
            // The drain has ended, so this operation needs its own assertion.
            XCTAssertEqual(probe.held, 1)
            XCTAssertEqual(probe.started, 3)
            drained.fulfill()
        }

        release.signal()
        wait(for: [drained], timeout: 5)
        queue.sync {}
        XCTAssertEqual(probe.held, 0)
    }
}
