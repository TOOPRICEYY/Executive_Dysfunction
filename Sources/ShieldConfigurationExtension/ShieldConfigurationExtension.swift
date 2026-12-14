import Foundation
import ManagedSettings
import ManagedSettingsUI
import UIKit

final class ShieldConfigurationExtension: ShieldConfigurationDataSource {
    override func configuration(shielding application: Application) -> ShieldConfiguration {
        shield(item: .init(application: application.token))
    }

    override func configuration(
        shielding application: Application,
        in category: ActivityCategory
    ) -> ShieldConfiguration {
        // ShieldActionDelegate only receives the category token for category-shielded
        // items, so only offer temporary access when a category rule is eligible.
        shield(
            item: .init(application: application.token, category: category.token),
            actionItem: .init(category: category.token)
        )
    }

    override func configuration(shielding webDomain: WebDomain) -> ShieldConfiguration {
        shield(item: .init(webDomain: webDomain.token))
    }

    override func configuration(
        shielding webDomain: WebDomain,
        in category: ActivityCategory
    ) -> ShieldConfiguration {
        shield(
            item: .init(webDomain: webDomain.token, category: category.token),
            actionItem: .init(category: category.token)
        )
    }

    private func shield(
        item: ShieldTemporaryAccessCoordinator.ShieldedItem,
        actionItem: ShieldTemporaryAccessCoordinator.ShieldedItem? = nil
    ) -> ShieldConfiguration {
        let eligibleRuleIDs = ShieldTemporaryAccessCoordinator.eligibleRuleIDs(
            for: actionItem ?? item, rules: ShieldTemporaryAccessCoordinator.loadRules()
        )
        let pendingRequest = ShieldTemporaryAccessCoordinator.loadPendingRequest(now: Date())
        let requestMatchesShield = pendingRequest.map {
            !Set($0.eligibleRuleIDs).isDisjoint(with: eligibleRuleIDs)
        } ?? false

        var subtitle: String
        if requestMatchesShield {
            subtitle = "Open Holdfast and type the confirmation passage to continue."
        } else if eligibleRuleIDs.isEmpty {
            subtitle = "A focus schedule or usage limit is active. Open Holdfast to review the rule."
        } else {
            subtitle = "A focus rule is active. Temporary access is available after a confirmation passage."
        }
        // Which group is holding this, so access taken on one group that
        // leaves this shielded by another does not look like a failed grant.
        if let lead = ShieldBlockerNaming.lead(ShieldTemporaryAccessCoordinator.blockers(for: item)) {
            subtitle = "\(lead). \(subtitle)"
        }

        if #available(iOS 26.4, *), !eligibleRuleIDs.isEmpty, !requestMatchesShield {
            return ShieldConfiguration(
                backgroundBlurStyle: .systemMaterialDark,
                backgroundColor: UIColor.systemIndigo.withAlphaComponent(0.72),
                icon: UIImage(systemName: "lock.shield.fill"),
                title: .init(text: "This activity is protected", color: .white),
                subtitle: .init(text: subtitle, color: UIColor.white.withAlphaComponent(0.82)),
                primaryButtonLabel: .init(text: "Close", color: .white),
                primaryButtonBackgroundColor: .systemIndigo,
                secondaryButtonLabel: .init(text: "Temporarily Disable Filter", color: .white),
                secondaryButtonSubmenuItems: TemporaryAccessDuration.shieldSubmenuOptions.map(\.title)
            )
        }

        return ShieldConfiguration(
            backgroundBlurStyle: .systemMaterialDark,
            backgroundColor: UIColor.systemIndigo.withAlphaComponent(0.72),
            icon: UIImage(systemName: "lock.shield.fill"),
            title: .init(text: "This activity is protected", color: .white),
            subtitle: .init(text: subtitle, color: UIColor.white.withAlphaComponent(0.82)),
            primaryButtonLabel: .init(text: "Close", color: .white),
            primaryButtonBackgroundColor: .systemIndigo,
            secondaryButtonLabel: eligibleRuleIDs.isEmpty || requestMatchesShield
                ? nil
                : .init(text: "Request Temporary Access", color: .white)
        )
    }
}
