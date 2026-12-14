import Foundation
import os

/// Something that weakened, or tried to weaken, enforcement from outside the
/// normal passage/delay path.
///
/// Nothing on a device the owner administers can stop every bypass. What it
/// can do is make one undeniable: this journal records each event and the Mac
/// mirrors it through iCloud, so it shows up on the iPhone too (and can be
/// shown to an accountability partner). It never participates in enforcement.
struct TamperEvent: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    /// A `TamperEventKind` raw value. Stored as a string so an older build can
    /// still read a journal that contains kinds it does not know.
    var kind: String
    var detail: String
    var at: Date
    /// Which process noticed it: "mac-filter", "mac-app" or "ios-app".
    var origin: String

    var title: String {
        TamperEventKind(rawValue: kind)?.title ?? kind
    }
}

enum TamperEventKind: String, CaseIterable, Sendable {
    case clockTamperDetected
    case clockTamperCleared
    case filterDisabledOutsideApp
    case filterReenabledAutomatically
    case tunnelConfigurationAppeared
    case tunnelApplicationBlocked
    case emergencyDisable
    case removalRequested
    case safetyDisable
    case screenTimeReset
    case localStateEdited
    case groupRemovedFromDevice
    case deviceSetupAnswered
    case protectedLedgerUnavailable
    case timeZoneChanged
    case temporaryDisable

    var title: String {
        switch self {
        case .clockTamperDetected: "System clock changed; enforcing both times"
        case .clockTamperCleared: "System clock back in agreement"
        case .filterDisabledOutsideApp: "Web filter turned off outside Holdfast"
        case .filterReenabledAutomatically: "Web filter turned back on"
        case .tunnelConfigurationAppeared: "New VPN or proxy configuration"
        case .tunnelApplicationBlocked: "VPN or proxy app blocked"
        case .emergencyDisable: "All web blocks disabled with passage"
        case .removalRequested: "Filter removal requested"
        case .safetyDisable: "Web filter turned off without a passage"
        case .screenTimeReset: "All Screen Time restrictions cleared"
        case .localStateEdited: "Holdfast's saved state was edited outside the app; ignored"
        case .groupRemovedFromDevice: "Blocking Group removed from this device"
        case .deviceSetupAnswered: "Device group setup answered"
        case .protectedLedgerUnavailable: "Protected lock storage unavailable"
        case .timeZoneChanged: "Time zone changed"
        case .temporaryDisable: "Web blocking paused; returns on its own"
        }
    }
}

final class TamperJournal: @unchecked Sendable {
    static let shared = TamperJournal()
    static let storageKey = "tamper-journal.v1"
    static let maximumEvents = 500

    private let lock = NSLock()
    private var storage: (any KeyValueLedger)?
    private var origin = "unknown"
    private var memory: [TamperEvent] = []

    /// Until installed, events are kept in memory only (tests, previews).
    func install(storage: any KeyValueLedger, origin: String) {
        lock.lock()
        self.storage = storage
        self.origin = origin
        let stored = Self.decode(storage.data(forKey: Self.storageKey))
        memory = Self.merged(stored, memory)
        lock.unlock()
    }

    @discardableResult
    func record(
        _ kind: TamperEventKind,
        detail: String = "",
        at date: Date = Date(),
        id: UUID = UUID()
    ) -> TamperEvent {
        lock.lock()
        let event = TamperEvent(id: id, kind: kind.rawValue, detail: detail, at: date, origin: origin)
        memory = Self.merged(memory, [event])
        persistLocked()
        lock.unlock()
        return event
    }

    /// Folds in events noticed elsewhere (the filter's status file, iCloud).
    /// Returns true when anything new was added.
    @discardableResult
    func merge(_ incoming: [TamperEvent]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let next = Self.merged(memory, incoming)
        guard next != memory else { return false }
        memory = next
        persistLocked()
        return true
    }

