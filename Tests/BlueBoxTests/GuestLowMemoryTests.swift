import Graphite
import Testing
@testable import BlueBox

/// The mouse's low-memory globals: what is written there, and what a program's own writes mean.
@Suite struct GuestLowMemoryTests {
    @Test func theMouseIsThreePoints() {
        // MTemp, RawMouse and Mouse, each v then h.
        let bytes = GuestLowMemory.mouseBytes(Point(v: 3, h: 0x104))
        #expect(bytes == [0, 3, 1, 4, 0, 3, 1, 4, 0, 3, 1, 4])
        #expect(bytes.count == GuestLowMemory.mouseByteCount)
        #expect(GuestLowMemory.mouseBytes(Point(v: -1, h: 0)).prefix(4) == [0xFF, 0xFF, 0, 0])
    }

    @Test func aMouseTheProgramMovedIsWhereRawMouseSays() {
        let from = Point(v: 10, h: 20)
        var bytes = GuestLowMemory.mouseBytes(from)
        // RawMouse is the second point.
        bytes.replaceSubrange(4 ..< 8, with: [0, 50, 0, 60])
        #expect(GuestLowMemory.movedMouse(mouse: bytes, cursorNew: 0xFF, from: from) == Point(v: 50, h: 60))
        // CrsrNew isn't set: nobody moved it.
        #expect(GuestLowMemory.movedMouse(mouse: bytes, cursorNew: 0, from: from) == nil)
    }

    @Test func aMouseLeftWhereItWasHasNotMoved() {
        let from = Point(v: 10, h: 20)
        var bytes = GuestLowMemory.mouseBytes(from)
        #expect(GuestLowMemory.movedMouse(mouse: bytes, cursorNew: 1, from: from) == nil)
        // Only RawMouse is looked at.
        bytes.replaceSubrange(0 ..< 4, with: [0, 1, 0, 2])
        bytes.replaceSubrange(8 ..< 12, with: [0, 1, 0, 2])
        #expect(GuestLowMemory.movedMouse(mouse: bytes, cursorNew: 1, from: from) == nil)
        // Fewer bytes than the three points say nothing.
        #expect(GuestLowMemory.movedMouse(mouse: [0, 50, 0, 60], cursorNew: 1, from: from) == nil)
    }
}
