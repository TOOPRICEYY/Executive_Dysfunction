import Foundation
import OSLog

/// Receives policies sent straight to the running filter; see
/// `DesktopPolicyDirectDelivery`. Only Holdfast's own signed app can connect,
/// and even its message is refused unless the policy inside is signed.
final class PolicyDeliveryListener: NSObject, NSXPCListenerDelegate, DesktopPolicyDirectDeliveryXPC, @unchecked Sendable {
    static let shared = PolicyDeliveryListener()

    typealias Handler = @Sendable (Data, @escaping @Sendable (DesktopPolicyDirectDelivery.Reply) -> Void) -> Void
    /// A policy is tens of kilobytes; anything far larger is not one.
    private static let maximumEnvelopeBytes = 8 * 1_024 * 1_024

    private let logger = Logger(subsystem: "com.GabrielPrice.ExecutiveDysfunction.WebFilter", category: "policy-delivery")
    private let lock = NSLock()
    private var listener: NSXPCListener?
    private var handler: Handler?

    func start() {
        let listener = NSXPCListener(machServiceName: DesktopEnforcementConstants.filterMachServiceName)
        listener.setConnectionCodeSigningRequirement(
            DesktopPolicyDirectDelivery.codeRequirement(identifier: DesktopEnforcementConstants.containingAppIdentifier)
        )
        listener.delegate = self
        self.listener = listener
        listener.resume()
        logger.notice("policy_delivery_listener_started")
    }

    func setHandler(_ handler: Handler?) {
        lock.lock(); defer { lock.unlock() }
        self.handler = handler
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: DesktopPolicyDirectDeliveryXPC.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func deliverPolicy(_ envelope: Data, reply: @escaping @Sendable (Data) -> Void) {
        let answer: @Sendable (DesktopPolicyDirectDelivery.Reply) -> Void = { result in
            reply((try? JSONEncoder().encode(result)) ?? Data())
        }
        guard envelope.count <= Self.maximumEnvelopeBytes else { return answer(.init(refusal: .malformed)) }
        lock.lock()
        let handler = handler
        lock.unlock()
        guard let handler else { return answer(.init(refusal: .filterStopped)) }
        handler(envelope, answer)
    }
}
