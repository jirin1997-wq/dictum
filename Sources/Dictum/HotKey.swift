import Carbon.HIToolbox

/// Global push-to-talk hotkey via Carbon. Needs no Input Monitoring permission.
/// Every instance has its own `id`, so each handler reacts only to its own hotkey.
final class HotKey {
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?

    private let id: UInt32
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    init(id: UInt32) {
        self.id = id
    }

    /// Default: Option + Space (hold to dictate).
    func register(keyCode: UInt32 = UInt32(kVK_Space), modifiers: UInt32 = UInt32(optionKey)) {
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData -> OSStatus in
            guard let userData, let event else { return noErr }
            let hk = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
            var fired = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &fired)
            guard fired.id == hk.id else { return noErr }
            switch GetEventKind(event) {
            case UInt32(kEventHotKeyPressed): hk.onPress?()
            case UInt32(kEventHotKeyReleased): hk.onRelease?()
            default: break
            }
            return noErr
        }, specs.count, &specs, selfPtr, &handlerRef)

        let hotKeyID = EventHotKeyID(signature: OSType(0x484C4B59), id: id) // 'HLKY'
        RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        hotKeyRef = nil
        handlerRef = nil
    }
}
