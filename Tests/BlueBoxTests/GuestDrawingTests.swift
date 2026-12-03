import CMORA
import Graphite
import Testing
@testable import BlueBox

/// The drawing calls through the dispatcher, checked by the screen's pixels.
@Suite struct GuestDrawingTests {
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
        /// The result of a call and whether the dispatcher served it.
        @discardableResult
        func call(_ name: String, _ arguments: [UInt32] = []) -> (served: Bool, result: UInt32) {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            let served = runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                                          frame: &frame, readGuest: read, writeGuest: write)
            return (served, frame.returnGPR)
        }
        func words(_ address: UInt32, _ count: Int) -> [Int16] {
            let bytes = read(address, count * 2)!
            return stride(from: 0, to: count * 2, by: 2).map {
                Int16(bitPattern: UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]))
            }
        }
        func isBlack(_ h: Int16, _ v: Int16) -> Bool { runtime.screen?.color(at: Point(v: v, h: h)) == .black }

        let rect: UInt32 = 0x300, text: UInt32 = 0x320, point: UInt32 = 0x340, port: UInt32 = 0x1000

        func start() {
            #expect(call("InitGraf", [0x2000]).served)
            #expect(call("InitFonts").served)
            #expect(call("OpenPort", [port]).served)
        }
    }

    @Test func rectanglesAreArithmeticAndNeedNoPort() {
        let guest = Guest()
        // SetRect(r, left, top, right, bottom) stores top, left, bottom, right.
        #expect(guest.call("SetRect", [guest.rect, 10, 20, 110, 220]).served)
        #expect(guest.words(guest.rect, 4) == [20, 10, 220, 110])
        guest.call("OffsetRect", [guest.rect, 5, UInt32(bitPattern: -5)])
        #expect(guest.words(guest.rect, 4) == [15, 15, 215, 115])
        guest.call("InsetRect", [guest.rect, 4, 2])
        #expect(guest.words(guest.rect, 4) == [17, 19, 213, 111])
    }

    @Test func shapesDrawIntoTheScreenThroughTheCurrentPort() {
        let guest = Guest()
        guest.start()
        guest.call("SetRect", [guest.rect, 10, 10, 20, 20])
        guest.call("PaintRect", [guest.rect])
        #expect(guest.isBlack(10, 10) && guest.isBlack(19, 19))
        #expect(!guest.isBlack(20, 20) && !guest.isBlack(9, 10))
        guest.call("EraseRect", [guest.rect])
        #expect(!guest.isBlack(10, 10))
        guest.call("FrameRect", [guest.rect])
        #expect(guest.isBlack(10, 15) && !guest.isBlack(15, 15))
        guest.call("InvertRect", [guest.rect])
        #expect(!guest.isBlack(10, 15) && guest.isBlack(15, 15))
    }

    @Test func textAndLinesMoveThePen() {
        let guest = Guest()
        guest.start()
        guest.call("MoveTo", [30, 40])
        _ = guest.write(guest.text, [2, UInt8(ascii: "H"), UInt8(ascii: "i")])
        let width = guest.call("StringWidth", [guest.text]).result
        #expect(width > 0)
        #expect(guest.call("DrawString", [guest.text]).served)
        guest.call("GetPen", [guest.point])
        #expect(guest.words(guest.point, 2) == [40, 30 + Int16(width)])
        #expect((30 ..< 30 + Int16(width)).contains { h in (28 ..< 40).contains { guest.isBlack(h, $0) } })
        guest.call("MoveTo", [100, 100])
        guest.call("LineTo", [110, 100])
        #expect(guest.isBlack(105, 100))
    }

    @Test func drawingWithoutAPortIsNotServed() {
        let guest = Guest()
        guest.call("SetRect", [guest.rect, 0, 0, 10, 10])
        #expect(!guest.call("PaintRect", [guest.rect]).served)
    }

    @Test func exitToShellStopsTheProgram() {
        let guest = Guest()
        #expect(!guest.runtime.hasExited)
        #expect(!guest.call("ExitToShell").served)
        #expect(guest.runtime.hasExited)
    }
}
