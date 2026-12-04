import Combine
import SwiftUI

struct RecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // The menu bar item and window are AppKit-managed by AppDelegate.
        Settings { EmptyView() }
    }
}

/// Owns the menu bar item (a plain NSStatusItem with a popover) and a normal window,
/// because the menu bar icon can end up hidden behind the notch on a crowded menu bar.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let state = AppState()
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var phaseObserver: AnyCancellable?
    private var sizeObserver: AnyCancellable?
    private var hotKey: HotKey?
    private var helpHotKey: HotKey?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // New items are placed leftmost, which on a crowded notched menu bar is behind the notch.
        // Ask for a spot near the right edge (distance in points); Cmd-dragging the icon overrides it.
        let positionKey = "NSStatusItem Preferred Position Recorder"
        if UserDefaults.standard.object(forKey: positionKey) == nil {
            UserDefaults.standard.set(250, forKey: positionKey)
        }
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.autosaveName = "Recorder"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover)
        self.statusItem = statusItem

        popover.behavior = .transient
        popover.contentViewController = hostingController()
        state.closePopover = { [weak self] in self?.popover.close() }

        phaseObserver = state.$phase.sink { [weak self] phase in
            let recording = if case .recording = phase { true } else { false }
            let image = NSImage(systemSymbolName: recording ? "record.circle.fill" : "waveform",
                                accessibilityDescription: "Recorder")
            image?.isTemplate = !recording
            self?.statusItem?.button?.image = image
            self?.statusItem?.button?.contentTintColor = recording ? .systemRed : nil
        }
        Log.info("Status item created (visible: \(statusItem.isVisible))")

        // Resize after SwiftUI has applied the change, never from inside its layout pass (see hostingController()).
        sizeObserver = state.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.fitToContent() }

        hotKey = HotKey.startStop { [weak self] in self?.state.startOrStopFromShortcut() }
        helpHotKey = HotKey.help { [weak self] in self?.state.helpNow() }

        showWindow()
        fitToContent()
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    /// Called when Recorder is opened again (Finder, Spotlight, `open`) while already running.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    private func showWindow() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: contentSize()),
                                  styleMask: [.titled, .closable, .miniaturizable],
                                  backing: .buffered, defer: false)
            window.title = "Recorder"
            window.contentViewController = hostingController()
            window.setContentSize(contentSize())
            window.isReleasedWhenClosed = false
            // Left open behind other apps, it reappears when swiping between desktops. Hide it as soon
            // as another app is used; opening Recorder again (Spotlight, Finder) brings it back.
            window.hidesOnDeactivate = true
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    private static let width: CGFloat = 300

    /// SwiftUI never resizes the window or popover itself (`sizingOptions = []`): on macOS 26, a window
    /// resize during layout (e.g. when Stop swaps the timer for the queue and status text) makes SwiftUI
    /// invalidate constraints mid-layout; AppKit throws and the app crashes. fitToContent() resizes them
    /// instead, outside layout.
    private func hostingController() -> NSViewController {
        let controller = NSHostingController(rootView: RecorderMenu(state: state)
            .frame(width: Self.width)
            .frame(maxHeight: .infinity, alignment: .top))
        controller.sizingOptions = []
        return controller
    }

    private let measuringController = NSHostingController(rootView: AnyView(EmptyView()))

    private func contentSize() -> NSSize {
        measuringController.rootView = AnyView(RecorderMenu(state: state).frame(width: Self.width))
        let fitting = measuringController.sizeThatFits(in: NSSize(width: Self.width, height: 10_000))
        return NSSize(width: Self.width, height: ceil(fitting.height))
    }

    private func fitToContent() {
        let size = contentSize()
        if popover.contentSize != size { popover.contentSize = size }
        if let window, window.contentLayoutRect.size != size {
            // Keep the top edge in place.
            var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
            frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
            window.setFrame(frame, display: true)
        }
    }
}

