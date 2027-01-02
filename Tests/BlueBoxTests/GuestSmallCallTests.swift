import Graphite
import Testing
@testable import BlueBox

/// Calls with short answers: the Appearance Manager's, string comparison, dragging an outline, text
/// service documents.
@Suite struct GuestSmallCallTests {
    private typealias Guest = GuestControlTests.Guest

    @Test func theAppearanceCallsAProgramMakesAreAnswered() throws {
        let guest = try Guest()
        let window = guest.window()
        #expect(guest.call("RegisterAppearanceClient") == 0)
        #expect(guest.call("SetMenuItemModifiers", [0x1234, 1, 2]) == 0)
        let control = guest.call("GetNewControl", [129, window])
        guest.call("SetPort", [window])
        guest.call("DrawControlInCurrentPort", [control])
        // A window that is no dialog has no item that is a control.
        #expect(Int32(bitPattern: guest.call("GetDialogItemAsControl", [window, 1, 0x300])) == -5603)
        #expect(guest.long(0x300) == 0)
    }

    @Test func stringsCompareByTheirLettersThenTheirCase() throws {
        let guest = try Guest()
        _ = guest.window()
        _ = guest.write(0x300, [5] + Array("Apple".utf8))
        _ = guest.write(0x320, [5] + Array("apple".utf8))
        _ = guest.write(0x340, [4] + Array("Pear".utf8))
        // Equal is the same letters in the same case; the order is by the letters first.
        #expect(guest.call("IUEqualPString", [0x300, 0x300, 0]) == 0)
        #expect(guest.call("IUEqualPString", [0x300, 0x320, 0]) != 0)
        #expect(guest.call("IUEqualPString", [0x300, 0x340, 0]) != 0)
        #expect(Int16(truncatingIfNeeded: guest.call("IUCompPString", [0x320, 0x340, 0])) == -1)
        #expect(Int16(truncatingIfNeeded: guest.call("IUCompPString", [0x300, 0x340, 0])) == -1)
        #expect(Int16(truncatingIfNeeded: guest.call("IUCompPString", [0x340, 0x300, 0])) == 1)
    }

    @Test func draggingAnOutlineAnswersHowFarThePointerWent() throws {
        let guest = try Guest()
        _ = guest.window()
        // The limit and slop rectangles: all of a screen.
        _ = guest.write(0x300, [0, 0, 0, 0, 1, 224, 2, 128])
        let region = guest.call("NewRgn")
        func drag(to end: Point, axis: UInt32 = 0) -> UInt32 {
            var polls: [[HostInput]] = [[.mouseMoved(end)], [.mouseButton(end, down: false)]]
            guest.runtime.waitForInput = { polls.isEmpty ? nil : polls.removeFirst() }
            guest.runtime.receive(.mouseButton(Point(v: 100, h: 100), down: true))
            return guest.call("DragGrayRgn", [region, 100 << 16 | 100, 0x300, 0x300, axis, 0])
        }
        #expect(drag(to: Point(v: 130, h: 250)) == 30 << 16 | 150)
        // Up and to the left is negative, each half a word.
        #expect(drag(to: Point(v: 90, h: 60)) == 0xFFF6_FFD8)
        // hAxisOnly.
        #expect(drag(to: Point(v: 130, h: 250), axis: 1) == 150)
        // Let go outside the slop rectangle: nowhere.
        _ = guest.write(0x300, [0, 0, 0, 0, 0, 120, 0, 120])
        #expect(drag(to: Point(v: 300, h: 300)) == 0x8000_8000)
    }

    @Test func textServiceDocumentsAreMadeAndDoNothing() throws {
        let guest = try Guest()
        _ = guest.window()
        #expect(guest.call("NewTSMDocument", [1, 0x300, 0x310, 0]) == 0)
        let first = guest.long(0x310)
        #expect(guest.call("NewTSMDocument", [1, 0x300, 0x314, 0]) == 0)
        #expect(first != 0 && guest.long(0x314) != first)
        #expect(guest.call("ActivateTSMDocument", [first]) == 0)
        #expect(guest.call("DeleteTSMDocument", [first]) == 0)
    }
}
