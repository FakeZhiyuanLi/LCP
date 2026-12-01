import Foundation
import XCTest
@testable import LCPContextServices

@MainActor
final class SyncAutoBackupTests: XCTestCase {
    private func waitUntil(_ condition: @MainActor () -> Bool, timeout: TimeInterval = 2) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testRevisionChangesAreDebouncedIntoOneRun() async {
        var runs = 0
        let scheduler = SyncAutoBackupScheduler(debounce: 0.05, interval: 3_600, canRun: { true }, run: { runs += 1 })
        for _ in 0..<5 { scheduler.revisionChanged() }
        await waitUntil { runs == 1 }
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(runs, 1)
        scheduler.stop()
    }

    func testNeverRunsWhileTheGateIsClosedAndCatchesUpWhenItOpens() async {
        var runs = 0
        var open = false
        let scheduler = SyncAutoBackupScheduler(debounce: 0.01, interval: 3_600, canRun: { open }, run: { runs += 1 })
        scheduler.revisionChanged()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(runs, 0, "a restore, capture or transfer keeps backup from running")
        XCTAssertTrue(scheduler.hasPendingRun)
        open = true
        scheduler.gateMayHaveOpened()
        await waitUntil { runs == 1 }
        XCTAssertEqual(runs, 1)
        XCTAssertFalse(scheduler.hasPendingRun)
        scheduler.stop()
    }

    func testRunsNeverOverlapAndAChangeDuringARunSchedulesAnother() async {
        var runs = 0
        var active = 0
        var maximum = 0
        var scheduler: SyncAutoBackupScheduler!
        scheduler = SyncAutoBackupScheduler(debounce: 0.01, interval: 3_600, canRun: { true }, run: {
            runs += 1; active += 1; maximum = max(maximum, active)
            if runs == 1 { scheduler.revisionChanged(); await scheduler.trigger() }
            try? await Task.sleep(nanoseconds: 30_000_000)
            active -= 1
        })
        await scheduler.trigger()
        await waitUntil { runs == 2 }
        XCTAssertEqual(runs, 2)
        XCTAssertEqual(maximum, 1)
        scheduler.stop()
    }

    func testTimerRunsPeriodicallyUntilStopped() async {
        var runs = 0
        let scheduler = SyncAutoBackupScheduler(debounce: 10, interval: 0.03, canRun: { true }, run: { runs += 1 })
        scheduler.start()
        await waitUntil { runs >= 2 }
        XCTAssertGreaterThanOrEqual(runs, 2)
        scheduler.stop()
        let stopped = runs
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(runs, stopped)
    }
}
