import Foundation

/// Explicit, resolved policy: never interpret another device's app default.
struct CloudLockdownExitPolicy: Codable, Equatable {
    var severity = "passageOnly"
    var unlockDelayDays = 0
    var passageWordCount = 80
    var confirmationWindowHours = 24
    var editWindowHours = 1
}

/// The one rule set for starting a lockdown, used by the iPhone and the Mac
/// hosts alike. The renderer only displays what `snapshotOptions` advertises;
/// the host passes whatever it receives through `validate`, which refuses
/// anything outside these lists rather than clamping it.
enum LockdownSessionRules {
    enum Platform { case iOS, macOS }

    /// Every length a lockdown may be started for, in hours.
    static let durationHours = [1, 4, 12, 24, 72, 168, 720]

    /// The longest lockdown an iPhone can start. Each iOS lockdown is released
    /// by one non-repeating DeviceActivity schedule (`RuleScheduler.
    /// lockdownSchedule`), and Screen Time refuses an interval longer than a
    /// week (`DeviceActivityCenter.MonitoringError.intervalTooLong`). A longer
    /// session could not register its expiry, and the iPhone never applies a
    /// lockdown shield it cannot release on time, so 30 days is left out on
    /// iOS rather than offered and then refused.
    static let longestIOSHours = 168

    static func durationHours(for platform: Platform) -> [Int] {
        switch platform {
        case .macOS: durationHours
        case .iOS: durationHours.filter { $0 <= longestIOSHours }
        }
    }

    /// Exit locks in the renderer's vocabulary, and the saved severity of each.
    static let lockKinds: [(kind: String, severity: String)] = [
        ("passage", "passageOnly"), ("delay", "delayed"), ("checkpoints", "repeatedConfirmations")
    ]
    static let passageWordRange = 20...300
    static let delayDayRange = 0...30

    /// Without a chosen lock: one typed 80-word passage, on both platforms.
    static let defaultExitPolicy = CloudLockdownExitPolicy()

    struct Choice: Equatable {
        var hours: Int
        var exitPolicy: CloudLockdownExitPolicy
        var duration: TimeInterval { Double(hours) * 3_600 }
    }

    enum Problem: Error, Equatable {
        case duration, lock
        var message: String {
            switch self {
            case .duration: "Choose one of the offered durations."
            case .lock: "Choose a lock mode, a passage of 20 to 300 words and a delay of up to 30 days."
            }
        }
    }

    /// Checks a `startLockdown` request's hours and optional `lock` object.
    static func validate(hours: Int, lock: Any?, platform: Platform) -> Result<Choice, Problem> {
        guard durationHours(for: platform).contains(hours) else { return .failure(.duration) }
        guard let lock, !(lock is NSNull) else { return .success(Choice(hours: hours, exitPolicy: defaultExitPolicy)) }
        guard let object = lock as? [String: Any], let kind = object["kind"] as? String,
              let severity = lockKinds.first(where: { $0.kind == kind })?.severity,
              let words = wholeNumber(object["words"]), passageWordRange.contains(words),
              let delay = wholeNumber(object["delayDays"]), delayDayRange.contains(delay) else { return .failure(.lock) }
        return .success(Choice(hours: hours, exitPolicy: exitPolicy(severity: severity, words: words,
            delayDays: kind == "passage" ? 0 : delay)))
    }

    /// Whether an exit policy is one `validate` could have produced. The
    /// iPhone model re-checks this so no caller can save a weaker one.
    static func isOffered(_ policy: CloudLockdownExitPolicy) -> Bool {
        guard lockKinds.contains(where: { $0.severity == policy.severity }),
              passageWordRange.contains(policy.passageWordCount),
              delayDayRange.contains(policy.unlockDelayDays) else { return false }
        return policy == exitPolicy(severity: policy.severity, words: policy.passageWordCount,
            delayDays: policy.severity == "passageOnly" ? 0 : policy.unlockDelayDays)
    }

    private static func exitPolicy(severity: String, words: Int, delayDays: Int) -> CloudLockdownExitPolicy {
        var policy = defaultExitPolicy
        policy.severity = severity
        policy.passageWordCount = words
        policy.unlockDelayDays = delayDays
        return policy
    }

    /// A whole JSON number only: `true` or `2.5` is not a word count.
    private static func wholeNumber(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let int = number.intValue
        return Double(int) == number.doubleValue ? int : nil
    }

    /// What the snapshot advertises as `lockdownOptions`.
    static func snapshotOptions(for platform: Platform) -> [String: Any] {
        ["hours": durationHours(for: platform), "locks": lockKinds.map(\.kind)]
    }
}
