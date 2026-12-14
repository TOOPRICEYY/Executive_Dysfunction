import SwiftUI

@main
struct HoldfastMacApp: App {
    @StateObject private var model: MacAppModel
    @StateObject private var updater: MacSoftwareUpdater
    @Environment(\.scenePhase) private var scenePhase

    init() {
        if CommandLine.arguments.contains("--report-filter-preferences") {
            MacEnforcementSafetyStateReporter.reportFilterPreferencesAndExit()
        }
        if CommandLine.arguments.contains(MacEnforcementSafetyStateReporter.argument) {
            MacEnforcementSafetyStateReporter.reportAndExit()
        }
        let model = MacAppModel()
        _model = StateObject(wrappedValue: model)
        _updater = StateObject(wrappedValue: MacSoftwareUpdater(
            enforcement: model.enforcement
        ))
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
        .commands {
            CommandGroup(after: .appInfo) { MacCheckForUpdatesCommand(updater: updater) }
        }
    }
}
