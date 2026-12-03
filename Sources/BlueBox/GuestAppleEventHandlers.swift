import Graphite

/// Guest handler identities stored in Graphite's application/system dispatch tables.
/// Procedures are opaque guest UPP addresses; they are never cast to native function pointers.
final class GuestAppleEventHandlers {
    private let dispatcher = AppleEventDispatcher()

    func install(eventClass: UInt32, eventID: UInt32, procedure: UInt32,
                 referenceConstant: UInt32, isSystem: Bool) throws(MacError) {
        guard procedure != 0, procedure & 1 == 0 else { throw .parameter }
        dispatcher.install(AppleEventDispatcher.Entry(
            eventClass: FourCharCode(eventClass), eventID: FourCharCode(eventID), isSystem: isSystem,
            procedure: UInt(procedure), referenceConstant: UInt(referenceConstant), handler: { _, _ throws(MacError) in
                // ToolboxRuntime schedules guest execution; Graphite must never call a guest address natively.
                throw .unimplemented
            }
        ))
    }

    /// AEInstallCoercionHandler. The handler is kept so the install succeeds; the guest's routine isn't
    /// called yet, so a coercion that needs it is unimplemented.
    func installCoercion(from: UInt32, to: UInt32, procedure: UInt32) throws(MacError) {
        guard procedure != 0, procedure & 1 == 0 else { throw .parameter }
        dispatcher.coercions.install(from: FourCharCode(from), to: FourCharCode(to)) { _, _ throws(MacError) in
            throw .unimplemented
        }
    }

    func handler(for event: AppleEvent) -> AppleEventDispatcher.Entry? {
        dispatcher.handler(eventClass: event.eventClass, eventID: event.eventID)
    }

    func entry(eventClass: UInt32, eventID: UInt32, isSystem: Bool) -> AppleEventDispatcher.Entry? {
        dispatcher.entry(eventClass: FourCharCode(eventClass), eventID: FourCharCode(eventID), isSystem: isSystem)
    }

    func remove(eventClass: UInt32, eventID: UInt32, procedure: UInt32, isSystem: Bool) throws(MacError) {
        try dispatcher.remove(eventClass: FourCharCode(eventClass), eventID: FourCharCode(eventID),
                              procedure: UInt(procedure), isSystem: isSystem)
    }
}
