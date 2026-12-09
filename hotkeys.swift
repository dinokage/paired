// System-wide shortcuts that work from any app (macOS's global hot keys: no extra permissions needed).
// Plain ⌘U / ⌘L stay inside Paired's own window: other apps already use them (underline, a browser's address bar).
//   ⌥⌘U  unlock the phone with Touch ID      ⌥⌘L  lock the phone      ⌥⌘P  show the phone's window
import Carbon
import AppKit

final class HotKeys {
    private var refs: [EventHotKeyRef?] = []
    private var actions: [UInt32: () -> Void] = [:]
    private var handler: EventHandlerRef?

    func register(_ keyCode: Int, _ id: UInt32, _ action: @escaping () -> Void) {
        actions[id] = action
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x5061_6972), id: id)   // 'Pair'
        RegisterEventHotKey(UInt32(keyCode), UInt32(cmdKey | optionKey), hotKeyID, GetApplicationEventTarget(), 0, &ref)
        refs.append(ref)
    }

    func start() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
            guard let event, let data else { return noErr }
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let me = Unmanaged<HotKeys>.fromOpaque(data).takeUnretainedValue()
            DispatchQueue.main.async { me.actions[id.id]?() }
            return noErr
        }, 1, &spec, me, &handler)
    }
}
