import Foundation
import ManagedSettings

/// Device-local snapshots include opaque Screen Time tokens, which cannot be
/// copied between devices. No schedule or temporary allowance can release them.
struct TimedLockdownSession: Codable, Equatable, Identifiable {
    var id = UUID()
    var rules: [BlockingRule]
    var startedAt: Date
    var endsAt: Date
    var earlyExitPassage: String
    /// Nil reads legacy local sessions as their original 80-word passage gate.
    var sharedExitPolicy: CloudLockdownExitPolicy? = nil

    var exitConfiguration: LockdownConfiguration {
        let policy = sharedExitPolicy ?? CloudLockdownExitPolicy()
        var config = LockdownConfiguration()
        config.isEnabled = policy.severity != "none"
        config.unlockDelayDays = policy.severity == "passageOnly" ? 0 : max(0, policy.unlockDelayDays)
        config.repeatConfirmations = policy.severity == "repeatedConfirmations"
        config.passageWordCount = policy.passageWordCount
        config.confirmationWindowHours = max(1, policy.confirmationWindowHours)
        config.editWindowHours = max(1, policy.editWindowHours)
        return config
    }

    /// One correctly typed passage toward ending this session early, under
    /// its saved exit lock whichever device started it. Returns the request
    /// to keep and whether the session may be released now: a wait or a
    /// checkpoint still ahead records progress and releases nothing.
    func advancingExit(_ process: UnlockProcess?, at now: Date) -> (process: UnlockProcess?, releases: Bool) {
        let configuration = exitConfiguration
        var process = process
        switch Lockdown.phase(of: process, configuration: configuration, at: now) {
        case .idle, .cancelled: process = UnlockProcess(startedAt: now)
        case .confirmationDue: process?.confirmedAt.append(now)
        case .waiting, .unlocked: break
        }
        guard configuration.isEnabled else { return (process, true) }
        if case .unlocked = Lockdown.phase(of: process, configuration: configuration, at: now) { return (process, true) }
        return (process, false)
    }

    func isActive(at date: Date) -> Bool { startedAt <= date && date < endsAt }

    /// Screen Time owns the coarse wake-up; app foreground reconciliation owns
    /// the exact deadline. Round outward, never release earlier than promised.
    var monitoringInterval: DateInterval {
        let quantum: TimeInterval = 15 * 60
        let start = floor(startedAt.timeIntervalSince1970 / quantum) * quantum
        let end = max(start + quantum, ceil(endsAt.timeIntervalSince1970 / quantum) * quantum)
        return DateInterval(start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end))
    }

    /// The Device Activity monitor that wakes the extension for this
    /// session. See `LockdownMonitorChain`.
    var monitorChain: LockdownMonitorChain {
        LockdownMonitorChain(startedAt: startedAt, endsAt: endsAt, envelope: monitoringInterval)
    }

    /// Whether any of this session's snapshot or current-target stores holds a
    /// shield on this device: it was admitted here, so a missing monitor must
    /// never release it early.
    var hasAppliedShields: Bool {
        rules.contains { rule in
            EnforcementEngine.shieldIsConfigured(storeNamed: storeName(for: rule.id))
                || EnforcementEngine.shieldIsConfigured(storeNamed: ManagedSettingsStore.Name(storeName(for: rule.id).rawValue + ".current"))
        }
    }

    func storeName(for ruleID: UUID) -> ManagedSettingsStore.Name {
        ManagedSettingsStore.Name("ed.l.\(id.uuidString).\(ruleID.uuidString)")
    }

    func reconcile(at now: Date = Date()) {
        let current = SharedConfiguration.loadRules()
        for rule in rules {
            let store = ManagedSettingsStore(named: storeName(for: rule.id))
            let updatedStore = ManagedSettingsStore(named: ManagedSettingsStore.Name(storeName(for: rule.id).rawValue + ".current"))
            if isActive(at: now) {
                EnforcementEngine.apply(rule, to: store, ignoringTemporaryAllowance: true)
                if let updated = current.first(where: { $0.id == rule.id }) {
                    EnforcementEngine.apply(updated, to: updatedStore, ignoringTemporaryAllowance: true)
                } else { updatedStore.clearAllSettings() }
            } else {
                store.clearAllSettings()
                updatedStore.clearAllSettings()
            }
        }
    }

    func clear() {
        for rule in rules {
            EnforcementEngine.clear(storeNamed: storeName(for: rule.id))
            EnforcementEngine.clear(storeNamed: ManagedSettingsStore.Name(storeName(for: rule.id).rawValue + ".current"))
        }
    }

    static func expirations(_ sessions: [Self], at now: Date) -> [UUID: Date] {
        var result: [UUID: Date] = [:]
        for session in sessions where session.isActive(at: now) {
            for rule in session.rules { result[rule.id] = max(result[rule.id] ?? session.endsAt, session.endsAt) }
        }
        return result
    }
}

