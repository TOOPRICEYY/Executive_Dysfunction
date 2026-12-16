import Foundation

/// Turns the filter back on when a delivery left it off.
///
/// Every full delivery first saves the filter preference as disabled, then
/// waits for macOS and saves it enabled. If a step in between never finished
/// (macOS did not confirm the activation, a check gave up, a callback was
/// lost), nothing tried again and web blocking stayed off until the next
/// launch. This notices that and starts the sequence again, at growing
/// intervals, for as long as blocking is wanted.
///
/// It never acts against the owner: a pause, a removal, a reset and the safety
/// latch all mean blocking is not wanted now. A filter switched off in System
/// Settings has its own rule (`ExternalFilterToggleGate`).
struct MacFilterOffRecovery: Equatable {
    struct Observation: Equatable {
        /// False during any pause, removal, reset or safety latch.
        var wantsEnabled: Bool
        /// An update or downgrade hold, or macOS waiting for approval: each
        /// has its own recovery or needs the owner.
        var isHeldOrAwaitingApproval = false
        var transitionInProgress = false
        var mutationInFlight = false
        var heartbeatIsFresh: Bool
        /// The controller finished a delivery and saw the filter ready.
        var reachedActive: Bool
        /// Nil when the preference could not be read.
        var preferenceEnabled: Bool?
    }

    enum Action: Equatable {
        case none
        /// The filter is running again (or is not wanted): drop the notice.
        case clear
        case restart
    }

    static let retryDelays: [TimeInterval] = [0, 60, 120, 300, 600]

    private(set) var attempts = 0
    private(set) var lastAttemptAt: Date?

    /// Whether it is worth reading the preference at all.
    static func needsPreference(_ observation: Observation) -> Bool {
        observation.wantsEnabled && !observation.isHeldOrAwaitingApproval && !observation.transitionInProgress
            && !observation.mutationInFlight && !observation.heartbeatIsFresh && !observation.reachedActive
    }

    mutating func decide(_ observation: Observation, at now: Date) -> Action {
        if observation.heartbeatIsFresh || !observation.wantsEnabled {
            self = MacFilterOffRecovery()
            return .clear
        }
        // Enabled or disabled, a filter that never became ready after its
        // delivery is not going to without another one. An unreadable
        // preference proves nothing.
        guard Self.needsPreference(observation), observation.preferenceEnabled != nil else { return .none }
        let delay = Self.retryDelays[min(attempts, Self.retryDelays.count - 1)]
        if let lastAttemptAt, now >= lastAttemptAt, now.timeIntervalSince(lastAttemptAt) < delay { return .none }
        attempts += 1
        lastAttemptAt = now
        return .restart
    }

    static func notice(preferenceEnabled: Bool) -> String {
        preferenceEnabled
            ? "The web filter hasn't started, so websites may not be blocked right now. Holdfast keeps trying to start it."
            : "Web blocking is off right now: the web filter was stopped for an update of its rules and did not start again. Holdfast keeps trying to turn it back on."
    }
}