    func events() -> [TamperEvent] {
        lock.lock()
        defer { lock.unlock() }
        return memory
    }

    func reset() {
        lock.lock()
        memory = []
        storage?.removeObject(forKey: Self.storageKey)
        lock.unlock()
    }

    private func persistLocked() {
        guard let storage, let data = try? JSONEncoder().encode(memory) else { return }
        storage.set(data, forKey: Self.storageKey)
    }

    /// Oldest first, unique by id, bounded to the newest `maximumEvents`.
    static func merged(_ existing: [TamperEvent], _ incoming: [TamperEvent]) -> [TamperEvent] {
        var seen = Set<UUID>()
        let all = (existing + incoming).filter { seen.insert($0.id).inserted }
            .sorted { $0.at == $1.at ? $0.id.uuidString < $1.id.uuidString : $0.at < $1.at }
        return Array(all.suffix(maximumEvents))
    }

    static func decode(_ data: Data?) -> [TamperEvent] {
        guard let data else { return [] }
        return (try? JSONDecoder().decode([TamperEvent].self, from: data)) ?? []
    }
}

/// The journal's iCloud copy, readable on every device signed into the account.
enum TamperJournalCloudMirror {
    static let key = "holdfast.tamper-journal.v1"
    /// Key-value storage allows 1 MB per key; 200 events stay far below that.
    static let maximumEvents = 200

    static func read(from store: NSUbiquitousKeyValueStore = .default) -> [TamperEvent] {
        TamperJournal.decode(store.data(forKey: key))
    }

    /// Additive: events already mirrored by another device are kept.
    @discardableResult
    static func publish(_ events: [TamperEvent], to store: NSUbiquitousKeyValueStore = .default) -> Bool {
        let existing = read(from: store)
        let merged = Array(TamperJournal.merged(existing, events).suffix(maximumEvents))
        guard merged != existing, let data = try? JSONEncoder().encode(merged) else { return false }
        store.set(data, forKey: key)
        return true
    }
}

// MARK: - Trusted time (shared by the Mac app, the Mac filter and the iPhone)

/// A monotonic clock reading that survives sleep but not reboot.
///
/// The wall clock belongs to the administrator: moving it forward would
/// otherwise mature a pending removal instantly. `mach_continuous_time` cannot
/// be set, and `kern.bootsessionuuid` tells us whether it is comparable with
/// the reading taken when the removal was requested.
struct SystemClockReading: Codable, Equatable, Sendable {
    var bootIdentifier: String
    var continuousUptime: TimeInterval

    static func current() -> SystemClockReading {
        SystemClockReading(
            bootIdentifier: Self.bootSessionIdentifier(),
            continuousUptime: Self.continuousUptime()
        )
    }

    /// Stable for the life of a boot, and unaffected by clock changes. A
    /// `kern.boottime` reading would not do: it is expressed in wall time and
    /// moves whenever the clock is set.
    private static func bootSessionIdentifier() -> String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else {
            return ""
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else {
            return ""
        }
        return String(
            decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
    }

    /// `ProcessInfo.systemUptime` stops while the machine is asleep, which on a
    /// laptop would stall a multi-day wait indefinitely. The continuous clock
    /// keeps counting through sleep.
    private static func continuousUptime() -> TimeInterval {
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS, info.denom != 0 else { return 0 }
        let nanoseconds = Double(mach_continuous_time()) * Double(info.numer) / Double(info.denom)
        return nanoseconds / 1_000_000_000
    }
}


/// A persisted reference point for deciding what time it really is.
///
/// Rule windows and timed lockdowns are judged against the wall clock, which
/// the device owner can set. Within one boot `mach_continuous_time` cannot be
/// set and keeps counting through sleep, so wall time can be checked against
/// it. Across a reboot the continuous clock restarts; only a high-water mark
/// of time already seen survives, which catches a clock moved backwards but
/// not one moved forwards while powered off.
struct TrustedTimeAnchor: Codable, Equatable, Sendable {
    var clock: SystemClockReading
    var wall: Date
    var highWaterMark: Date
    /// Set when this anchor was placed on the lower bound after a restart
    /// because the wall clock was ahead of it and not yet confirmed by
    /// network time. Optional so anchors written by older builds decode.
    var awaitingConfirmation: Bool? = nil
}

enum TrustedClock {
    /// NTP corrections are normally sub-second; two minutes absorbs a slow
    /// sync after wake without letting a deliberate change through.
    static let tolerance: TimeInterval = 120

