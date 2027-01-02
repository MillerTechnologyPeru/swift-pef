import Graphite
import Testing
@testable import BlueBox

/// Delay, and events a program posts itself.
@Suite struct GuestPostedEventTests {
    private typealias Guest = GuestControlTests.Guest

    /// keyDown events only, so that none the system makes is in the way.
    private let keyDownMask: UInt32 = 0x0008

    @Test func delayGivesTheTimeAwayAndSaysWhatItIsAfter() throws {
        let guest = try Guest()
        guest.runtime = ToolboxRuntime(ticks: { 4321 })
        var waited: [UInt32] = []
        guest.runtime.idle = { waited.append($0) }
        guest.call("Delay", [30, 0x300])
        #expect(waited == [30])
        #expect(guest.long(0x300) == 4321)
    }

    @Test func aPostedEventIsTheNextOne() throws {
        let guest = try Guest()
        guest.runtime = ToolboxRuntime(ticks: { 77 })
        #expect(guest.call("PostEvent", [3, 0x0141]) == 0)
        // EventAvail leaves it in the queue.
        #expect(guest.call("EventAvail", [keyDownMask, 0x380]) == 1)
        #expect(guest.call("GetNextEvent", [keyDownMask, 0x380]) == 1)
        // what, message and when.
        #expect(guest.read(0x380, 10)! == [0, 3, 0, 0, 1, 0x41, 0, 0, 0, 77])
        #expect(guest.call("GetNextEvent", [keyDownMask, 0x380]) == 0)
    }

    @Test func aQueueElementIsGivenForAnEvent() throws {
        let guest = try Guest()
        #expect(guest.call("PPostEvent", [3, 0x0141, 0x300]) == 0)
        let element = guest.long(0x300)
        #expect(element != 0)
        // The link, then evQType, then the event's record.
        let bytes = guest.read(element, Int(GuestPostedEvent.byteCount))!
        #expect(Array(bytes[0 ..< 12]) == [0, 0, 0, 0, 0, 4, 0, 3, 0, 0, 1, 0x41])
        #expect(GuestPostedEvent.event(bytes).what == 3)
    }

    @Test(arguments: ["WaitNextEvent", "GetNextEvent"])
    func theEventIsAsTheProgramLeftItsElement(call: String) throws {
        let guest = try Guest()
        guest.call("PPostEvent", [3, 0x0141, 0x300])
        let element = guest.long(0x300)
        // The program says which key, where and with which modifier keys.
        _ = guest.write(element + 8, [0, 0, 2, 0x42])
        _ = guest.write(element + 16, [0, 7, 0, 9])
        _ = guest.write(element + 20, [0x01, 0x00])
        #expect(guest.call(call, [keyDownMask, 0x380, 0, 0]) == 1)
        let record = guest.read(0x380, 16)!
        #expect(Array(record[0 ..< 6]) == [0, 3, 0, 0, 2, 0x42])
        #expect(Array(record[10 ..< 16]) == [0, 7, 0, 9, 0x01, 0x00])
        // It is posted once.
        #expect(guest.call(call, [keyDownMask, 0x380, 0, 0]) == 0)
    }

    @Test func anElementRoundTripsAnEvent() {
        let event = ClassicEvent(what: 1, message: 0x1234_5678, when: 99, location: Point(v: -3, h: 400), modifiers: 0x0280)
        let bytes = GuestPostedEvent.bytes(event)
        #expect(bytes.count == Int(GuestPostedEvent.byteCount))
        let back = GuestPostedEvent.event(bytes)
        #expect(back.what == 1 && back.message == 0x1234_5678 && back.when == 99)
        #expect(back.where_ == Point(v: -3, h: 400) && back.modifiers == 0x0280)
    }
}
