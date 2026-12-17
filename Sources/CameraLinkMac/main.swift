import SwiftUI
import AppKit

struct CameraLinkApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window("CameraLink", id: "main") {
            MainWindow()
                .environment(model)
                .frame(minWidth: 1180, minHeight: 700)
                .onAppear { model.start() }
        }
        .defaultSize(width: 1500, height: 940)
        // Always open the main window at launch, even if it was closed when the app last quit.
        .defaultLaunchBehavior(.presented)

        // Opened only on request (Script tab or View menu) — never shown by default.
        Window("Teleprompter", id: "prompter") {
            PrompterWindow().environment(model)
        }
        .defaultSize(width: 760, height: 460)
        .windowToolbarStyle(.unifiedCompact)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)

        Window("Script", id: "script-editor") {
            ScriptEditorWindow().environment(model)
        }
        .defaultSize(width: 680, height: 620)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            CommandMenu("Record") {
                Button("Record / Stop") { model.toggleRecord() }.keyboardShortcut("r", modifiers: .command)
                Button("Pause / Resume") { model.togglePause() }.keyboardShortcut("p", modifiers: .command)
                Divider()
                Button("Show Recordings in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.recorder.destination]) }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandMenu("Camera") {
                Button("Pair iPhone…") { model.showPairing = true }.keyboardShortcut("k", modifiers: .command)
                Button("Request Keyframe") { model.connection.session?.send(.requestKeyframe) }
                Divider()
                ForEach(Array(model.presets.prefix(9).enumerated()), id: \.element.id) { i, p in
                    Button(p.name) { model.apply(p) }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                }
            }
            CommandGroup(replacing: .appInfo) {
                Button("About CameraLink") {
                    NSApplication.shared.orderFrontStandardAboutPanel(options: [
                        .credits: NSAttributedString(string: "Your iPhone as a professional camera for your Mac — true vertical video, local recording and OBS.",
                                                     attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]),
                    ])
                }
            }
            // Goes into the system View menu (a CommandMenu("View") would add a second one).
            CommandGroup(after: .sidebar) {
                Button("Toggle Grid") { model.showGrid.toggle() }.keyboardShortcut("g", modifiers: .command)
                Divider()
                Button("OBS Setup…") { model.showOBSWizard = true }
                OpenPrompterButton()
                Toggle("Show Developer Test Sender", isOn: Binding(
                    get: { UserDefaults.standard.bool(forKey: "showDeveloperDevices") },
                    set: { UserDefaults.standard.set($0, forKey: "showDeveloperDevices") }))
            }
        }
    }
}

struct OpenPrompterButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Teleprompter") { openWindow(id: "prompter") }.keyboardShortcut("t", modifiers: [.command, .option])
    }
}

// SwiftPM executable entry point (an Xcode build uses the same type).
NSApplication.shared.setActivationPolicy(.regular)
CameraLinkApp.main()
