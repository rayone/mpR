import Darwin
import SwiftUI

@main
struct MprApp: App {
    @State private var library: LibraryStore
    @State private var session: SessionModel
    init() {
        // Writing to a closed child process pipe must return EPIPE, never terminate the app with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        let lib = LibraryStore()
        let sess = SessionModel()
        sess.bindPersistence(directory: lib.directory)
        sess.restoreState(library: lib)
        _library = State(initialValue: lib)
        _session = State(initialValue: sess)
    }
    var body: some Scene {
        Window("mpR", id: "main") {
            RootView(library: library, session: session)
                .task { await Task.detached(priority: .utility) { MixPlayer.warmUp() }.value }
                // A recording heard for 30 s (or half of a short one) adds one play to its count in the Library.
                .task {
                    session.bindPlugins(library.plugins)
                    session.onPlayed = { [library] revision, started, seconds in library.recordPlay(revision: revision, started: started, seconds: seconds) }
                }
                // Save queue & position and ensure child processes (any active JSON-RPC plugin) do not outlive mpR.
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    session.saveStateNow()
                    session.output.terminateNow(); library.plugins.stopAllImmediately()
                }
                .themed()
                .frame(minWidth: 1040, minHeight: 640, maxHeight: .infinity)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1360, height: 840)
        .commands {
            AboutCommand()
            ViewCommands()
            HelpCommands()
        }
        // mpR ▸ About mpR: our own window, so it takes the TokyoNight palette like every other window.
        Window("About mpR", id: "about") { AboutView().themed() }
            .windowStyle(.hiddenTitleBar)
            .windowResizability(.contentSize)
        // Help ▸ mpR Help (⌘?): full searchable shortcut & feature reference.
        Window("mpR Help", id: "help") { HelpView().themed() }
            .defaultSize(width: 640, height: 620)
        // mpR ▸ Settings (⌘,): the optional downloads and their state.
        Settings { ComponentsView(library: library).themed() }
    }
}

/// Replaces the system's "About mpR" item, whose panel ignores the app's palette.
struct AboutCommand: Commands {
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(replacing: .appInfo) { Button("About mpR") { openWindow(id: "about") } }
    }
}

/// Populates the Help menu with the in-app manual (⌘?).
struct HelpCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("mpR Help") { openWindow(id: "help") }
                .keyboardShortcut("?", modifiers: .command)
        }
    }
}

/// Top menu bar View toggles matching the three hide/show controls in the Queue header.
struct ViewCommands: Commands {
    @AppStorage("queueVizVisible") private var vizVisible = true
    @AppStorage("queueVizMode") private var vizModeRaw = WaterfallRenderer.Mode.waterfall.rawValue
    @AppStorage("queueCoverVisible") private var coverVisible = true
    @AppStorage("queueListVisible") private var listVisible = true

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Button(vizVisible ? "Hide Visualizer" : "Show Visualizer") { vizVisible.toggle() }
                .keyboardShortcut("1", modifiers: [.command, .option])
            Menu("Visualizer Mode") {
                Button("Off" + (!vizVisible ? " ✓" : "")) { vizVisible = false }
                Divider()
                ForEach(WaterfallRenderer.Mode.allCases) { mode in
                    Button(mode.rawValue + (vizVisible && mode.rawValue == vizModeRaw ? " ✓" : "")) {
                        vizModeRaw = mode.rawValue
                        vizVisible = true
                    }
                }
                Divider()
                Button("Cycle Visualizer (⌘V)") {
                    let current = WaterfallRenderer.Mode(rawValue: vizModeRaw) ?? .waterfall
                    let next = RootView.cycleVisualizerState(visible: vizVisible, mode: current, forward: true)
                    vizVisible = next.visible
                    vizModeRaw = next.mode.rawValue
                }
            }
            Button(coverVisible ? "Hide Cover Art (⌘I)" : "Show Cover Art (⌘I)") { coverVisible.toggle() }
            Button(listVisible ? "Hide Queue" : "Show Queue") { listVisible.toggle() }
                .keyboardShortcut("3", modifiers: [.command, .option])
        }
    }
}
