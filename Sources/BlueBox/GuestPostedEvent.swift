import Graphite

/// An element of the event queue, EvQEl, as PPostEvent gives one: the link and type of any queue's element,
/// then the event's record.
enum GuestPostedEvent {
    static let byteCount: Int32 = 22
    /// evQType, the type of the event queue's elements.
    static let queueType: UInt16 = 4

    static func bytes(_ event: ClassicEvent) -> [UInt8] {
        [0, 0, 0, 0] + GuestPortCodec.bytes(queueType) + GuestPortCodec.bytes(event.what)
            + GuestPortCodec.bytes(event.message) + GuestPortCodec.bytes(event.when)
            + GuestPortCodec.bytes(event.where_) + GuestPortCodec.bytes(event.modifiers)
    }

    static func event(_ bytes: [UInt8]) -> ClassicEvent {
        ClassicEvent(what: GuestPortCodec.word(bytes, 6), message: GuestPortCodec.long(bytes, 8),
                     when: GuestPortCodec.long(bytes, 12),
                     location: Point(v: Int16(bitPattern: GuestPortCodec.word(bytes, 16)),
                                     h: Int16(bitPattern: GuestPortCodec.word(bytes, 18))),
                     modifiers: GuestPortCodec.word(bytes, 20))
    }
}
