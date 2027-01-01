import Graphite

/// The low-memory globals programs read directly. `Time`: Retro68's headers make GetDateTime a read of it,
/// so no call reaches the Toolbox. The mouse's: a program that moves the cursor itself, as one showing a
/// demonstration does, writes where it goes in MTemp and RawMouse and sets CrsrNew from CrsrCouple. They
/// are brought up to date at each Toolbox call.
enum GuestLowMemory {
    /// Seconds since 1904, local time.
    static let time: UInt32 = 0x020C
    /// MTemp, RawMouse and Mouse: three points, each v then h.
    static let mouse: UInt32 = 0x0828
    static let mouseByteCount = 12
    /// RawMouse's offset among the three.
    static let rawMouseOffset = 4
    /// CrsrNew, set by who moved the mouse, then CrsrCouple, what to set it to.
    static let cursorNew: UInt32 = 0x08CE
    static let cursorByteCount = 2

    static var timeBytes: [UInt8] { GuestPortCodec.bytes(MacDate.now.classicSeconds) }

    /// The three points for a mouse at `point`.
    static func mouseBytes(_ point: Point) -> [UInt8] {
        let one = GuestPortCodec.bytes(point)
        return one + one + one
    }

    /// Where the program moved the mouse to, if it did: CrsrNew is set and RawMouse isn't where the mouse was.
    static func movedMouse(mouse bytes: [UInt8], cursorNew: UInt8, from point: Point) -> Point? {
        guard cursorNew != 0, bytes.count == mouseByteCount else { return nil }
        let raw = Point(v: Int16(bitPattern: GuestPortCodec.word(bytes, rawMouseOffset)),
                        h: Int16(bitPattern: GuestPortCodec.word(bytes, rawMouseOffset + 2)))
        return raw == point ? nil : raw
    }
}
