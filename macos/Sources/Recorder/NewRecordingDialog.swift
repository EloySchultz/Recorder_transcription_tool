import AppKit

/// A small pop-up asking for the meeting title and what to capture before a recording starts.
/// It is a non-activating panel (like Spotlight): activating Recorder would bring its main window
/// along from behind other apps.
@MainActor
final class NewRecordingDialog: NSObject {
    struct Choice {
        let title: String
        let systemAudio: Bool
        let microphone: Bool
        let roomSpeakers: Bool
        /// CMS: transcribe live and suggest answers, using the notes in `notesFolder`.
        let liveAssist: Bool
        let notesFolder: URL?
    }

    private static var current: NewRecordingDialog?

    private let panel: NSPanel
    private let titleField = NSTextField()
    private let systemCheckbox = NSButton(checkboxWithTitle: "Online (system)", target: nil, action: nil)
    private let micCheckbox = NSButton(checkboxWithTitle: "Offline (room)", target: nil, action: nil)
    private let roomCheckbox = NSButton(checkboxWithTitle: "Group", target: nil, action: nil)
    private let liveCheckbox = NSButton(checkboxWithTitle: "Live assist", target: nil, action: nil)
    private let notesButton = NSButton(title: "Notes folder…", target: nil, action: nil)
    private var notesFolder = UserDefaults.standard.url(forKey: "cmsNotesFolder")
    private let okButton = NSButton(title: "OK", target: nil, action: nil)
    private let completion: (Choice) -> Void

    /// Shows the pop-up; `completion` runs only when OK is pressed. Brings back an already open pop-up.
    static func show(completion: @escaping (Choice) -> Void) {
        if let current {
            current.panel.makeKeyAndOrderFront(nil)
            return
        }
        current = NewRecordingDialog(completion: completion)
        current?.panel.makeKeyAndOrderFront(nil)
    }

    private init(completion: @escaping (Choice) -> Void) {
        self.completion = completion
        panel = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()

        titleField.placeholderString = "Title"
        systemCheckbox.state = .on
        systemCheckbox.toolTip = "Record what the Mac plays, such as the other side of a Teams or Zoom call."
        micCheckbox.state = .on
        micCheckbox.toolTip = "Record the Mac's microphone: you and anyone in the room with you."
        roomCheckbox.state = .on
        roomCheckbox.toolTip = "Several people share the microphone: tell their voices apart."
        for checkbox in [systemCheckbox, micCheckbox] {
            checkbox.target = self
            checkbox.action = #selector(sourcesChanged)
        }

        liveCheckbox.state = UserDefaults.standard.bool(forKey: "cmsLiveAssist") ? .on : .off
        liveCheckbox.toolTip = "Transcribe while recording and suggest what to say when you're asked something (sends the conversation and your notes to Claude)."
        liveCheckbox.target = self
        liveCheckbox.action = #selector(sourcesChanged)
        notesButton.target = self
        notesButton.action = #selector(chooseNotes)
        notesButton.bezelStyle = .inline
        updateNotesButton()

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        let ok = okButton
        ok.target = self
        ok.action = #selector(self.ok)
        ok.keyEquivalent = "\r"
        let buttonRow = NSStackView(views: [NSView(), cancel, ok])
        cancel.widthAnchor.constraint(equalTo: ok.widthAnchor).isActive = true
        ok.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true

        // Group belongs to Offline: indent it underneath.
        let groupRow = NSStackView(views: [roomCheckbox])
        groupRow.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)

        let liveRow = NSStackView(views: [liveCheckbox, notesButton])

        let stack = NSStackView(views: [titleField, systemCheckbox, micCheckbox, groupRow, liveRow, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(6, after: micCheckbox)
        stack.setCustomSpacing(16, after: liveRow)
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        titleField.widthAnchor.constraint(equalToConstant: 280).isActive = true
        buttonRow.widthAnchor.constraint(equalTo: titleField.widthAnchor).isActive = true

        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        // Recorder usually isn't the active app, so keep the pop-up above other apps' windows.
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = stack
        panel.initialFirstResponder = titleField
        panel.center()
    }

    @objc private func ok() {
        let choice = Choice(title: titleField.stringValue.trimmingCharacters(in: .whitespaces),
                            systemAudio: systemCheckbox.state == .on,
                            microphone: micCheckbox.state == .on,
                            roomSpeakers: micCheckbox.state == .on && roomCheckbox.state == .on,
                            liveAssist: liveCheckbox.state == .on,
                            notesFolder: notesFolder)
        UserDefaults.standard.set(liveCheckbox.state == .on, forKey: "cmsLiveAssist")
        close()
        completion(choice)
    }

    /// Group only applies to the microphone, and there has to be something to record.
    @objc private func sourcesChanged() {
        roomCheckbox.isEnabled = micCheckbox.state == .on
        okButton.isEnabled = micCheckbox.state == .on || systemCheckbox.state == .on
        notesButton.isEnabled = liveCheckbox.state == .on
    }

    @objc private func chooseNotes() {
        let open = NSOpenPanel()
        open.canChooseDirectories = true
        open.canChooseFiles = false
        open.prompt = "Use for live assist"
        open.message = "Choose the folder (or Obsidian vault) with notes for this meeting."
        open.directoryURL = notesFolder
        open.level = .modalPanel
        open.begin { [weak self] response in
            guard let self, response == .OK, let url = open.url else { return }
            notesFolder = url
            UserDefaults.standard.set(url, forKey: "cmsNotesFolder")
            updateNotesButton()
        }
    }

    private func updateNotesButton() {
        notesButton.title = notesFolder.map { "Notes: \($0.lastPathComponent)" } ?? "Notes folder…"
        notesButton.isEnabled = liveCheckbox.state == .on
    }

    @objc private func cancel() {
        close()
    }

    private func close() {
        panel.orderOut(nil)
        Self.current = nil
    }
}
