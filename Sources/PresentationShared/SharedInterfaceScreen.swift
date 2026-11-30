import SwiftUI
#if os(iOS)
import FamilyControls
import UIKit
#endif

/// The packaged web bundle is the same build as Windows. Only OS-owned
/// surfaces are native: pickers, open/save panels, the share sheet and the
/// Screen Time prompt. The native editors open only if the bundle is missing.
struct SharedInterfaceScreen: View {
    @StateObject private var session: SharedInterfaceSession
    @AppStorage("executiveDysfunction.interfaceTheme") private var appearanceTheme = "light"
    init(model: SharedInterfaceNativeModel) {
        _session = StateObject(wrappedValue: SharedInterfaceSession(model: model))
    }

    var body: some View {
        VStack(spacing: 0) {
            if let assets = Bundle.main.resourceURL?.appendingPathComponent("SharedUI"),
               FileManager.default.fileExists(atPath: assets.appendingPathComponent("index.html").path) {
                HoldfastWebView(assets: assets) { data in try await session.handle(data) }
                    #if os(iOS)
                    // The bundle pads for the status bar and home indicator itself
                    // (viewport-fit=cover), so it draws edge to edge. The keyboard
                    // still resizes the view.
                    .ignoresSafeArea(.container)
                    #endif
            } else {
                ContentUnavailableView("Shared interface missing", systemImage: "exclamationmark.triangle",
                    description: Text("Build SharedUI before packaging. Advanced native controls remain available; enforcement has not been changed."))
                Button("Advanced native controls") { session.showAdvancedControls = true }
                    .padding()
            }
        }
        // Matches the bundle's --bg, so nothing flashes before the page paints.
        .background(canvas.ignoresSafeArea())
        .preferredColorScheme(appearanceTheme == "dark" ? .dark : .light)
        .sheet(isPresented: $session.showAdvancedControls) {
            #if os(macOS)
            // The Mac view brings its own header with Close and the actions a
            // window toolbar would hold. It may be narrower than the main window.
            MacContentView(embedded: true, onClose: { session.showAdvancedControls = false })
                .environmentObject(session.model)
                .frame(minWidth: 1040, idealWidth: 1240, minHeight: 620, idealHeight: 760)
            #else
            VStack(spacing: 0) {
                HStack {
                    Text("Advanced native controls").font(.headline)
                    Spacer()
                    Button("Close") { session.showAdvancedControls = false }
                }
                .padding()
                ContentView().environmentObject(session.model)
            }
            #endif
        }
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
        .onDisappear { session.finishPicker(accept: false) }
        // The system share sheet decides where an exported report goes.
        .sheet(isPresented: Binding(get: { session.sharing != nil }, set: { if !$0 { session.sharing = nil; session.model.discardExportedDiagnostics() } })) {
            IOSShareSheet(items: session.sharing ?? [])
        }
        #endif
    }

    private var canvas: Color {
        appearanceTheme == "dark"
            ? Color(red: 9 / 255, green: 11 / 255, blue: 11 / 255)
            : Color(red: 244 / 255, green: 241 / 255, blue: 233 / 255)
    }
}

#if os(iOS)
private struct IOSShareSheet: UIViewControllerRepresentable {
    let items: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
