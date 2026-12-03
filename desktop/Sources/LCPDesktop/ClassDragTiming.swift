import AppKit
import Foundation
import os
import SwiftUI

/// Build 127: timings for dragging a class in the sidebar, in the unified log at the info level.
/// Only fixed event names, durations in milliseconds and counts are logged — never a class name,
/// ID, title or path. The API takes an `Event` and numbers only, so nothing else can be passed.
///
///     log show --last 10m --info --style compact --predicate 'subsystem == "org.lcp.Desktop" AND category == "drag"'
enum ClassDragLog {
    static let subsystem = "org.lcp.Desktop"
    static let category = "drag"
    private static let logger = Logger(subsystem: subsystem, category: category)

    enum Event: String, CaseIterable {
        case dragStarted = "drag start"
        case dropEntered = "performDrop entered"
        case dropReturned = "performDrop returned"
        case dropRefused = "performDrop refused"
        case mouseUp = "mouse-up seen by watcher"
        case sessionEnded = "drag session ended"
        case orderApplied = "optimistic order applied"
        case orderRendered = "order update rendered"
        case saveStarted = "order save started"
        case saveFinished = "order save finished"
        case saveFailed = "order save failed"
    }

    /// How the drag session ended (macOS 26 and later report it), as a fixed word.
    enum Operation: String, CaseIterable {
        case move, copy, cancel, forbidden, delete, alias, other
    }

    /// The text of one log line. Tests check every format.
    static func message(_ event: Event, ms: Double? = nil, cpuMs: Double? = nil, count: Int? = nil, operation: Operation? = nil, trigger: Trigger? = nil) -> String {
        var parts = [event.rawValue]
        if let ms { parts.append(String(format: "%.1f ms", ms)) }
        if let cpuMs { parts.append(String(format: "main thread cpu %.1f ms", cpuMs)) }
        if let count { parts.append("count \(count)") }
        if let operation { parts.append("operation \(operation.rawValue)") }
        if let trigger { parts.append("after \(trigger.rawValue)") }
        return parts.joined(separator: ", ")
    }

    /// What started applying a dropped order.
    enum Trigger: String, CaseIterable {
        case sessionEnd = "session end"
        case fallback = "fallback timer"
        case quit = "quit"
    }

    /// Tests only: receives each line as well.
    nonisolated(unsafe) static var observer: ((String) -> Void)?

    static func log(_ event: Event, ms: Double? = nil, cpuMs: Double? = nil, count: Int? = nil, operation: Operation? = nil, trigger: Trigger? = nil) {
        let text = message(event, ms: ms, cpuMs: cpuMs, count: count, operation: operation, trigger: trigger)
        logger.info("\(text, privacy: .public)")
        observer?(text)
    }

    static func now() -> CFTimeInterval { CACurrentMediaTime() }
    static func ms(since start: CFTimeInterval) -> Double { (CACurrentMediaTime() - start) * 1000 }
    /// CPU time used by the calling thread, in milliseconds: busy work, not waiting.
    static func threadCPU() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000 }
}

/// Runs a block once the main run loop finishes its current turn: after SwiftUI's update and Core
/// Animation's commit for any change made before, just before the loop sleeps or turns again.
@MainActor
enum RenderTick {
    static func afterCommit(_ body: @escaping @MainActor () -> Void) {
        let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, false, CFIndex.max) { observer, _ in
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
            MainActor.assumeIsolated { body() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    static func afterCommit() async {
        await withCheckedContinuation { continuation in afterCommit { continuation.resume() } }
    }
}

/// The class row as a drag source (build 127). On macOS 26 and later SwiftUI lets the source
/// allow Move within LCP (by default it allows only Copy, so a Move drop doesn't match what the
/// source offers) and reports the session's real end. Earlier systems keep Copy, and the drop
/// proposes Copy to match.
struct ClassRowDragSource: ViewModifier {
    let ended: (ClassDragLog.Operation) -> Void

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .dragConfiguration(DragConfiguration(operationsWithinApp: .init(allowMove: true),
                                                     operationsOutsideApp: .init(allowMove: false)))
                .onDragSessionUpdated { session in
                    if case .ended(let operation) = session.phase { ended(Self.operation(operation)) }
                }
        } else {
            content
        }
    }

    static func operation(_ operation: DropOperation) -> ClassDragLog.Operation {
        switch operation {
        case .move: .move
        case .copy: .copy
        case .cancel: .cancel
        case .forbidden: .forbidden
        default: .other
        }
    }

    /// What the sidebar's drop target proposes for an accepted drop: an operation the source allows.
    static var acceptedOperation: DropOperation {
        if #available(macOS 26.0, *) { return .move }
        return .copy
    }

    /// Whether the session's end is reported (macOS 26 and later).
    static var reportsSessionEnd: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }
}
