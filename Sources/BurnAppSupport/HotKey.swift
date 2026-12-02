// The global hotkey (Cmd+8), the original Control app's CarbonHotKeyRegistrar pattern: RegisterEventHotKey with an exclusive
// claim, fired on key release, matched by our own signature and id, run on the main actor.
import Carbon
import Foundation

enum HotKeyIdentity {
    static let signature: OSType = 0x4255_524E  // "BURN"

    static func matches(signature: OSType, id: UInt32, activeID: UInt32?) -> Bool {
        signature == self.signature && id == activeID
    }
}

public enum HotKeyError: Error, Equatable {
    case eventHandler(OSStatus)
    case registration(OSStatus)
    case alreadyRegistered
}

/// The 8 key on ANSI layouts (kVK_ANSI_8).
public let KEY_8: UInt32 = 28

@MainActor
public final class HotKey {
    private var eventHandler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var activeID: UInt32?
    private var nextID: UInt32 = 1
    private var action: (@MainActor () -> Void)?

    public init() {}

    /// Claims Cmd+`keyCode` for `action`. One at a time.
    public func register(keyCode: UInt32 = KEY_8, modifiers: UInt32 = UInt32(cmdKey), action: @escaping @MainActor () -> Void) throws {
        guard hotKey == nil else { throw HotKeyError.alreadyRegistered }
        try installEventHandlerIfNeeded()
        let id = nextID
        nextID = nextID == .max ? 1 : nextID + 1
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode, modifiers, EventHotKeyID(signature: HotKeyIdentity.signature, id: id), GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive),
            &reference)
        guard status == noErr, let reference else { throw HotKeyError.registration(status) }
        hotKey = reference
        activeID = id
        self.action = action
    }

    public func shutdown() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        activeID = nil
        action = nil
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    private func installEventHandlerIfNeeded() throws {
        guard eventHandler == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
                guard status == noErr, identifier.signature == HotKeyIdentity.signature else { return OSStatus(eventNotHandledErr) }
                let owner = Unmanaged<HotKey>.fromOpaque(context).takeUnretainedValue()
                Task { @MainActor in owner.receive(identifier) }
                return noErr
            }, 1, &eventType, context, &eventHandler)
        guard status == noErr else { throw HotKeyError.eventHandler(status) }
    }

    private func receive(_ identifier: EventHotKeyID) {
        guard HotKeyIdentity.matches(signature: identifier.signature, id: identifier.id, activeID: activeID) else { return }
        action?()
    }
}
