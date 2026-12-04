import Carbon

/// A system-wide keyboard shortcut. Carbon's RegisterEventHotKey works from any app and,
/// unlike watching all key presses, needs no Accessibility permission.
@MainActor
final class HotKey {
    static let startStopDescription = "⌃⌥⌘R"
    static let helpDescription = "⌃⌥⌘H"

    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let id: UInt32
    private let action: () -> Void

    /// ⌃⌥⌘R: start or stop recording.
    static func startStop(action: @escaping () -> Void) -> HotKey {
        HotKey(keyCode: kVK_ANSI_R, id: 1, description: startStopDescription, action: action)
    }

    /// ⌃⌥⌘H: live assist, help me now.
    static func help(action: @escaping () -> Void) -> HotKey {
        HotKey(keyCode: kVK_ANSI_H, id: 2, description: helpDescription, action: action)
    }

    /// Registers ⌃⌥⌘ plus the key. Logs and does nothing if another app already uses it.
    private init(keyCode: Int, id: UInt32, description: String, action: @escaping () -> Void) {
        self.id = id
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
            var pressed = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
            // Every shortcut's handler sees every press; pass on the ones that belong to another.
            guard MainActor.assumeIsolated({ pressed.id == hotKey.id }) else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated { hotKey.action() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)

        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(controlKey | optionKey | cmdKey),
                                         EventHotKeyID(signature: 0x5245_4352, id: id),  // "RECR"
                                         GetApplicationEventTarget(), 0, &ref)
        Log.info(status == noErr ? "Shortcut \(description) registered"
                                 : "Shortcut \(description) unavailable (\(status))")
    }
}
