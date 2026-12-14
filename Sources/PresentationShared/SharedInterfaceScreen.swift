import SwiftUI
#if os(iOS)
import FamilyControls
import UIKit
#endif

/// The shared bundle owns the workspace. Keep recovery independent of WebKit.
struct SharedInterfaceScreen: View {
    private enum Phase {
        case checking, loading(URL), connected(URL), failed(String)
    }

    @State private var phase = Phase.checking
    @StateObject private var session: SharedInterfaceSession
    @AppStorage("executiveDysfunction.interfaceTheme") private var appearanceTheme = "light"
    init(model: SharedInterfaceNativeModel) {
        _session = StateObject(wrappedValue: SharedInterfaceSession(model: model))
    }

    var body: some View {
        VStack(spacing: 0) {
            switch phase {
            case .checking:
                ProgressView("Checking interface…").task { checkBundle() }
            case .loading(let assets), .connected(let assets):
                HoldfastWebView(assets: assets, onReloading: {
                    phase = .loading(assets)
                }, onLoadFailure: {
                    phase = .failed("The interface stopped responding after WebKit tried to reload it.")
                }) { data in
                    if case .loading = phase { phase = .connected(assets) }
                    return try await session.handle(data)
                }
                #if os(iOS)
                // The bundle pads for the status bar and home indicator itself.
                .ignoresSafeArea(.container)
                .onDisappear { session.closePickers() }
                #endif
                .overlay {
                    if case .loading = phase {
                        // A broken script can leave navigation successful but the page blank.
                        ProgressView("Opening Holdfast…").task {
                            do { try await Task.sleep(for: .seconds(15)) } catch { return }
                            if case .loading = phase {
                                phase = .failed("The interface didn’t connect to Holdfast.")
                            }
                        }
                    }
                }
            case .failed(let reason):
                InterfaceRecoveryView(model: session.model, reason: reason) { phase = .checking }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Matches the bundle's --bg, so nothing flashes before the page paints.
        .background(canvas.ignoresSafeArea())
        .preferredColorScheme(appearanceTheme == "dark" ? .dark : .light)
        #if os(iOS)
        .sheet(isPresented: $session.pickingApplications, onDismiss: { session.finishPicker(accept: false) }) {
            NavigationStack {
                FamilyActivityPicker(selection: $session.selection)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { session.finishPicker(accept: false) } }
                        ToolbarItem(placement: .confirmationAction) { Button("Use selection") { session.finishPicker(accept: true) } }
                    }
            }
        }
        // The system share sheet decides where an exported report goes.
        .sheet(isPresented: Binding(get: { session.sharing != nil }, set: { if !$0 { session.sharing = nil; session.model.discardExportedDiagnostics() } })) {
            IOSShareSheet(items: session.sharing ?? [])
        }
        #endif
    }

    private func checkBundle() {
        guard let assets = Bundle.main.resourceURL?.appendingPathComponent("SharedUI"),
              ["index.html", "app.js"].allSatisfy({
                  FileManager.default.isReadableFile(atPath: assets.appendingPathComponent($0).path)
              }) else {
            phase = .failed("The app’s interface files are missing or unreadable. Check for an app update.")
            return
        }
        phase = .loading(assets)
    }

    private var canvas: Color {
        appearanceTheme == "dark"
            ? Color(red: 9 / 255, green: 11 / 255, blue: 11 / 255)
            : Color(red: 244 / 255, green: 241 / 255, blue: 233 / 255)
    }
}

private struct InterfaceRecoveryView: View {
    @ObservedObject var model: SharedInterfaceNativeModel
    let reason: String
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Holdfast couldn’t load", systemImage: "exclamationmark.triangle")
        } description: {
            Text(reason)
            Text("Reloading leaves your rules and lockdowns unchanged.")
            #if os(macOS)
            Text(model.enforcement.isBlockingDisabled ? "Web blocking is off." :
                FilterEnforcementSummary.description(for: model.enforcementHealth))
            #else
            Text("Screen Time access: \(model.authorizationDescription)")
            #endif
        } actions: {
            Button("Reload interface", action: retry).buttonStyle(.borderedProminent)
            #if os(macOS)
            FilterRecoveryView(controller: model.enforcement, reset: model.resetDesktopEnforcementWithoutRestart)
            #endif
        }
    }
}

#if os(macOS)
private struct FilterRecoveryView: View {
    @ObservedObject var controller: MacEnforcementController
    let reset: () -> Void

    var body: some View {
        if let status = controller.enforcementResetStatus { Text(status) }
        if DesktopEnforcementActionGate.offers(.resetEnforcement, in: controller.actionGateState) {
            Text("The web filter is safety locked. Resetting checks connectivity and leaves blocking off.")
            Button("Reset enforcement without restart") {
                guard DesktopEnforcementActionGate.offers(.resetEnforcement, in: controller.actionGateState) else { return }
                reset()
            }
            .disabled(controller.isResettingEnforcement || controller.isRemoving)
        }
    }
}
#endif

#if os(iOS)
private struct IOSShareSheet: UIViewControllerRepresentable {
    let items: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
