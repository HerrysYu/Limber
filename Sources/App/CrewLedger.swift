import Foundation
import LimberCore

/// 账本在会话回调线程和主线程之间共用，写入按锁内顺序保存。
final class CrewLedger: @unchecked Sendable {
    struct Snapshot: Sendable {
        let meter: Meter
        let atLimit: Bool
    }

    private let lock = NSLock()
    private let store: AppStore
    private var meter: Meter
    private var model: BackendModel
    private var priority: Bool
    private var dailyLimit: Double

    init(store: AppStore, preferences: Preferences) {
        self.store = store
        meter = store.loadMeter()
        model = preferences.model
        priority = preferences.usesPriority
        dailyLimit = preferences.dailyLimit
        rollLocked()
    }

    func snapshot() -> Snapshot { lock.withLock { snapshotLocked() } }

    func updatePreferences(_ preferences: Preferences) {
        lock.withLock {
            model = preferences.model
            priority = preferences.usesPriority
            dailyLimit = preferences.dailyLimit
        }
    }

    func rollToToday() -> Snapshot {
        lock.withLock {
            rollLocked()
            return snapshotLocked()
        }
    }

    func add(seconds: Double, withVideo: Bool) {
        lock.withLock {
            rollLocked()
            meter.add(seconds: seconds, withVideo: withVideo)
            store.save(meter)
        }
    }

    func add(_ usage: TokenUsage) {
        lock.withLock {
            rollLocked()
            meter.add(usage, model: model, priority: priority)
            store.save(meter)
        }
    }

    private func rollLocked() {
        let old = meter
        meter.roll(to: Meter.today())
        if meter != old { store.save(meter) }
    }

    private func snapshotLocked() -> Snapshot {
        Snapshot(meter: meter, atLimit: dailyLimit > 0 && meter.dollars >= dailyLimit)
    }
}
