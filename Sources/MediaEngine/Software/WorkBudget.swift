import Foundation
import Synchronization

/// How much work the engine's own player may do beyond showing the pictures (the app's Jira EGA-162): a phone that is hot slows itself
/// down, and a long film decoded in software then drops pictures. Extras go first, what the eye misses least before the rest.
enum WorkBudget: Int, Sendable, Comparable {
    /// Everything.
    case full
    /// Enhanced Quality rests: the device is hot (`serious`), or the person asked it to save power.
    case eased
    /// Deinterlacing rests too, although moving edges then show combing: the device is about to slow down hard (`critical`).
    case least

    static func < (one: WorkBudget, other: WorkBudget) -> Bool { one.rawValue < other.rawValue }

    init(heat: ProcessInfo.ThermalState, savesPower: Bool) {
        switch heat {
        case .critical: self = .least
        case .serious: self = .eased
        case .nominal, .fair: self = savesPower ? .eased : .full
        @unknown default: self = .eased
        }
    }

    /// The device's now.
    static func ofDevice() -> WorkBudget {
        WorkBudget(heat: ProcessInfo.processInfo.thermalState, savesPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }
}

/// The budget as a loop that runs for every picture asks for it: the device is looked at once every two seconds, not 60 times in one.
final class WorkBudgetGauge: Sendable {
    private let read: @Sendable () -> WorkBudget
    private let every: Duration
    private let last = Mutex<(budget: WorkBudget, at: ContinuousClock.Instant)?>(nil)

    init(every: Duration = .seconds(2), read: @escaping @Sendable () -> WorkBudget = WorkBudget.ofDevice) {
        self.every = every
        self.read = read
    }

    /// The budget, and whether it is another one than the last time (for the log).
    func now(_ clock: ContinuousClock.Instant = .now) -> (budget: WorkBudget, changed: Bool) {
        last.withLock { last in
            if let last, clock - last.at < every { return (last.budget, false) }
            let budget = read()
            defer { last = (budget, clock) }
            return (budget, budget != (last?.budget ?? .full))
        }
    }
}
