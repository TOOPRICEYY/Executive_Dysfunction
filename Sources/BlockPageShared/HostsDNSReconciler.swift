import Foundation

/// Makes macOS's resolver follow a change to the managed `/etc/hosts` entries.
///
/// Seen on a real Mac: `dscacheutil -flushcache` and a HUP to mDNSResponder
/// left sites answering 127.0.0.1 for ten minutes after their entries were
/// gone, and only restarting mDNSResponder cleared them. So a change is flushed
/// first, then checked with the system resolver, and mDNSResponder is restarted
/// only when the answers are still wrong.
///
/// A restart interrupts DNS for the whole Mac for a moment. Therefore: never
/// without a change, once per change, never two within `restartSpacing`, and no
/// loop when the answer stays wrong; that is reported instead.
///
/// The caller supplies the resolver and the commands, and calls `step` about
/// once a second from one queue.
struct HostsDNSReconciler {
    enum Command: String, Equatable { case flushCache, hangUpResolver, restartResolver }

    enum State: String, Codable, Equatable {
        /// Every changed name answers as the hosts file says.
        case settled
        case settling
        /// Still wrong after a restart.
        case failed
        /// Nothing resolved after a restart; names may fail for now.
        case resolverSilent
    }

    static let loopback: Set<String> = ["127.0.0.1", "::1"]
    /// How long a flush may take to show before a restart.
    static let flushGrace: TimeInterval = 2
    static let restartGrace: TimeInterval = 10
    static let restartSpacing: TimeInterval = 30
    /// A lasting failure is only looked at again this often, without acting.
    static let failureRecheck: TimeInterval = 30

    private(set) var state: State = .settled
    /// Names still answering wrongly at the last check.
    private(set) var wrongNames: [String] = []
    private var removed: Set<String> = []
    private var added: Set<String> = []
    private var needsFlush = false
    private var flushedAt: Date?
    private var restartedForThisChange = false
    private var lastRestartAt: Date?
    private var lastFailureCheckAt: Date?

    /// Call with the managed names before and after a successful write.
    mutating func hostsChanged(from old: Set<String>, to new: Set<String>) {
        guard old != new else { return }
        removed = removed.union(old.subtracting(new)).subtracting(new)
        added = added.union(new.subtracting(old)).intersection(new)
        needsFlush = true
        restartedForThisChange = false
        state = .settling
    }

    /// On launch: names an earlier run may have left behind. Nothing is
    /// flushed or restarted unless one really answers wrongly.
    mutating func verifyReleased(_ names: Set<String>) {
        guard !names.isEmpty else { return }
        removed.formUnion(names)
        removed.subtract(added)
        if state == .settled { state = .settling }
    }

    /// `resolve` returns the addresses per name; a name that did not resolve
    /// is missing from the result, which is never taken as wrong.
    mutating func step(
        at now: Date,
        resolve: (Set<String>) -> [String: Set<String>],
        run: (Command) -> Bool
    ) {
        switch state {
        case .settled:
            return
        case .failed, .resolverSilent:
            if let last = lastFailureCheckAt, now >= last, now.timeIntervalSince(last) < Self.failureRecheck { return }
        case .settling:
            break
        }
        if needsFlush {
            needsFlush = false
            flushedAt = now
            _ = run(.flushCache)
            _ = run(.hangUpResolver)
        }
        let names = removed.union(added)
        let answers = resolve(names)
        wrongNames = names.filter { name in
            guard let addresses = answers[name], !addresses.isEmpty else { return false }
            let isLoopback = !addresses.isDisjoint(with: Self.loopback)
            return removed.contains(name) ? isLoopback : !isLoopback
        }.sorted()
        if wrongNames.isEmpty {
            // After a restart, wait until something resolves again.
            if answers.isEmpty, restartedForThisChange, let lastRestartAt {
                if now.timeIntervalSince(lastRestartAt) >= Self.restartGrace { fail(.resolverSilent, at: now) }
                return
            }
            settle()
            return
        }
        if restartedForThisChange {
            if let lastRestartAt, now.timeIntervalSince(lastRestartAt) >= Self.restartGrace { fail(.failed, at: now) }
            return
        }
        guard let flushedAt else {
            // Left behind by an earlier run: flush first, like any change.
            needsFlush = true
            return
        }
        guard now.timeIntervalSince(flushedAt) >= Self.flushGrace else { return }
        if let lastRestartAt, now >= lastRestartAt, now.timeIntervalSince(lastRestartAt) < Self.restartSpacing { return }
        restartedForThisChange = true
        lastRestartAt = now
        _ = run(.restartResolver)
    }

