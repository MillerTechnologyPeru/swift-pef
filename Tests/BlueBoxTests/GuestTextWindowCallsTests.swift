import CMORA
import Graphite
import Testing
@testable import BlueBox

/// The calls BBEdit Lite makes to put up its untitled window: a window from a template, the window list,
/// rectangle and font questions, handle copies, a file's Finder information and the A5 world.
@Suite struct GuestTextWindowCallsTests {
    private final class Guest {
        var memory: [UInt32: UInt8] = [:]
        var runtime: ToolboxRuntime

        init() throws {
            // 'WIND' 128: bounds (40, 10, 140, 210), zoomDocProc, invisible, with a go-away box.
            let template: [UInt8] = [0, 40, 0, 10, 0, 140, 0, 210, 0, 8, 0, 0, 1, 0, 0, 0, 0, 42, 4] + Array("Text".utf8)
            let resources = try ResourceFile(bytes: ResourceMap.write([
                (resource: Resource(type: "WIND", id: 128), bytes: template)
            ]))
            runtime = ToolboxRuntime(resources: resources,
                                     files: [GuestFile(name: PascalString(bytes: Array("Read Me".utf8)), dataFork: [1])])
        }

        func read(_ address: UInt32, _ count: Int) -> [UInt8]? {
            (0 ..< count).map { memory[address &+ UInt32($0)] ?? 0 }
        }
        func write(_ address: UInt32, _ bytes: [UInt8]) -> Bool {
            for (index, byte) in bytes.enumerated() { memory[address &+ UInt32(index)] = byte }
            return true
        }
        @discardableResult
        func call(_ name: String, _ arguments: [UInt32] = []) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                                     frame: &frame, readGuest: read, writeGuest: write), "\(name)")
            return frame.returnGPR
        }
        func long(_ address: UInt32) -> UInt32 { GuestPortCodec.long(read(address, 4)!, 0) }
        func words(_ address: UInt32, _ count: Int) -> [Int16] {
            let bytes = read(address, count * 2)!
            return (0 ..< count).map { Int16(bitPattern: GuestPortCodec.word(bytes, $0 * 2)) }
        }
        func put(_ values: [Int16], at address: UInt32) {
            _ = write(address, values.flatMap { GuestPortCodec.bytes(UInt16(bitPattern: $0)) })
        }

        func start() {
            call("InitGraf", [0x2000])
            call("InitFonts")
            call("InitWindows")
        }
    }

    @Test func aWindowComesFromItsTemplate() throws {
        let guest = try Guest()
        guest.start()
        #expect(guest.call("LMGetWindowList") == 0)
        let window = guest.call("GetNewWindow", [128, 0, 0xFFFF_FFFF])
        #expect(window != 0)
        #expect(guest.call("LMGetWindowList") == window)
        #expect(guest.words(window + 16, 4) == [0, 0, 100, 200])
        #expect(guest.call("GetWRefCon", [window]) == 42)
        guest.call("GetWTitle", [window, 0x300])
        #expect(guest.read(0x300, 5)! == [4] + Array("Text".utf8))
        // It is in the list while still invisible, and no window is in front.
        #expect(guest.call("FrontWindow") == 0)
        #expect(guest.call("GetNewWindow", [129, 0, 0xFFFF_FFFF]) == 0)
    }

    @Test func rectanglesAndPointsAnswerQuestions() throws {
        let guest = try Guest()
        guest.put([0, 0, 10, 10], at: 0x300)
        guest.put([5, 5, 15, 15], at: 0x308)
        #expect(guest.call("EqualRect", [0x300, 0x308]) == 0)
        #expect(guest.call("EqualRect", [0x300, 0x300]) == 1)
        #expect(guest.call("EmptyRect", [0x300]) == 0)
        #expect(guest.call("PtInRect", [9 << 16 | 9, 0x300]) == 1)
        #expect(guest.call("PtInRect", [10 << 16 | 9, 0x300]) == 0)
        #expect(guest.call("SectRect", [0x300, 0x308, 0x310]) == 1)
        #expect(guest.words(0x310, 4) == [5, 5, 10, 10])
        // SetPt takes h then v; a Point is v then h.
        guest.call("SetPt", [0x320, 3, 4])
        #expect(guest.words(0x320, 2) == [4, 3])
        #expect(guest.call("EqualPt", [guest.long(0x320), 4 << 16 | 3]) == 1)
    }

    @Test func textIsMeasuredInThePortsFont() throws {
        let guest = try Guest()
        guest.start()
        let window = guest.call("GetNewWindow", [128, 0, 0xFFFF_FFFF])
        guest.call("SetPort", [window])
        _ = guest.write(0x300, Array("xxab".utf8))
        guest.call("GetFontInfo", [0x310])
        let info = guest.words(0x310, 4)
        #expect(info[0] > 0 && info[1] >= 0 && info[2] > 0)
        let width = guest.call("TextWidth", [0x300, 2, 2])
        #expect(width == guest.call("CharWidth", [UInt32(UInt8(ascii: "a"))])
            + guest.call("CharWidth", [UInt32(UInt8(ascii: "b"))]))
        guest.call("MeasureText", [2, 0x302, 0x320])
        #expect(guest.words(0x320, 3)[0] == 0 && UInt32(guest.words(0x320, 3)[2]) == width)
    }

    @Test func handlesCopyAndGrow() throws {
        let guest = try Guest()
        _ = guest.write(0x300, [1, 2, 3])
        #expect(guest.call("PtrToHand", [0x300, 0x310, 2]) == 0)
        let handle = guest.long(0x310)
        #expect(guest.call("PtrAndHand", [0x302, handle, 1]) == 0)
        #expect(guest.call("GetHandleSize", [handle]) == 3)
        #expect(guest.read(guest.long(handle), 3) == [1, 2, 3])
        _ = guest.write(0x320, GuestPortCodec.bytes(handle))
        #expect(guest.call("HandToHand", [0x320]) == 0)
        let copy = guest.long(0x320)
        #expect(copy != handle && guest.read(guest.long(copy), 3) == [1, 2, 3])
        #expect(Int32(bitPattern: guest.call("PtrAndHand", [0x300, handle, 0xFFFF_FFFF])) == -50)
    }

    @Test func aFilesFinderInformationIsRead() throws {
        let guest = try Guest()
        _ = guest.write(0x300, [7] + Array("Read Me".utf8))
        #expect(guest.call("FSMakeFSSpec", [0, 0, 0x300, 0x400]) == 0)
        _ = guest.write(0x500, [UInt8](repeating: 0xAA, count: 17))
        #expect(guest.call("FSpGetFInfo", [0x400, 0x500]) == 0)
        // A mounted file has none; FInfo is 16 bytes.
        #expect(guest.read(0x500, 17) == [UInt8](repeating: 0, count: 16) + [0xAA])
    }

    @Test func aPartialPathIsFollowedOnTheWritableVolume() throws {
        let guest = try Guest()
        _ = guest.write(0x300, [8] + Array("Nanosaur".utf8))
        _ = guest.write(0x320, [20] + Array(":Nanosaur:HighScores".utf8))
        _ = guest.write(0x340, [13] + Array(":Missing:File".utf8))
        let scratch = UInt32(bitPattern: -101)
        #expect(guest.call("DirCreate", [scratch, 0, 0x300, 0x500]) == 0)
        // The folder is there and the file isn't: fnfErr, with a spec naming the file in that folder.
        #expect(Int32(bitPattern: guest.call("FSMakeFSSpec", [scratch, 0, 0x320, 0x400])) == -43)
        #expect(guest.read(0x402, 4) == guest.read(0x500, 4))
        #expect(guest.read(0x406, 11) == [10] + Array("HighScores".utf8))
        #expect(Int32(bitPattern: guest.call("FSMakeFSSpec", [scratch, 0, 0x340, 0x400])) == -120)
    }

    @Test func theA5WorldPointsToThePort() throws {
        let guest = try Guest()
        guest.start()
        let world = guest.call("LMGetCurrentA5")
        #expect(guest.long(world) == 0x2000)
        #expect(guest.call("SetCurrentA5") == world)
    }
}