/// How a lockdown's release is scheduled with Screen Time, as pure date
/// arithmetic so it can be tested without a device.
///
/// Screen Time refuses a monitor interval longer than about a week
/// (`DeviceActivityCenter.MonitoringError.intervalTooLong`). A lockdown that
/// fits in one week keeps its single schedule, exactly as before chaining. A
/// longer one is enforced by a chain of segments of at most
/// `segmentLength`, all under the same monitor name, so it holds one of the
/// roughly 20 monitor slots however long it runs.
///
/// The shields are applied at the start and are never tied to a segment:
/// a segment's end only wakes the monitor extension, which re-applies the
/// shields and registers the next segment while the session is still running
/// by trusted time, and clears them only once trusted time has passed the
/// exact end. If a segment cannot be registered, nothing is cleared; the app
/// registers the missing segment the next time it reconciles. The chain fails
/// closed: a broken link can delay a release, never bring it forward.
struct LockdownMonitorChain: Equatable {
    /// The longest lockdown kept on one schedule, as every build before
    /// chaining did. 7 days plus the 15-minute envelope fits Screen Time.
    static let singleScheduleLimit: TimeInterval = 7 * 86_400
    /// Each link of a longer lockdown: a day clear of Screen Time's limit.
    static let segmentLength: TimeInterval = 6 * 86_400
    /// Screen Time's shortest interval, and the envelope's rounding.
    static let quantum: TimeInterval = 15 * 60

    var startedAt: Date
    var endsAt: Date
    /// The session's outward-rounded 15-minute envelope.
    var envelope: DateInterval

    var isChained: Bool { endsAt.timeIntervalSince(startedAt) > Self.singleScheduleLimit }

    /// Every segment, from the envelope's start, as the chain would run if
    /// each link were registered exactly at its boundary.
    var plannedSegments: [DateInterval] {
        guard isChained else { return [envelope] }
        var segments: [DateInterval] = []
        var start = envelope.start
        while start < envelope.end {
            let end = min(envelope.end, start.addingTimeInterval(Self.segmentLength))
            segments.append(DateInterval(start: start, end: end))
            start = end
        }
        return segments
    }

    /// What to register when the session starts, or when the app finds its
    /// monitor missing at `now`. Nil once the session is over. A one-week
    /// session registers its whole envelope, as before. A chained session
    /// registers the segment containing `now`, starting on its 15-minute
    /// boundary and never longer than `segmentLength`.
    func registrationSegment(at now: Date) -> DateInterval? {
        guard now < endsAt else { return nil }
        guard isChained else { return envelope }
        let flooredNow = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / Self.quantum) * Self.quantum)
        let start = max(envelope.start, flooredNow)
        let end = min(envelope.end, start.addingTimeInterval(Self.segmentLength))
        return DateInterval(start: start, end: max(end, start.addingTimeInterval(Self.quantum)))
    }

    /// What the monitor extension registers when a segment has ended (or a
    /// callback came early) while the session is still running by trusted
    /// time. Starts at the wall clock, because that is the clock Screen Time
    /// schedules by, and lasts what trusted time says is left: at least 15
    /// minutes, at most `segmentLength` for a chained session. A one-week
    /// session reschedules exactly as before chaining. Nil once trusted time
    /// has passed the exact end, which is the only point the shields lift.
    func continuationSegment(wallNow: Date, trustedNow: Date) -> DateInterval? {
        guard trustedNow < endsAt else { return nil }
        if isChained {
            let left = max(Self.quantum, envelope.end.timeIntervalSince(trustedNow))
            return DateInterval(start: wallNow, duration: min(Self.segmentLength, left))
        }
        return DateInterval(start: wallNow, duration: max(Self.quantum, endsAt.timeIntervalSince(trustedNow)))
    }

    /// What to do about a segment that could not be registered. A session
    /// whose shields are already applied keeps them; one never admitted on
    /// this device (a synced session refused for capacity, say) applies none.
    enum RegistrationFailure: Equatable { case keepShields, applyNothing }

    static func onRegistrationFailure(shieldsApplied: Bool) -> RegistrationFailure {
        shieldsApplied ? .keepShields : .applyNothing
    }
}