struct RecorderMenu: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch state.phase {
            case .idle:
                Button {
                    state.newRecording()
                } label: {
                    Label("Start recording", systemImage: "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .help("Start recording (\(HotKey.startStopDescription) from any app)")

            case .recording(let since):
                HStack {
                    Image(systemName: "record.circle.fill").foregroundStyle(.red)
                    TimelineView(.periodic(from: since, by: 1)) { context in
                        Text(TranscriptWriter.timestamp(Float(context.date.timeIntervalSince(since))))
                            .monospacedDigit()
                    }
                    Spacer()
                }
                .font(.title3)
                if !state.recordingTitle.isEmpty {
                    Text(state.recordingTitle)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if let level = state.systemLevel { LevelMeter(label: "Online", level: level) }
                if let level = state.micLevel { LevelMeter(label: "Room", level: level) }
                Button {
                    state.stopRecording()
                } label: {
                    Label("Stop recording", systemImage: "stop.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
                .help("Stop recording (\(HotKey.startStopDescription) from any app)")
            }

            if !state.status.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    if !state.modelReady && state.phase == .idle {
                        ProgressView().controlSize(.mini)
                    }
                    Text(state.status)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !state.queue.isEmpty {
                Divider()
                TranscriptionQueueView(state: state)
            }

            Divider()

            APIKeyField(state: state)

            Picker("Language", selection: $state.language) {
                ForEach(TranscriptLanguage.allCases) { Text($0.label).tag($0) }
            }

            HStack {
                Button("Open last transcript") { state.openLastTranscript() }
                    .disabled(state.lastTranscript == nil)
                Button("Meetings folder") { state.openMeetingsFolder() }
            }

            Divider()

            Button("Quit Recorder") { NSApplication.shared.terminate(nil) }
                .disabled(state.isRecording)
            if !state.queue.isEmpty {
                Text("Unfinished transcriptions continue the next time you open Recorder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 300)
    }
}

/// Where live assist reaches Claude: endpoint, model (deployment on Foundry) and key (stored in the keychain).
struct APIKeyField: View {
    @ObservedObject var state: AppState
    @State private var expanded = false
    @State private var endpoint = ClaudeClient.endpoint
    @State private var model = ClaudeClient.model
    @State private var key = ""

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Endpoint", text: $endpoint)
                    .onSubmit { ClaudeClient.endpoint = endpoint }
                TextField("Model or deployment", text: $model)
                    .onSubmit { ClaudeClient.model = model }
                HStack {
                    SecureField(state.hasAPIKey ? "Key saved (type to replace)" : "API key", text: $key)
                        .onSubmit(save)
                    Button("Save", action: save)
                }
            }
            .font(.caption)
            .padding(.top, 4)
        } label: {
            Text(state.hasAPIKey ? "Live assist: \(model)" : "Live assist: no API key")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func save() {
        ClaudeClient.endpoint = endpoint
        ClaudeClient.model = model
        if !key.isEmpty { state.saveAPIKey(key) }
        key = ""
        expanded = false
    }
}

/// A bar showing how loud a source is: grey is (near) silence, green is a good signal, orange is too loud.
struct LevelMeter: View {
    let label: String
    let level: AudioLevel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.05)) { _ in
            let value = level.current
            HStack(spacing: 8) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .leading)
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.quaternary)
                        Capsule()
                            .fill(value < 0.25 ? Color.gray : value > 0.95 ? .orange : .green)
                            .frame(width: proxy.size.width * value)
                    }
                }
                .frame(height: 6)
            }
        }
    }
}

struct TranscriptionQueueView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Transcribing “\(state.currentTitle ?? "Meeting")”")
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                Button {
                    state.togglePause()
                } label: {
                    Image(systemName: state.isPaused ? "play.fill" : "pause.fill")
                }
                .help(state.isPaused ? "Resume transcription" : "Pause transcription to free up your Mac")
            }
            ProgressView(value: state.transcriptionProgress)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var detail: String {
        var parts = [state.isPaused ? "Paused" : state.transcriptionStatus]
        if state.queue.count > 1 { parts.append("\(state.queue.count - 1) more waiting") }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
