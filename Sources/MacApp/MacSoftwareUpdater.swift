import Combine
import Foundation
import os
import Sparkle
import SwiftUI

/// Sparkle 2 auto-updates for the Developer ID build. See Docs/AutoUpdates.md.
///
/// Lock safety, in short:
/// - The content filter runs in the system extension, not in this process, so
///   the app quitting for an update stops nothing. It is the same as Quit.
/// - The one window where quitting is worse than usual is an in-flight filter
///   activation: an exit there leaves an interrupted-activation record that
///   keeps blocking disabled on the next launch (see `MacEnforcementController`).
///   So "Install and Relaunch" is postponed until that transition settles.
/// - After the relaunch, the new app's ordinary launch `reassert()` submits the
///   activation request that replaces the system extension with the new build.
///   Nothing here changes how enforcement is activated or verified.
/// - Updates are EdDSA-verified before extraction, the feed must be signed and
///   served over HTTPS, and Sparkle never offers a lower `CFBundleVersion`.
///   There is no setting here that can turn any of that off.
@MainActor
final class MacSoftwareUpdater: NSObject, ObservableObject, SPUUpdaterDelegate {
    /// Must match the placeholder in project.yml and Config/SparklePublicEDKey.txt.
    static let publicKeyPlaceholder = "HOLDFAST_SPARKLE_PUBLIC_KEY_NOT_SET"

    @Published private(set) var canCheckForUpdates = false
    /// False for UI preview runs and for builds without a real public key or
    /// HTTPS feed (every local Debug build): the updater is then never started.
    let isConfigured: Bool
    /// The signed Info.plist value. Returned from `feedURLString(for:)` so a
    /// `defaults write … SUFeedURL` (which Sparkle would otherwise honour)
    /// cannot redirect the updater.
    private let infoPlistFeedURL: String

    private var controller: SPUStandardUpdaterController?
    private weak var enforcement: MacEnforcementController?
    private var pendingRelaunch: (() -> Void)?
    private var pendingRelaunchTask: Task<Void, Never>?
    private let log = Logger(subsystem: "com.GabrielPrice.ExecutiveDysfunction", category: "updates")

    /// Pass `nil` to leave the updater off (UI preview).
    init(enforcement: MacEnforcementController?) {
        let info = Bundle.main.infoDictionary ?? [:]
        let key = (info["SUPublicEDKey"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let feed = info["SUFeedURL"] as? String ?? ""
        infoPlistFeedURL = feed
        isConfigured = enforcement != nil
            && Self.isUsablePublicKey(key)
            && URL(string: feed)?.scheme == "https"
        self.enforcement = enforcement
        super.init()
        guard isConfigured else {
            log.notice("Software updates disabled: no public EdDSA key or HTTPS feed in this build")
            return
        }
        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        self.controller = controller
        _ = controller.updater.clearFeedURLFromUserDefaults()
        controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .assign(to: &$canCheckForUpdates)
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    /// A Sparkle public key is base64 of 32 raw ed25519 bytes.
    static func isUsablePublicKey(_ key: String) -> Bool {
        guard key != publicKeyPlaceholder, let data = Data(base64Encoded: key) else { return false }
        return data.count == 32
    }

    // MARK: SPUUpdaterDelegate

    func feedURLString(for updater: SPUUpdater) -> String? {
        infoPlistFeedURL
    }

    func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        guard enforcementIsSettling else { return false }
        log.notice("Postponing update relaunch to \(item.versionString, privacy: .public) until filter activation settles")
        pendingRelaunch = installHandler
        pendingRelaunchTask?.cancel()
        pendingRelaunchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                if !self.enforcementIsSettling { break }
            }
            guard let self, !Task.isCancelled else { return }
            self.log.notice("Filter activation settled; continuing update relaunch")
            let relaunch = self.pendingRelaunch
            self.pendingRelaunch = nil
            relaunch?()
        }
        return true
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        log.notice("Relaunching for update; the system extension keeps enforcing while the app restarts")
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        log.error("Update cycle aborted: \(error.localizedDescription, privacy: .public)")
    }

    /// True while quitting would land in an interrupted activation, a reset or a removal.
    private var enforcementIsSettling: Bool {
        guard let enforcement else { return false }
        return enforcement.isProviderStartupTransitionInProgress
            || enforcement.isResettingEnforcement
            || enforcement.isRemoving
    }
}

/// "Check for Updates…" in the application menu.
struct MacCheckForUpdatesCommand: View {
    @ObservedObject var updater: MacSoftwareUpdater

    var body: some View {
        Button("Check for Updates…") { updater.checkForUpdates() }
            .disabled(!updater.isConfigured || !updater.canCheckForUpdates)
    }
}