    /// Two network dates must agree with each other, and a network date with
    /// the wall clock, within this.
    static let networkAgreement: TimeInterval = 180

    struct Evaluation: Equatable, Sendable {
        var trustedNow: Date
        /// Trusted time differs from the wall clock (by more than the
        /// tolerance): enforcement uses both and releases only by trusted time.
        var tampered: Bool
        var anchor: TrustedTimeAnchor
        /// The wall clock is ahead of the lower bound after a restart and has
        /// not been confirmed by network time. Trusted time is the lower
        /// bound, so commitments can only run long until confirmation.
        var awaitingConfirmation: Bool = false
    }

    /// The pure decision (see the table in `evaluate`). `confirmedNetworkTime`
    /// is a network date taken at (about) `wall`, or nil.
    ///
    /// | situation | trusted time | tampered |
    /// | no anchor (first launch, fresh install) | wall | no |
    /// | same boot, wall within tolerance of anchor + uptime | wall | no |
    /// | same boot, wall off by more | anchor + uptime | yes |
    /// | new boot, wall behind lower bound | lower bound | yes |
    /// | new boot, wall within tolerance of lower bound | wall | no |
    /// | new boot, wall ahead, network confirms wall | wall | no |
    /// | new boot, wall ahead, network disagrees | max(lower bound, network) | yes |
    /// | new boot, wall ahead, no network answer | lower bound (awaiting) | yes |
    ///
    /// Lower bound after a restart = last trusted time (high-water mark) plus
    /// the continuous uptime observed since: the time this boot has been
    /// running, or, when the boot identifier cannot be read, the uptime gained
    /// since the anchor (smaller, so still a lower bound). Never wall time.
    static func evaluate(
        wall: Date,
        clock: SystemClockReading,
        anchor: TrustedTimeAnchor?,
        confirmedNetworkTime: Date? = nil,
        trustsWallAheadAfterRestart: Bool = false
    ) -> Evaluation {
        guard let anchor else {
            return Evaluation(
                trustedNow: wall,
                tampered: false,
                anchor: TrustedTimeAnchor(clock: clock, wall: wall, highWaterMark: wall)
            )
        }

        if !clock.bootIdentifier.isEmpty, clock.bootIdentifier == anchor.clock.bootIdentifier {
            // Same boot: the anchor is never moved within a boot, so a series
            // of small steps cannot walk the clock away one tolerance at a time.
            let elapsed = clock.continuousUptime - anchor.clock.continuousUptime
            let expected = anchor.wall.addingTimeInterval(elapsed)
            var tampered = abs(wall.timeIntervalSince(expected)) > tolerance
            var trusted = tampered ? expected : wall
            var next = anchor
            var awaiting = false
            if tampered, anchor.awaitingConfirmation == true, wall > expected {
                // Still waiting on network time from the restart.
                if let network = confirmedNetworkTime, abs(network.timeIntervalSince(wall)) <= networkAgreement {
                    next = TrustedTimeAnchor(clock: clock, wall: wall, highWaterMark: max(anchor.highWaterMark, wall))
                    return Evaluation(trustedNow: wall, tampered: false, anchor: next)
                }
                awaiting = true
            }
            if tampered, let network = confirmedNetworkTime, network > expected.addingTimeInterval(tolerance),
               abs(network.timeIntervalSince(wall)) > networkAgreement {
                // Network time may move trusted time forward, never back.
                trusted = network
                next = TrustedTimeAnchor(clock: clock, wall: network, highWaterMark: max(anchor.highWaterMark, network))
                tampered = abs(wall.timeIntervalSince(network)) > tolerance
                return Evaluation(trustedNow: trusted, tampered: tampered, anchor: next)
            }
            if !tampered { next.awaitingConfirmation = nil }
            next.highWaterMark = max(anchor.highWaterMark, trusted)
            return Evaluation(trustedNow: trusted, tampered: tampered, anchor: next, awaitingConfirmation: awaiting)
        }

        let observed: TimeInterval
        if clock.bootIdentifier.isEmpty, clock.continuousUptime >= anchor.clock.continuousUptime {
            observed = clock.continuousUptime - anchor.clock.continuousUptime
        } else {
            observed = max(0, clock.continuousUptime)
        }
        let lower = anchor.highWaterMark.addingTimeInterval(observed)
        func anchored(_ trusted: Date, awaiting: Bool = false) -> TrustedTimeAnchor {
            TrustedTimeAnchor(clock: clock, wall: trusted, highWaterMark: max(anchor.highWaterMark, trusted),
                              awaitingConfirmation: awaiting ? true : nil)
        }
        if wall < lower.addingTimeInterval(-tolerance) {
            return Evaluation(trustedNow: lower, tampered: true, anchor: anchored(lower))
        }
        if wall <= lower.addingTimeInterval(tolerance) {
            return Evaluation(trustedNow: wall, tampered: false, anchor: anchored(wall))
        }
        if trustsWallAheadAfterRestart {
            // The web filter: it can never ask network time, and holding it on
            // the lower bound would make it enforce schedules shifted by every
            // power-off until the next restart. It keeps the earlier rule.
            return Evaluation(trustedNow: wall, tampered: false, anchor: anchored(wall))
        }
        if let network = confirmedNetworkTime {
            if abs(network.timeIntervalSince(wall)) <= networkAgreement {
                return Evaluation(trustedNow: wall, tampered: false, anchor: anchored(wall))
            }
            let trusted = max(lower, network)
            return Evaluation(trustedNow: trusted, tampered: abs(wall.timeIntervalSince(trusted)) > tolerance,
                              anchor: anchored(trusted))
        }
        return Evaluation(trustedNow: lower, tampered: true, anchor: anchored(lower, awaiting: true),
                          awaitingConfirmation: true)
    }
}

/// Network time for confirming a wall clock that is ahead of trusted time.
///
/// App-side only (never the web filter or the Screen Time extensions).
/// Asynchronous, never on the main thread's critical path, and it sends no
/// user data: an ephemeral-session HEAD request with no cookies to two Apple
/// HTTPS hosts, reading each response's `Date` header.
enum NetworkTimeConfirmation {
    static let hosts = [URL(string: "https://www.apple.com/")!, URL(string: "https://www.icloud.com/")!]

