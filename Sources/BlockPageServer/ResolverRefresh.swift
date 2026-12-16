import Foundation

/// Runs `HostsDNSReconciler` on its own queue, so a slow lookup never holds up
/// the hosts file. Only this root helper runs the commands. They are fixed,
/// with absolute paths, and take nothing from any caller.
final class ResolverRefresh: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.GabrielPrice.ExecutiveDysfunction.blockpage.resolver")
    private let startedAt = Date()
    // Confined to `queue`.
    private var reconciler = HostsDNSReconciler()
    private var lastWritten: BlockPageHelperStatus?
    private var timer: DispatchSourceTimer?

    private static func command(_ command: HostsDNSReconciler.Command) -> (String, [String]) {
        switch command {
        case .flushCache: ("/usr/bin/dscacheutil", ["-flushcache"])
        case .hangUpResolver: ("/usr/bin/killall", ["-HUP", "mDNSResponder"])
        // launchd starts it again at once.
        case .restartResolver: ("/usr/bin/killall", ["mDNSResponder"])
        }
    }

    func start(verifying names: Set<String>) {
        queue.async { [self] in
            reconciler.verifyReleased(names)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 0.5, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.step() }
            self.timer = timer
            timer.resume()
        }
    }

    func hostsChanged(from old: Set<String>, to new: Set<String>) {
        queue.async { [self] in
            reconciler.hostsChanged(from: old, to: new)
            step()
        }
    }

    /// On exit, when there is no time left to check: flush only.
    static func flushNow() {
        _ = run(.flushCache)
        _ = run(.hangUpResolver)
    }

    private func step() {
        reconciler.step(
            at: Date(),
            resolve: { SystemNameLookup.addresses(for: $0, waitingUpTo: 3) },
            run: Self.run
        )
        publish()
    }

    private func publish() {
        let status = BlockPageHelperStatus(processIdentifier: getpid(), startedAt: startedAt,
                                           dns: reconciler.state, wrongNames: reconciler.wrongNames)
        guard status != lastWritten else { return }
        if status.dns != lastWritten?.dns {
            log("resolver state=\(status.dns.rawValue) wrong=\(status.wrongNames.count)")
        }
        do {
            try JSONEncoder().encode(status).write(to: BlockPageHelperStatus.fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: BlockPageHelperStatus.fileURL.path)
            lastWritten = status
        } catch {
            log("status write failed: \(error.localizedDescription)")
        }
    }

    private static func run(_ command: HostsDNSReconciler.Command) -> Bool {
        let (path, arguments) = Self.command(command)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = [:]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch {
            log("command failed to start name=\(command.rawValue)")
            return false
        }
        guard finished.wait(timeout: .now() + 2) == .success else {
            process.terminate()
            log("command timed out name=\(command.rawValue)")
            return false
        }
        log("command name=\(command.rawValue) status=\(process.terminationStatus)")
        return process.terminationStatus == 0
    }

    private static func log(_ text: String) {
        FileHandle.standardError.write(Data("blockpage: \(text)\n".utf8))
    }
    private func log(_ text: String) { Self.log(text) }
}
