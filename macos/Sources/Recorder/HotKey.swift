import Carbon

/// A system-wide keyboard shortcut. Carbon's RegisterEventHotKey works from any app and,
/// unlike watching all key presses, needs no Accessibility permission.
@MainActor
final class HotKey {
    static let startStopDescription = "⌃⌥⌘R"

    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    /// Registers ⌃⌥⌘R. Logs and does nothing if another app already uses it.
    init(action: @escaping () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
            MainActor.assumeIsolated { hotKey.action() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)

        let status = RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(controlKey | optionKey | cmdKey),
                                         EventHotKeyID(signature: 0x5245_4352, id: 1),  // "RECR"
                                         GetApplicationEventTarget(), 0, &ref)
        Log.info(status == noErr ? "Shortcut \(Self.startStopDescription) registered"
                                 : "Shortcut \(Self.startStopDescription) unavailable (\(status))")
    }
}