    /// The agreed network time, or nil unless every date is present and they
    /// agree within `TrustedClock.networkAgreement`.
    static func agreedTime(_ dates: [Date?]) -> Date? {
        let values = dates.compactMap { $0 }
        guard values.count == dates.count, values.count >= 2,
              let first = values.min(), let last = values.max(),
              last.timeIntervalSince(first) <= TrustedClock.networkAgreement else { return nil }
        return Date(timeIntervalSince1970: values.map(\.timeIntervalSince1970).reduce(0, +) / Double(values.count))
    }

    static func parseHTTPDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }

    /// Each date is corrected to the wall clock at the end of the requests,
    /// using the local elapsed time, so both describe the same instant.
    static func fetch() async -> (network: Date, wall: Date)? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        var dates: [Date?] = []
        for host in hosts {
            var request = URLRequest(url: host)
            request.httpMethod = "HEAD"
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let started = Date()
            guard let (_, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse,
                  let header = http.value(forHTTPHeaderField: "Date"),
                  let date = parseHTTPDate(header) else { return nil }
            // The header is whole seconds near the middle of the exchange.
            dates.append(date.addingTimeInterval(Date().timeIntervalSince(started) / 2))
        }
        let end = Date()
        guard let agreed = agreedTime(dates) else { return nil }
        return (agreed, end)
    }
}

