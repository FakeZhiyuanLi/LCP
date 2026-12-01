import Foundation

/// Runs automatic backups after the library revision changes (debounced) and on a timer. A run
/// starts only when `canRun` allows it (no restore, capture or other transfer) and never overlaps
/// another run; a change during a closed gate or a running backup is remembered for later.
@MainActor
public final class SyncAutoBackupScheduler {
    private let debounce: TimeInterval
    private let interval: TimeInterval
    private let canRun: @MainActor () -> Bool
    private let run: @MainActor () async -> Void
    private var debounceTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    public private(set) var isRunning = false
    public private(set) var hasPendingRun = false

    public init(debounce: TimeInterval = 20, interval: TimeInterval = 30 * 60,
                canRun: @escaping @MainActor () -> Bool, run: @escaping @MainActor () async -> Void) {
        self.debounce = debounce; self.interval = interval; self.canRun = canRun; self.run = run
    }

    public func revisionChanged() {
        hasPendingRun = true
        debounceTask?.cancel()
        let delay = debounce
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.trigger()
        }
    }

    public func start() {
        timerTask?.cancel()
        let period = interval
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(period * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.hasPendingRun = true
                await self.trigger()
            }
        }
    }

    public func stop() {
        debounceTask?.cancel(); debounceTask = nil
        timerTask?.cancel(); timerTask = nil
    }

    /// Call when a restore, capture or transfer finishes.
    public func gateMayHaveOpened() {
        guard hasPendingRun, !isRunning else { return }
        Task { @MainActor [weak self] in await self?.trigger() }
    }

    /// Starts a run now if allowed; otherwise remembers that one is due.
    public func trigger() async {
        hasPendingRun = true
        guard !isRunning, canRun() else { return }
        isRunning = true
        hasPendingRun = false
        await run()
        isRunning = false
        if hasPendingRun { revisionChanged() }
    }
}
