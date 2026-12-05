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
        // A new autosave name so the old small default makes way for half the screen.
        panel.setFrameAutosaveName("Live assist 2")
        if panel.frame.origin == .zero, let screen = NSScreen.main?.visibleFrame {
            panel.setFrame(NSRect(x: screen.midX, y: screen.minY, width: screen.width / 2, height: screen.height),
                           display: false)
        }
        panel.orderFrontRegardless()
    }

    func show() { panel.orderFrontRegardless() }
    func close() { panel.close() }
}

struct AssistantView: View {
    @ObservedObject var assistant: MeetingAssistant
    /// The one option whose points are open (suggestion, option number).
    @State private var open: (suggestion: UUID, option: Int)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if assistant.isAnswering { ProgressView().controlSize(.small) }
                Text(assistant.isAnswering ? "Thinking…" : "Suggestions")
                    .font(.title3.bold())
                Spacer()
                if assistant.agenda == nil {
                    Button(assistant.draftingAgenda ? "Drafting DAT…" : "Start DAT") { assistant.startAgenda() }
                        .controlSize(.large)
                        .disabled(assistant.draftingAgenda)
                        .help("Draft the goal, agenda and time for the main part of the meeting from your notes")
                }
                Toggle("Automatic", isOn: $assistant.automatic)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Also suggest on its own when someone else finishes speaking")
                Button("Help me now") { assistant.helpNow() }
                    .controlSize(.large)
                    .help("Suggest what to say or ask next (space in this window, \(HotKey.helpDescription) from any app)")
            }
            if assistant.agenda != nil { AgendaView(assistant: assistant) }
            // A wide window puts the transcript beside the suggestions, a narrow one below them.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    suggestionList.frame(minWidth: 480)
                    Divider()
                    transcript.frame(width: 260)
                }
                VStack(spacing: 10) {
                    suggestionList
                    Divider()
                    transcript.frame(height: 140)
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(assistant.status)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                ContextMeter(use: assistant.contextUse)
            }
            .font(.caption)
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
        .onKeyPress(.leftArrow) {
            assistant.moveAgenda(by: -1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            assistant.moveAgenda(by: 1)
            return .handled
        }
    }

    private var suggestionList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if assistant.suggestions.isEmpty {
                    Text("Press space in this window (or \(HotKey.helpDescription) anywhere) for a suggestion.")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                // Newest on top; older ones stay, a little dimmer.
                ForEach(Array(assistant.suggestions.enumerated()), id: \.element.id) { index, suggestion in
                    SuggestionView(suggestion: suggestion,
                                   open: open?.suggestion == suggestion.id ? open?.option : nil) { option in
                        if open?.suggestion == suggestion.id && open?.option == option {
                            open = nil
                        } else {
                            open = (suggestion.id, option)
                            assistant.loadPoints(option: option, of: suggestion.id)
                        }
                    }
                    .opacity(index == 0 ? 1 : 0.75)
                    if index < assistant.suggestions.count - 1 { Divider() }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: .infinity)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(assistant.lines) { line in
                        (Text("\(line.speaker): ").bold() + Text(line.text))
                            .font(.body)
                            .foregroundStyle(line.speaker == "Me" ? .secondary : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                }
            }
            .onChange(of: assistant.lines.count) {
                if let last = assistant.lines.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }
}