/// Process-wide guard installed only by the web filter.
///
/// When the wall clock disagrees with trusted time, policy evaluation checks
/// both instants and enforces the union: a rule or lockdown active at either
/// time is active. Tampering therefore makes enforcement stricter, never
/// looser, and a legitimate correction the guard mistakes for tampering can
/// only over-block until the next reboot. Outside the filter nothing is
/// installed and evaluation is unchanged.
final class ClockTamperGuard: @unchecked Sendable {
    static let shared = ClockTamperGuard()

    private let lock = NSLock()
    private var defaults: (any KeyValueLedger)?
    private var anchor: TrustedTimeAnchor?
    private var offset: TimeInterval = 0
    private var lastEvaluation = Date.distantPast
    private var lastPersist = Date.distantPast
    private var wasTampered = false
    private var awaiting = false
    private var trustsWallAheadAfterRestart = false
    private var lastConfirmationAttempt = Date.distantPast
    private let logger = Logger(
        subsystem: "com.GabrielPrice.ExecutiveDysfunction.WebFilter",
        category: "clock-guard"
    )

    static let anchorKey = "clock-guard.anchor.v1"

    /// The filter runs as root, so its defaults domain is not writable by the
    /// signed-in user. The app installs it over the protected ledger so that
    /// unlock waits use the same notion of time.
    /// `trustsWallAheadAfterRestart`: the web filter only (see
    /// `TrustedClock.evaluate`). The apps use the lower bound.
    func install(defaults: any KeyValueLedger = UserDefaults.standard, trustsWallAheadAfterRestart: Bool = false) {
        lock.lock()
        self.defaults = defaults
        self.trustsWallAheadAfterRestart = trustsWallAheadAfterRestart
        anchor = defaults.data(forKey: Self.anchorKey).flatMap {
            try? JSONDecoder().decode(TrustedTimeAnchor.self, from: $0)
        }
        lastEvaluation = .distantPast
        lock.unlock()
        refresh(wall: Date(), clock: .current(), force: true)
    }

    /// Installs only when no ledger has been configured yet (e.g. inside iOS extensions).
    func installIfNeeded(defaults: any KeyValueLedger) {
        lock.lock()
        let needsInstall = self.defaults == nil
        lock.unlock()
        if needsInstall { install(defaults: defaults) }
    }

    /// The earlier of wall time and trusted time: the right clock for timing a
    /// wait, since neither direction of clock change can shorten it.
    func conservativeNow(wall: Date = Date()) -> Date {
        guard let trusted = alternateDate(for: wall) else { return wall }
        return min(wall, trusted)
    }

    var isTampered: Bool {
        lock.lock(); defer { lock.unlock() }
        return offset != 0
    }

    /// The instant, in trusted time, that corresponds to `date` on the wall
    /// clock, or nil when the two agree or the guard is not installed.
    func alternateDate(for date: Date) -> Date? {
        lock.lock()
        let installed = defaults != nil
        let stale = Date().timeIntervalSince(lastEvaluation) >= 1
        lock.unlock()
        guard installed else {
            lock.lock(); defer { lock.unlock() }
            return offset == 0 ? nil : date.addingTimeInterval(offset)
        }
        if stale { refresh(wall: Date(), clock: .current(), force: false) }
        lock.lock(); defer { lock.unlock() }
        return offset == 0 ? nil : date.addingTimeInterval(offset)
    }

    /// True while trusted time is held on the lower bound after a restart,
    /// waiting for network time to confirm a wall clock that is ahead.
    var isAwaitingNetworkConfirmation: Bool {
        lock.lock(); defer { lock.unlock() }
        return awaiting
    }