    private mutating func fail(_ outcome: State, at now: Date) {
        state = outcome
        lastFailureCheckAt = now
    }

    private mutating func settle() {
        state = .settled
        wrongNames = []
        removed = []
        added = []
        flushedAt = nil
        restartedForThisChange = false
        lastFailureCheckAt = nil
    }
}

/// What the installed helper says about itself, for the app. Only root can
/// write it. A helper from before build 129 writes none.
struct BlockPageHelperStatus: Codable, Equatable {
    static let currentVersion = 1
    static let fileURL = URL(fileURLWithPath: "/Library/Application Support/ExecutiveDysfunction/block-page-status.json")
    /// Present exactly when a helper was installed on this Mac.
    static let installedMarker = "/Library/LaunchDaemons/com.GabrielPrice.ExecutiveDysfunction.blockpage.plist"

    var version = BlockPageHelperStatus.currentVersion
    var processIdentifier: Int32
    var startedAt: Date
    var dns: HostsDNSReconciler.State
    var wrongNames: [String]

    enum Assessment: Equatable { case notInstalled, outdated, current(BlockPageHelperStatus) }

    static func assess(isInstalled: Bool, status: BlockPageHelperStatus?) -> Assessment {
        guard isInstalled else { return .notInstalled }
        guard let status, status.version >= currentVersion else { return .outdated }
        return .current(status)
    }

    static func current() -> Assessment {
        let status = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(BlockPageHelperStatus.self, from: $0) }
        return assess(isInstalled: FileManager.default.fileExists(atPath: installedMarker), status: status)
    }

    /// What to tell the owner, or nil. Blocking itself never depends on it.
    static func problem(_ assessment: Assessment) -> String? {
        switch assessment {
        case .notInstalled: return nil
        case .outdated:
            return "The block page helper on this Mac is from an older Holdfast. A site you open may keep showing the block page or fail to load. App updates can't replace it; run this once in Terminal: sudo /bin/bash \(updateScript)"
        case let .current(status):
            switch status.dns {
            case .settled, .settling: return nil
            case .failed:
                return "macOS keeps an old address for \(status.wrongNames.prefix(3).joined(separator: ", ")) although Holdfast refreshed its name lookups. If a site you opened doesn't load, restart this Mac."
            case .resolverSilent:
                return "This Mac isn't answering name lookups right now. Check its internet connection."
            }
        }
    }

    static let updateScript = "/Applications/Holdfast.app/Contents/Resources/update-block-page-helper.sh"
}

/// Asks the system resolver the way a browser does.
enum SystemNameLookup {
    /// Looks names up side by side and waits at most `limit`. Names that did
    /// not resolve in time are left out.
    static func addresses(for names: Set<String>, waitingUpTo limit: TimeInterval) -> [String: Set<String>] {
        final class Answers: @unchecked Sendable {
            let lock = NSLock()
            var values: [String: Set<String>] = [:]
        }
        let answers = Answers()
        let group = DispatchGroup()
        for name in names {
            group.enter()
            queue.addOperation {
                let found = lookUp(name)
                answers.lock.lock()
                if !found.isEmpty { answers.values[name] = found }
                answers.lock.unlock()
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + limit)
        answers.lock.lock(); defer { answers.lock.unlock() }
        return answers.values
    }

    /// Of `names`, those that still lead to the block page on this Mac.
    static func loopbackNames(in names: Set<String>, waitingUpTo limit: TimeInterval) -> Set<String> {
        Set(addresses(for: names, waitingUpTo: limit).filter { !$0.value.isDisjoint(with: HostsDNSReconciler.loopback) }.keys)
    }

    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.GabrielPrice.ExecutiveDysfunction.name-lookup"
        queue.maxConcurrentOperationCount = 16
        queue.qualityOfService = .userInitiated
        return queue
    }()

    static func lookUp(_ name: String, flags: Int32 = 0) -> Set<String> {
        var hints = addrinfo()
        hints.ai_flags = flags
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &result) == 0, let result else { return [] }
        defer { freeaddrinfo(result) }
        var found: Set<String> = []
        var cursor: UnsafeMutablePointer<addrinfo>? = result
        while let item = cursor {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(item.pointee.ai_addr, item.pointee.ai_addrlen, &buffer, socklen_t(buffer.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                found.insert(String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
            }
            cursor = item.pointee.ai_next
        }
        return found
    }
}
