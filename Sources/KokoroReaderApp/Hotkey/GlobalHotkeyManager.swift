import Foundation
import Carbon

/// Registers system-wide macOS hotkeys using Carbon `RegisterEventHotKey`.
/// Unlike `CGEventTap`, this requires NO extra Input Monitoring permission.
@MainActor
public final class GlobalHotkeyManager {
    private nonisolated static let signature: OSType = 0x4B4F4B4F // 'KOKO'

    private var eventHandlerRef: EventHandlerRef?
    private var nextID: UInt32 = 1
    private var entries: [UInt32: (ref: EventHotKeyRef, handler: () -> Void)] = [:]

    public init() {}

    deinit {
        for entry in entries.values {
            UnregisterEventHotKey(entry.ref)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    /// Registers a global hotkey and returns its handle ID, or `nil` if registration failed.
    @discardableResult
    public func register(
        keyCode: UInt32,
        modifiers: UInt32,
        onTrigger: @escaping () -> Void
    ) -> UInt32? {
        guard ensureEventHandlerInstalled() else { return nil }

        let id = allocateID()
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        var hotKeyRef: EventHotKeyRef?
        let regStatus = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        guard regStatus == noErr, let ref = hotKeyRef else {
            return nil
        }

        entries[id] = (ref: ref, handler: onTrigger)
        return id
    }

    /// Unregisters a single previously registered hotkey.
    public func unregister(id: UInt32) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        UnregisterEventHotKey(entry.ref)
    }

    /// Unregisters all hotkeys and tears down the Carbon event handler.
    public func unregisterAll() {
        for entry in entries.values {
            UnregisterEventHotKey(entry.ref)
        }
        entries.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    private func allocateID() -> UInt32 {
        var candidate = nextID
        if candidate == 0 { candidate = 1 }
        while entries[candidate] != nil {
            candidate &+= 1
            if candidate == 0 { candidate = 1 }
        }
        nextID = candidate &+ 1
        if nextID == 0 { nextID = 1 }
        return candidate
    }

    private func ensureEventHandlerInstalled() -> Bool {
        if eventHandlerRef != nil { return true }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let userData = userData, let event = event else { return noErr }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr, hotKeyID.signature == GlobalHotkeyManager.signature else {
                    return noErr
                }
                let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                let triggeredID = hotKeyID.id
                DispatchQueue.main.async {
                    manager.handleTriggered(id: triggeredID)
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )
        return installStatus == noErr
    }

    private func handleTriggered(id: UInt32) {
        entries[id]?.handler()
    }
}
