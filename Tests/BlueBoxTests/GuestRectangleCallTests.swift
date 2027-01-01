import Graphite
import Testing
@testable import BlueBox

/// UnionRect, the point arithmetic and PinRect, which need no port, and StyledLineBreak, which measures
/// with the current port's font.
@Suite struct GuestRectangleCallTests {
    private typealias Guest = GuestControlTests.Guest

    private func words(_ guest: Guest, _ address: UInt32, _ count: Int) -> [Int16] {
        let bytes = guest.read(address, count * 2)!
        return (0 ..< count).map { Int16(bitPattern: GuestPortCodec.word(bytes, $0 * 2)) }
    }

    private func put(_ guest: Guest, _ values: [Int16], at address: UInt32) {
        _ = guest.write(address, values.flatMap { GuestPortCodec.bytes(UInt16(bitPattern: $0)) })
    }

    /// A point passed by value: v in the high half.
    private func point(_ v: Int16, _ h: Int16) -> UInt32 {
        UInt32(UInt16(bitPattern: v)) << 16 | UInt32(UInt16(bitPattern: h))
    }

    @Test func aUnionHoldsBothRectangles() throws {
        let guest = try Guest()
        put(guest, [0, 0, 10, 10], at: 0x300)
        put(guest, [5, -5, 20, 30], at: 0x308)
        guest.call("UnionRect", [0x300, 0x308, 0x310])
        #expect(words(guest, 0x310, 4) == [0, -5, 20, 30])
        // The sources are left alone.
        #expect(words(guest, 0x300, 4) == [0, 0, 10, 10])
    }

    @Test func pointsAreAddedAndSubtracted() throws {
        let guest = try Guest()
        put(guest, [10, 20], at: 0x300)
        guest.call("AddPt", [point(1, -2), 0x300])
        #expect(words(guest, 0x300, 2) == [11, 18])
        guest.call("SubPt", [point(11, 8), 0x300])
        #expect(words(guest, 0x300, 2) == [0, 10])
        // The sums wrap.
        put(guest, [32767, 0], at: 0x300)
        guest.call("AddPt", [point(1, 0), 0x300])
        #expect(words(guest, 0x300, 2) == [-32768, 0])
    }

    @Test func aPointIsPinnedInsideARectangle() throws {
        let guest = try Guest()
        put(guest, [0, 0, 10, 20], at: 0x300)
        // The last row and column are the bottom and right edges less one.
        #expect(guest.call("PinRect", [0x300, point(50, 5)]) == point(9, 5))
        #expect(guest.call("PinRect", [0x300, point(-3, 40)]) == point(0, 19))
        #expect(guest.call("PinRect", [0x300, point(4, 7)]) == point(4, 7))
    }

    /// A window's port and the text "aaa bbb" at 0x400; returns the guest and TextWidth of the text's prefixes.
    private func lineOfText() throws -> (Guest, (UInt32) -> Int32) {
        let guest = try Guest()
        guest.call("SetPort", [guest.window()])
        _ = guest.write(0x400, Array("aaa bbb".utf8))
        return (guest, { count in Int32(Int16(truncatingIfNeeded: guest.call("TextWidth", [0x400, 0, count]))) })
    }

    @Test func aRunThatFitsLeavesTheRestOfTheLine() throws {
        let (guest, width) = try lineOfText()
        let whole = width(7)
        #expect(whole > 0)
        // The line's width, a Fixed, and a nonzero offset for the line's first run.
        _ = guest.write(0x300, GuestPortCodec.bytes(UInt32(bitPattern: (whole + 10) << 16)))
        _ = guest.write(0x304, [0, 0, 0, 1])
        // The run ends before the line does.
        #expect(guest.call("StyledLineBreak", [0x400, 7, 0, 7, 0, 0x300, 0x304]) == 2)
        #expect(guest.long(0x300) == 10 << 16)
        #expect(guest.long(0x304) == 7)
    }

    @Test func aRunTooLongBreaksAfterTheSpace() throws {
        let (guest, width) = try lineOfText()
        // Room for "aaa bb" less a pixel.
        _ = guest.write(0x300, GuestPortCodec.bytes(UInt32(bitPattern: (width(6) - 1) << 16)))
        _ = guest.write(0x304, [0, 0, 0, 1])
        // A break at a word's start: the second word goes on the next line.
        #expect(guest.call("StyledLineBreak", [0x400, 7, 0, 7, 0, 0x300, 0x304]) == 0)
        #expect(guest.long(0x304) == 4)
        // The line is full.
        #expect(guest.long(0x300) == 0)
    }

    @Test func aRunOutsideItsTextIsNotServed() throws {
        let (guest, _) = try lineOfText()
        _ = guest.write(0x300, [0, 100, 0, 0])
        #expect(!guest.serves("StyledLineBreak", [0x400, 7, 5, 3, 0, 0x300, 0x304]).served)
        #expect(!guest.serves("StyledLineBreak", [0x400, 7, 0, 9, 0, 0x300, 0x304]).served)
    }
}
