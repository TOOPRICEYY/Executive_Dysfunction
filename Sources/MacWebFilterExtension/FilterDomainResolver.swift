import Darwin
import Foundation

/// Looks up the public addresses of blocked domains without holding up the
/// rules. Lookups used to run one after another before a changed plan was
/// installed; a slow resolver once delayed a change by 15 seconds. Here they
/// run side by side, the caller waits only briefly, and answers that arrive
/// later are kept and reported through `takeLateArrivals`.
final class FilterDomainResolver: @unchecked Sendable {
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.GabrielPrice.ExecutiveDysfunction.filter-dns"
        queue.maxConcurrentOperationCount = 12
        queue.qualityOfService = .utility
        return queue
    }()
    private static let maximumRememberedPerDomain = 64
    private let lock = NSLock()
    private var remembered: [String: Set<String>] = [:]
    private var inFlight: Set<String> = []
    private var answeredAt: [String: Date] = [:]
    /// Late answers lead to another `resolve`; without this, a site whose
    /// addresses rotate would have the rules installed again every second.
    private static let repeatAfter: TimeInterval = 20
    private var hasLateArrivals = false

    /// Everything known for the domains of `plan`, after waiting at most
    /// `limit` for lookups still running.
    func resolve(_ plan: MacFilterInterceptionPlan, waitingUpTo limit: TimeInterval) -> MacFilterDomainAddressResolution {
        let group = DispatchGroup()
        for domain in plan.retryGuardResolutionDomainSuffixes {
            lock.lock()
            let isRecent = answeredAt[domain].map { abs($0.timeIntervalSinceNow) < Self.repeatAfter } ?? false
            // A hung lookup is not repeated while it hangs.
            let starts = !isRecent && inFlight.insert(domain).inserted
            lock.unlock()
            guard starts else { continue }
            group.enter()
            queue.addOperation { [self] in
                record(Self.lookUp(domain), for: domain)
                group.leave()
            }
        }
        if limit > 0 { _ = group.wait(timeout: .now() + limit) }
        return known(for: plan)
    }

    func known(for plan: MacFilterInterceptionPlan) -> MacFilterDomainAddressResolution {
        lock.lock(); defer { lock.unlock() }
        hasLateArrivals = false
        return MacFilterDomainAddressResolution(addressesByDomainSuffix: remembered).restricted(to: plan)
    }

    func remember(_ resolution: MacFilterDomainAddressResolution) {
        lock.lock(); defer { lock.unlock() }
        for (domain, addresses) in resolution.addressesByDomainSuffix { mergeLocked(addresses, for: domain) }
    }

    /// True once after new addresses arrived that no caller has seen.
    func takeLateArrivals() -> Bool {
        lock.lock(); defer { lock.unlock() }
        defer { hasLateArrivals = false }
        return hasLateArrivals
    }

    private func record(_ addresses: Set<String>, for domain: String) {
        lock.lock(); defer { lock.unlock() }
        inFlight.remove(domain)
        if !addresses.isEmpty { answeredAt[domain] = Date() }
        if mergeLocked(addresses, for: domain) { hasLateArrivals = true }
    }

    /// Keeps earlier addresses beside new ones: while a site is blocked its
    /// lookups can fail or be partial, and that must not drop its guards.
    @discardableResult
    private func mergeLocked(_ addresses: Set<String>, for domain: String) -> Bool {
        guard !addresses.isEmpty else { return false }
        let before = remembered[domain] ?? []
        let union = before.union(addresses)
        let next = union.count > Self.maximumRememberedPerDomain ? addresses : union
        remembered[domain] = next
        return next != before
    }

    private static func lookUp(_ domain: String) -> Set<String> {
        Set(SystemNameLookup.lookUp(domain, flags: AI_ADDRCONFIG).map { $0.lowercased() }
            .filter(MacFilterInterceptionPlan.shouldCorrelateResolvedAddress))
    }
}
