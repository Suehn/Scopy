import XCTest

@testable import ScopyKit

@MainActor
final class AsyncPermitPoolTests: XCTestCase {
    func testBoundedPendingQueueRejectsExcessWaiterWithoutConsumingPermit() async throws {
        let pool = AsyncPermitPool(limit: 1, maxPending: 1)

        let firstGranted = await pool.acquire()
        XCTAssertTrue(firstGranted)
        let queued = Task { await pool.acquire() }
        await waitForCondition { await pool.queuedWaiterCount() == 1 }

        let excess = Task { await pool.acquire() }
        let rejected = expectation(description: "A full queue rejects without waiting for release")
        let observer = Task {
            let granted = await excess.value
            XCTAssertFalse(granted)
            rejected.fulfill()
        }
        await fulfillment(of: [rejected], timeout: 2)
        excess.cancel()
        await observer.value

        await pool.release()
        let queuedGranted = await queued.value
        XCTAssertTrue(queuedGranted)
        await pool.release()

        let reacquired = await pool.acquire()
        XCTAssertTrue(reacquired)
        await pool.release()
    }

    func testAlreadyCancelledTaskDoesNotConsumeImmediatePermit() async {
        let pool = AsyncPermitPool(limit: 1)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await pool.acquire()
        }

        let cancelledGranted = await cancelled.value
        XCTAssertFalse(cancelledGranted)
        let acquired = await pool.acquire()
        XCTAssertTrue(acquired)
        await pool.release()
    }

    func testCancellationAfterQueuedGrantReturnsPermitToNextCaller() async {
        let grantGate = TestGate()
        let pool = AsyncPermitPool(
            limit: 1,
            afterQueuedGrant: { await grantGate.wait() }
        )
        let firstGranted = await pool.acquire()
        XCTAssertTrue(firstGranted)

        let waiter = Task { await pool.acquire() }
        await waitForCondition { await pool.queuedWaiterCount() == 1 }

        await pool.release()
        await grantGate.waitForEntry()
        waiter.cancel()
        grantGate.open()

        let cancelledGrant = await waiter.value
        XCTAssertFalse(cancelledGrant)
        let reacquired = await pool.acquire()
        XCTAssertTrue(reacquired)
        await pool.release()
    }

    func testCancelledNonOwnerDoesNotReleaseActiveCallersPermit() async {
        let pool = AsyncPermitPool(limit: 1)
        let ownerGranted = await pool.acquire()
        XCTAssertTrue(ownerGranted)

        let cancelledCaller = Task { await pool.acquire() }
        await waitForCondition { await pool.queuedWaiterCount() == 1 }
        cancelledCaller.cancel()

        let cancelledGranted = await cancelledCaller.value
        XCTAssertFalse(cancelledGranted)
        let afterCancellation = await pool.snapshot()
        XCTAssertEqual(afterCancellation.activeCount, 1)
        XCTAssertEqual(afterCancellation.queuedCount, 0)

        let nextCaller = Task { await pool.acquire() }
        await waitForCondition { await pool.queuedWaiterCount() == 1 }
        let whileOwnerActive = await pool.snapshot()
        XCTAssertEqual(whileOwnerActive.activeCount, 1)
        XCTAssertEqual(whileOwnerActive.queuedCount, 1)

        await pool.release()
        let nextGranted = await nextCaller.value
        XCTAssertTrue(nextGranted)
        await pool.release()
        let drained = await pool.snapshot()
        XCTAssertEqual(drained.activeCount, 0)
        XCTAssertEqual(drained.queuedCount, 0)
    }
}
