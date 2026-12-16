import Foundation

/// Sends one sealed policy to the running filter and waits for its answer.
/// See `DesktopPolicyDirectDelivery`.
enum PolicyDeliveryClient {
    /// The filter itself waits up to 3 s for its rules to be installed.
    static let timeout: TimeInterval = 5

    /// Nil when no filter answered: none running, an older one, or a timeout.
    static func deliver(_ envelope: Data) async -> DesktopPolicyDirectDelivery.Reply? {
        let connection = NSXPCConnection(machServiceName: DesktopEnforcementConstants.filterMachServiceName, options: [])
        connection.setCodeSigningRequirement(DesktopPolicyDirectDelivery.codeRequirement(
            identifier: DesktopEnforcementConstants.webFilterExtensionIdentifier))
        connection.remoteObjectInterface = NSXPCInterface(with: DesktopPolicyDirectDeliveryXPC.self)
        let reply: DesktopPolicyDirectDelivery.Reply? = await withCheckedContinuation { continuation in
            let once = Once(continuation)
            connection.interruptionHandler = { once.finish(nil) }
            connection.invalidationHandler = { once.finish(nil) }
            connection.resume()
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in once.finish(nil) }
                as? DesktopPolicyDirectDeliveryXPC
            guard let proxy else { return once.finish(nil) }
            proxy.deliverPolicy(envelope) { data in
                once.finish(try? JSONDecoder().decode(DesktopPolicyDirectDelivery.Reply.self, from: data))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.finish(nil) }
        }
        connection.invalidate()
        return reply
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<DesktopPolicyDirectDelivery.Reply?, Never>?
        init(_ continuation: CheckedContinuation<DesktopPolicyDirectDelivery.Reply?, Never>) { self.continuation = continuation }
        func finish(_ reply: DesktopPolicyDirectDelivery.Reply?) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: reply)
        }
    }
}
