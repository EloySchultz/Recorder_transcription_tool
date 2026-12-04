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
                Text(assistant.isAnswering ? "Thinking…" : "Suggestion")
                    .font(.headline)
                Spacer()
                Button("Help me now") { assistant.helpNow() }
                    .help("Suggest what to say or ask next (\(HotKey.helpDescription) from any app)")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if !assistant.answerFor.isEmpty {
                        Text("“\(assistant.answerFor)”")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    Text(assistant.answer.isEmpty ? AttributedString("Suggestions appear here when you're asked something.")
                                                  : Self.markdown(assistant.answer))
                        .font(.body)
                        .foregroundStyle(assistant.answer.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxHeight: .infinity)
            if !assistant.timing.isEmpty {
                Text(assistant.timing)
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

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
    }

    /// Claude writes bullets with **bold**; show the emphasis, keep the line breaks.
    private static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
