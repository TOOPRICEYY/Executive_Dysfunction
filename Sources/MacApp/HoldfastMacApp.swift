import SwiftUI

@main
struct HoldfastMacApp: App {
    @StateObject private var model: MacAppModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        if CommandLine.arguments.contains("--report-filter-preferences") {
            MacEnforcementSafetyStateReporter.reportFilterPreferencesAndExit()
        }
        if CommandLine.arguments.contains(MacEnforcementSafetyStateReporter.argument) {
            MacEnforcementSafetyStateReporter.reportAndExit()
        }
        _model = StateObject(wrappedValue: MacAppModel())
    }

    var body: some Scene {
        WindowGroup {
            SharedInterfaceScreen(model: model)
                .frame(minWidth: 720, minHeight: 560)
                .onReceive(NotificationCenter.default.publisher(
                    for: NSUbiquitousKeyValueStore.didChangeExternallyNotification
                )) { _ in model.refresh() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { model.refresh() }
                }
        }
        .defaultSize(width: 1320, height: 840)
    }
}
