import CMORA
import Graphite
import GraphiteMixedMode
import Testing
@testable import BlueBox

/// The port calls through the dispatcher, with the values Mac OS 9.2.2 gave (Graphite's
/// ReferenceTests/Retro68, GrafPortCapture.c).
@Suite struct GuestPortTests {
    private final class Guest {
        var memory: [UInt32: UInt8] = [:]
        var runtime = ToolboxRuntime()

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
        func record(_ address: UInt32) throws -> GrafPortRecord {
            try GrafPortRecord(bytes: read(address, GrafPortRecord.byteCount)!)
        }
        func words(_ address: UInt32, _ count: Int) -> [Int16] {
            (0 ..< count).map { index in
                let bytes = read(address + UInt32(index * 2), 2)!
                return Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
            }
        }
        func put(_ values: [Int16], at address: UInt32) {
            _ = write(address, values.flatMap { [UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0)] })
        }
        /// The box of the region a handle holds.
        func box(_ handle: UInt32) -> [Int16] {
            let block = read(handle, 4)!.reduce(0) { $0 << 8 | UInt32($1) }
            return words(block + 2, 4)
        }
    }

    private let first: UInt32 = 0x100, second: UInt32 = 0x200, out: UInt32 = 0x300

    @Test func opensSwitchesAndClosesPorts() throws {
        let guest = Guest()
        guest.call("OpenPort", [first])
        var record = try guest.record(first)
        #expect(record.rowBytes == 2560)
        #expect(record.portRect == Rect(top: 0, left: 0, bottom: 480, right: 640))
        #expect(record.pen.size == Point(v: 1, h: 1) && record.pen.mode == .patCopy)
        #expect(record.text.mode == .srcOr && record.foreColor == 33 && record.backColor == 30)
        #expect(guest.box(record.visibleRegion) == [0, 0, 480, 640])
        #expect(guest.box(record.clipRegion) == [-32767, -32767, 32767, 32767])
        guest.call("GetPort", [out])
        #expect(guest.read(out, 4) == [0, 0, 1, 0])

        guest.call("OpenPort", [second])
        guest.call("SetPort", [first])
        guest.call("SetPort", [0])
        guest.call("GetPort", [out])
        #expect(guest.read(out, 4) == [0, 0, 1, 0])
        guest.call("ClosePort", [first])
        guest.call("GetPort", [out])
        #expect(guest.read(out, 4) == [0, 0, 1, 0])

        // InitPort keeps the regions' handles and gives the new port's values again.
        guest.call("SetPort", [second])
        guest.call("TextSize", [12])
        let before = try guest.record(second)
        guest.call("InitPort", [second])
        record = try guest.record(second)
        #expect(record.text.size == 0)
        #expect(record.visibleRegion == before.visibleRegion && record.clipRegion == before.clipRegion)
    }

    @Test func movesAndClipsAPort() throws {
        let guest = Guest()
        guest.call("OpenPort", [first])
        guest.call("PortSize", [32, 16])
        #expect(try guest.record(first).portRect == Rect(top: 0, left: 0, bottom: 16, right: 32))
        guest.call("SetOrigin", [10, 20])
        var record = try guest.record(first)
        #expect(record.portRect == Rect(top: 20, left: 10, bottom: 36, right: 42))
        #expect(record.bounds == Rect(top: 20, left: 10, bottom: 500, right: 650))
        #expect(guest.box(record.visibleRegion) == [20, 10, 500, 650])
        #expect(guest.box(record.clipRegion) == [-32767, -32767, 32767, 32767])
        guest.put([0, 0], at: out)
        guest.call("LocalToGlobal", [out])
        #expect(guest.words(out, 2) == [-20, -10])
        guest.put([7, 5], at: out)
        guest.call("GlobalToLocal", [out])
        #expect(guest.words(out, 2) == [27, 15])

        guest.call("SetOrigin", [0, 0])
        guest.call("MovePortTo", [3, 4])
        record = try guest.record(first)
        #expect(record.bounds == Rect(top: -4, left: -3, bottom: 476, right: 637))
        #expect(record.portRect == Rect(top: 0, left: 0, bottom: 16, right: 32))

        guest.put([2, 3, 8, 12], at: out)
        guest.call("ClipRect", [out])
        #expect(guest.box(try guest.record(first).clipRegion) == [2, 3, 8, 12])
        let region = guest.call("NewRgn")
        guest.call("GetClip", [region])
        #expect(guest.box(region) == [2, 3, 8, 12])
        guest.call("SetRectRgn", [region, 1, 1, 5, 5])
        guest.call("SetClip", [region])
        #expect(guest.box(try guest.record(first).clipRegion) == [1, 1, 5, 5])
    }

    @Test func keepsThePenAndTextInTheRecord() throws {
        let guest = Guest()
        guest.call("OpenPort", [first])
        guest.call("MoveTo", [5, 6])
        guest.call("Move", [1, 2])
        guest.call("PenSize", [3, 4])
        guest.call("PenMode", [10])
        guest.call("HidePen")
        var record = try guest.record(first)
        #expect(record.pen.location == Point(v: 8, h: 6))
        #expect(record.pen.size == Point(v: 4, h: 3))
        #expect(record.pen.mode.rawValue == 10 && record.pen.visibility == -1)
        guest.call("GetPen", [out])
        #expect(guest.words(out, 2) == [8, 6])

        guest.call("GetPenState", [out])
        guest.call("PenNormal")
        record = try guest.record(first)
        #expect(record.pen.size == Point(v: 1, h: 1) && record.pen.visibility == -1)
        #expect(record.pen.location == Point(v: 8, h: 6))
        guest.call("SetPenState", [out])
        #expect(try guest.record(first).pen.size == Point(v: 4, h: 3))

        guest.call("TextFont", [3])
        guest.call("TextFace", [3])
        guest.call("TextMode", [2])
        guest.call("TextSize", [12])
        guest.call("SpaceExtra", [0x0001_8000])
        guest.call("ForeColor", [205])
        _ = guest.write(out, [UInt8](repeating: 0xAA, count: 8))
        guest.call("BackPat", [out])
        // A field the program wrote itself is kept.
        guest.put([-2], at: first + 66)
        guest.call("ShowPen")
        record = try guest.record(first)
        #expect(record.text.font == 3 && record.text.face == 3 && record.text.mode == .srcXor)
        #expect(record.text.size == 12 && record.text.spaceExtra.rawValue == 0x0001_8000)
        #expect(record.foreColor == 205)
        #expect(record.backPattern == Pattern([UInt8](repeating: 0xAA, count: 8)))
        #expect(record.pen.visibility == -1)
    }
}
