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
            Text(assistant.status)
                .font(.caption)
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
    /// The whole DAT is shown at first, so Me can say it; it folds once the meeting is on its second point.
    @State private var showsDAT = true

    var body: some View {
        if let agenda = assistant.agenda {
            VStack(alignment: .leading, spacing: 8) {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let now = ProcessInfo.processInfo.systemUptime
                    let left = agenda.leftOnCurrent(now: now)
                    let atRisk = agenda.mustPointsAtRisk(now: now)
                    HStack(spacing: 8) {
                        Button { assistant.moveAgenda(by: -1) } label: { Image(systemName: "chevron.left") }
                            .disabled(agenda.current == 0)
                            .help("Previous agenda point (←)")
                        Button { showsDAT.toggle() } label: {
                            Text("\(agenda.items[agenda.current].title) (\(agenda.current + 1)/\(agenda.items.count))")
                                .font(.title3.bold())
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .help("Show or hide the whole DAT")
                        Button { assistant.moveAgenda(by: 1) } label: { Image(systemName: "chevron.right") }
                            .disabled(agenda.current == agenda.items.count - 1)
                            .help("Next agenda point (→)")
                        Spacer()
                        Text(left >= 0 ? "\(MeetingAgenda.clock(left)) on this point" : "\(MeetingAgenda.clock(-left)) over")
                            .foregroundStyle(left < 60 ? .orange : .primary)
                        Text("· \(MeetingAgenda.clock(max(0, agenda.leftInTotal(now: now)))) left")
                        if atRisk > 0 {
                            Text("⚠ \(atRisk) must open").foregroundStyle(.orange).bold()
                        }
                    }
                    .font(.body.monospacedDigit())
                }
                if showsDAT { dat(agenda) }
                if let banner = agenda.banner { bannerView(banner) }
            }
            .padding(10)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            .onChange(of: agenda.current) { if agenda.current > 0 { showsDAT = false } }
        }
    }

    private func dat(_ agenda: MeetingAgenda) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            (Text("Doel: ").bold() + Text(agenda.goal))
            ForEach(Array(agenda.items.enumerated()), id: \.element.id) { index, item in
                HStack(spacing: 6) {
                    Image(systemName: index < agenda.current ? "checkmark.circle.fill"
                                      : index == agenda.current ? "arrow.right.circle.fill" : "circle")
                        .foregroundStyle(index == agenda.current ? Color.accentColor : .secondary)
                    Text("\(index + 1). \(item.title)").bold(index == agenda.current)
                    Text("\(Int(item.minutes)) min").monospacedDigit()
                    if item.priority == "must" {
                        Text("must").font(.caption.bold()).foregroundStyle(.orange)
                    }
                }
            }
            (Text("Tijd: ").bold() + Text("\(Int(agenda.totalMinutes)) minuten"))
            Text("“Wil jij nog iets toevoegen?”").italic()
            (Text("Minimum for you: ").bold() + Text(agenda.minimum))
                .font(.callout)
                .padding(.top, 2)
        }
        .font(.body)
        .textSelection(.enabled)
    }

    private func bannerView(_ banner: MeetingAgenda.Banner) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("⏭ \(banner.title)").font(.title3.bold())
                Spacer()
                Button { assistant.dismissBanner() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .help("Dismiss")
            }
            ForEach(banner.options) { option in
                (Text("\(option.label): ").bold() + Text(option.say))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .textSelection(.enabled)
        .padding(10)
        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
    }
}
