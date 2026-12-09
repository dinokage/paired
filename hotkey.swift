// ⌃⌥⌘P from any app opens the phone, or closes it if it's already in front. Uses the system hot key service,
// which needs no Accessibility permission.
import AppKit
import Carbon.HIToolbox

enum HotKey {
    private static var action: () -> Void = {}

    static func register(_ run: @escaping () -> Void) {
        action = run
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { HotKey.action() }
            return noErr
        }, 1, &pressed, nil, nil)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(controlKey | optionKey | cmdKey),
                                         EventHotKeyID(signature: 0x5052_4544, id: 1), GetApplicationEventTarget(), 0, &ref)
        if status != noErr { clog("shortcut ⌃⌥⌘P not available (\(status))") }
    }
}