struct SuggestionView: View {
    let suggestion: MeetingAssistant.Suggestion
    /// The option whose points are shown.
    let open: Int?
    let toggle: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(header)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            let options = suggestion.options
            if options.isEmpty {
                Text(Self.markdown(suggestion.text))
                    .font(.title3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Short headlines; click one for the points behind it.
            ForEach(options) { option in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: open == option.id ? "chevron.down" : "chevron.right")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        (Text("\(option.id). ").bold() + Text(Self.markdown(option.headline)))
                            .font(.title3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { toggle(option.id) }
                    if open == option.id && option.points.isEmpty {
                        ProgressView().controlSize(.small).padding(.leading, 20)
                    } else if open == option.id && !option.points.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(option.points.enumerated()), id: \.offset) { _, point in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text("•")
                                    Text(Self.markdown(point)).frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .font(.body)
                        .textSelection(.enabled)
                        .padding(10)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                        .padding(.leading, 20)
                    }
                }
            }
            if !suggestion.timing.isEmpty {
                Text(suggestion.timing)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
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

/// Where the meeting is on the DAT, with the time left; click the title for the whole DAT.
struct AgendaView: View {
    @ObservedObject var assistant: MeetingAssistant

    var body: some View {
        if let agenda = assistant.agenda {
            VStack(alignment: .leading, spacing: 6) {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let now = ProcessInfo.processInfo.systemUptime
                    let left = agenda.leftOnCurrent(now: now)
                    let atRisk = agenda.mustPointsAtRisk(now: now)
                    HStack(spacing: 8) {
                        Button { assistant.moveAgenda(by: -1) } label: { Image(systemName: "chevron.left") }
                            .buttonStyle(.plain)
                            .disabled(agenda.current == 0)
                            .help("Previous agenda point (←)")
                        Button { assistant.showsDAT.toggle() } label: {
                            HStack(spacing: 4) {
                                Text("\(agenda.items[agenda.current].title) (\(agenda.current + 1)/\(agenda.items.count))")
                                    .font(.title3.bold())
                                    .lineLimit(1)
                                Image(systemName: assistant.showsDAT ? "chevron.up" : "chevron.down")
                                    .font(.caption)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("Show or hide the whole DAT")
                        Button { assistant.moveAgenda(by: 1) } label: { Image(systemName: "chevron.right") }
                            .buttonStyle(.plain)
                            .disabled(agenda.current == agenda.items.count - 1)
                            .help("Next agenda point (→)")
                        Spacer()
                        Text(left >= 0 ? MeetingAgenda.clock(left) : "+\(MeetingAgenda.clock(-left))")
                            .foregroundStyle(left < 60 ? .orange : .primary)
                            .bold()
                        Text("/ \(MeetingAgenda.clock(max(0, agenda.leftInTotal(now: now))))")
                        if atRisk > 0 {
                            Text("⚠ \(atRisk) must").foregroundStyle(.orange).bold()
                        }
                    }
                    .font(.body.monospacedDigit())
                    .help("Time left on this point / in the meeting")
                }
                if assistant.showsDAT { dat(agenda) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// Compact: what to say when opening the main part.
    private func dat(_ agenda: MeetingAgenda) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            (Text("Doel: ").bold() + Text(agenda.goal))
            (Text("Agenda: ").bold() + Text(agenda.items.indices.map { index in
                "\(index + 1). \(agenda.items[index].title)"
            }.joined(separator: " · ")))
            (Text("Tijd: ").bold() + Text("\(Int(agenda.totalMinutes)) min · ") + Text("“Wil jij nog iets toevoegen?”").italic())
            (Text("Minimum: ").bold() + Text(agenda.minimum))
                .font(.callout)
                .lineLimit(2)
        }
        .font(.body)
        .textSelection(.enabled)
    }
}

/// How much of the notes fit in the prompt (of the 400k characters set aside for them), and how full the
/// model's context was on the last request.
struct ContextMeter: View {
    let use: MeetingAssistant.ContextUse

    var body: some View {
        let notes = Double(use.notesCharacters) / Double(MeetingAssistant.notesLimit)
        let context = Double(use.lastRequestTokens) / Double(MeetingAssistant.contextWindow)
        let filesLeftOut = use.notesFilesFound - use.notesFiles
        HStack(spacing: 10) {
            if use.notesFilesFound > 0 {
                Label("Notes \(Self.percent(notes))" + (filesLeftOut > 0 ? " · \(filesLeftOut) files left out" : ""),
                      systemImage: "doc.text")
                    .foregroundStyle(filesLeftOut > 0 || notes > 0.9 ? .orange : .secondary)
                    .help("""
                        \(use.notesFiles) of \(use.notesFilesFound) notes files, \(Self.thousands(use.notesCharacters)) of \
                        \(Self.thousands(MeetingAssistant.notesLimit)) characters set aside for notes
                        """)
            }
            if use.lastRequestTokens > 0 {
                Label("Context \(Self.percent(context))", systemImage: "gauge.with.dots.needle.33percent")
                    .foregroundStyle(context > 0.8 ? .orange : .secondary)
                    .help("""
                        Last request: \(Self.thousands(use.lastRequestTokens)) of \
                        \(Self.thousands(MeetingAssistant.contextWindow)) tokens the model can read
                        """)
            }
        }
        .monospacedDigit()
    }

    private static func percent(_ fraction: Double) -> String {
        fraction > 0 && fraction < 0.01 ? "<1%" : "\(Int((fraction * 100).rounded()))%"
    }

    private static func thousands(_ value: Int) -> String {
        value >= 1000 ? "\(value / 1000)k" : "\(value)"
    }
}
