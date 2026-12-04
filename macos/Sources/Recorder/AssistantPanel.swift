import AppKit
import SwiftUI

/// The CMS window: stays above the meeting app without taking focus from it.
@MainActor
final class AssistantPanel {
    private let panel: NSPanel

    init(assistant: MeetingAssistant) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 460),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.title = "Live assist"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let controller = NSHostingController(rootView: AssistantView(assistant: assistant))
        // See AppDelegate.hostingController(): SwiftUI must not resize the window itself.
        controller.sizingOptions = []
        panel.contentViewController = controller
        panel.setContentSize(NSSize(width: 380, height: 460))
        panel.setFrameAutosaveName("Live assist")
        if panel.frame.origin == .zero, let screen = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: screen.maxX - 400, y: screen.maxY - 480))
        }
        panel.orderFrontRegardless()
    }

    func show() { panel.orderFrontRegardless() }
    func close() { panel.close() }
}

struct AssistantView: View {
    @ObservedObject var assistant: MeetingAssistant

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if assistant.isAnswering { ProgressView().controlSize(.small) }
                Text(assistant.isAnswering ? "Thinking…" : "Suggestions")
                    .font(.headline)
                Spacer()
                Toggle("Automatic", isOn: $assistant.automatic)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .help("Also suggest on its own when someone else finishes speaking")
                Button("Help me now") { assistant.helpNow() }
                    .help("Suggest what to say or ask next (space in this window, \(HotKey.helpDescription) from any app)")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if assistant.suggestions.isEmpty {
                        Text("Press space in this window (or \(HotKey.helpDescription) anywhere) for a suggestion.")
                            .foregroundStyle(.secondary)
                    }
                    // Newest on top; older ones stay, a little dimmer.
                    ForEach(Array(assistant.suggestions.enumerated()), id: \.element.id) { index, suggestion in
                        SuggestionView(suggestion: suggestion)
                            .opacity(index == 0 ? 1 : 0.6)
                        if index < assistant.suggestions.count - 1 { Divider() }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: .infinity)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(assistant.lines) { line in
                            (Text("\(line.speaker): ").bold() + Text(line.text))
                                .font(.caption)
                                .foregroundStyle(line.speaker == "Me" ? .secondary : .primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                }
                .frame(height: 120)
                .onChange(of: assistant.lines.count) {
                    if let last = assistant.lines.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            Text(assistant.status)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(12)
        .frame(minWidth: 300, minHeight: 300)
        // Space asks for a suggestion while this window has focus (click it once).
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.space) {
            assistant.helpNow()
            return .handled
        }
    }

}

struct SuggestionView: View {
    let suggestion: MeetingAssistant.Suggestion
    @State private var expanded: Set<Int> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(header)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            let options = suggestion.options
            if options.isEmpty {
                Text(Self.markdown(suggestion.text))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Short headlines; click one for the points behind it.
            ForEach(options) { option in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: expanded.contains(option.id) ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .opacity(option.points.isEmpty ? 0 : 1)
                        (Text("\(option.id). ").bold() + Text(Self.markdown(option.headline)))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if expanded.contains(option.id) { expanded.remove(option.id) } else { expanded.insert(option.id) }
                    }
                    if expanded.contains(option.id) {
                        ForEach(Array(option.points.enumerated()), id: \.offset) { _, point in
                            Text("• ") + Text(Self.markdown(point))
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .padding(.leading, 18)
                    }
                }
            }
            if !suggestion.timing.isEmpty {
                Text(suggestion.timing)
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var header: String {
        let time = TranscriptWriter.timestamp(Float(suggestion.at))
        return suggestion.respondsTo.isEmpty ? "\(time) · Help me now" : "\(time) · “\(suggestion.respondsTo)”"
    }

    /// Claude writes **bold**; show the emphasis, keep the line breaks.
    private static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
