import CMORA
import Graphite
import Testing
@testable import BlueBox

/// A parameter asked for as a list, and an item of a list read into a buffer: how a program reads the
/// files of an 'odoc' event it sent itself.
@Suite struct GuestAppleEventListTests {
    private typealias Guest = GuestControlTests.Guest

    private let wildCard: UInt32 = 0x2A2A_2A2A, list: UInt32 = 0x6C69_7374, direct: UInt32 = 0x2D2D_2D2D
    private let long: UInt32 = 0x6C6F_6E67, text: UInt32 = 0x5445_5854

    /// An event at 0x208 whose direct parameter is the long 0x12345678.
    private func event(_ guest: Guest) {
        #expect(guest.call("AECreateDesc", [0x6E75_6C6C, 0, 0, 0x200]) == 0)
        #expect(guest.call("AECreateAppleEvent", [0x6165_7674, 0x6F64_6F63, 0x200, 0x1234, 0, 0x208]) == 0)
        _ = guest.write(0x300, [0x12, 0x34, 0x56, 0x78])
        #expect(guest.call("AEPutParamPtr", [0x208, direct, long, 0x300, 4]) == 0)
    }

    @Test func aParameterAskedForAsAListIsAListOfItself() throws {
        let guest = try Guest()
        event(guest)
        #expect(guest.call("AEGetParamDesc", [0x208, direct, list, 0x220]) == 0)
        #expect(guest.long(0x220) == list)
        #expect(guest.call("AECountItems", [0x220, 0x310]) == 0)
        #expect(guest.long(0x310) == 1)

        // AEGetNthPtr(list, index, desiredType, keyword, typeCode, dataPtr, maximumSize, actualSize): the
        // eighth argument is in r10.
        #expect(guest.call("AEGetNthPtr", [0x220, 1, long, 0x320, 0x324, 0x330, 4, 0x328]) == 0)
        #expect(guest.long(0x324) == long && guest.long(0x328) == 4)
        #expect(guest.read(0x330, 4)! == [0x12, 0x34, 0x56, 0x78])
        // No more than the buffer holds is written, though the whole size is told.
        _ = guest.write(0x340, [0, 0, 0, 0])
        #expect(guest.call("AEGetNthPtr", [0x220, 1, wildCard, 0, 0x324, 0x340, 2, 0x328]) == 0)
        #expect(guest.read(0x340, 4)! == [0x12, 0x34, 0, 0] && guest.long(0x328) == 4)
        // There is no second item.
        #expect(Int32(bitPattern: guest.call("AEGetNthPtr", [0x220, 2, wildCard, 0, 0x324, 0x340, 4, 0x328])) != 0)
    }

    @Test func aParameterIsCoercedToTheTypeAskedFor() throws {
        let guest = try Guest()
        event(guest)
        // The same type, or any: as it is.
        #expect(guest.call("AEGetParamDesc", [0x208, direct, wildCard, 0x220]) == 0)
        #expect(guest.long(0x220) == long)
        // A long as text is its digits.
        #expect(guest.call("AEGetParamPtr", [0x208, direct, text, 0x324, 0x330, 16, 0x328]) == 0)
        #expect(guest.long(0x324) == text)
        let count = Int(guest.long(0x328))
        #expect(String(decoding: guest.read(0x330, count)!, as: UTF8.self) == "305419896")
        // What can't be made of it is errAECoercionFail.
        #expect(Int32(bitPattern: guest.call("AEGetParamDesc", [0x208, direct, 0x6673_7320, 0x228])) == -1700)
    }
}