    /// How far behind the wall clock trusted time is (0 when they agree).
    var secondsBehindWall: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return max(0, -offset)
    }

    /// The boot identifier this process read; empty when the system would
    /// not give one (then every launch is judged as a possible new boot).
    var bootIdentifier: String { SystemClockReading.current().bootIdentifier }

    /// Apps only: confirms a wall clock that is ahead of the lower bound
    /// against network time, in the background, at most every five minutes.
    /// Does nothing while wall and trusted time agree.
    func confirmWithNetworkTimeIfNeeded(now: Date = Date()) {
        lock.lock()
        let due = awaiting && now.timeIntervalSince(lastConfirmationAttempt) >= 300
        if due { lastConfirmationAttempt = now }
        lock.unlock()
        guard due else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let result = await NetworkTimeConfirmation.fetch() else { return }
            self?.applyNetworkTime(result.network, measuredAt: result.wall)
        }
    }

    func applyNetworkTime(_ network: Date, measuredAt wallAtMeasure: Date, wall: Date = Date(), clock: SystemClockReading = .current()) {
        let corrected = network.addingTimeInterval(wall.timeIntervalSince(wallAtMeasure))
        refresh(wall: wall, clock: clock, force: true, confirmedNetworkTime: corrected)
    }

    func refresh(wall: Date, clock: SystemClockReading, force: Bool, confirmedNetworkTime: Date? = nil) {
        lock.lock()
        let evaluation = TrustedClock.evaluate(wall: wall, clock: clock, anchor: anchor, confirmedNetworkTime: confirmedNetworkTime,
                                               trustsWallAheadAfterRestart: trustsWallAheadAfterRestart)
        anchor = evaluation.anchor
        let wasAwaiting = awaiting
        awaiting = evaluation.awaitingConfirmation
        offset = evaluation.tampered ? evaluation.trustedNow.timeIntervalSince(wall) : 0
        lastEvaluation = wall
        let transition = evaluation.tampered != wasTampered
        wasTampered = evaluation.tampered
        let shouldPersist = force || transition || wall.timeIntervalSince(lastPersist) >= 60
            || wall < lastPersist
        if shouldPersist { lastPersist = wall }
        let defaults = defaults
        let offset = offset
        lock.unlock()

        if shouldPersist, let defaults, let data = try? JSONEncoder().encode(evaluation.anchor) {
            defaults.set(data, forKey: Self.anchorKey)
        }
        if transition {
            if evaluation.tampered {
                logger.fault("clock_tamper_detected offset_seconds=\(Int(offset), privacy: .public) action=enforce-union awaiting_network=\(evaluation.awaitingConfirmation, privacy: .public)")
            } else {
                logger.notice("clock_tamper_cleared")
            }
            TamperJournal.shared.record(
                evaluation.tampered ? .clockTamperDetected : .clockTamperCleared,
                detail: "offset_seconds=\(Int(offset))"
                    + (evaluation.awaitingConfirmation ? " clock ahead after restart; using the lower bound until network time confirms" : "")
                    + (wasAwaiting && !evaluation.tampered ? " confirmed by network time" : ""),
                at: evaluation.trustedNow
            )
        }
    }

    /// Tests only: pretend trusted time is `offset` seconds from the wall.
    func setOffsetForTesting(_ offset: TimeInterval) {
        lock.lock()
        self.offset = offset
        defaults = nil
        lock.unlock()
    }
}

/// The clock retreat lifecycles and compiled-rule defaults are judged by.
/// Each app points it at `ClockTamperGuard.shared.conservativeNow()` once the
/// guard is installed; until then (tests, previews, extensions) it is wall time.
enum CloudTrustedTime {
    nonisolated(unsafe) static var provider: () -> Date = { Date() }
    static func now() -> Date { provider() }
}
