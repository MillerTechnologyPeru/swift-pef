import CMORA
import Graphite
import Testing
@testable import BlueBox

/// The window calls through the dispatcher, with the values Mac OS 9.2.2 gave (Graphite's
/// ReferenceTests/Retro68, WindowRecordCapture.c).
@Suite struct GuestWindowTests {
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
        func record(_ address: UInt32) throws -> GuestWindowRecord {
            try GuestWindowRecord(bytes: read(address, GuestWindowRecord.byteCount)!)
        }
        func put(_ values: [Int16], at address: UInt32) {
            _ = write(address, values.flatMap { [UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0)] })
        }
        func put(_ string: String, at address: UInt32) {
            _ = write(address, [UInt8(string.utf8.count)] + string.utf8)
        }
        func block(_ handle: UInt32) -> UInt32 {
            read(handle, 4)!.reduce(0) { $0 << 8 | UInt32($1) }
        }
        /// The box of the region a handle holds.
        func box(_ handle: UInt32) -> [Int16] {
            let bytes = read(block(handle) + 2, 8)!
            return stride(from: 0, to: 8, by: 2).map { Int16(bitPattern: UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1])) }
        }
        func title(_ record: GuestWindowRecord) -> String {
            let address = block(record.titleHandle)
            let length = Int(read(address, 1)![0])
            return String(decoding: read(address + 1, length)!, as: UTF8.self)
        }

        let storage: UInt32 = 0x1000, bounds: UInt32 = 0x300, name: UInt32 = 0x310, rect: UInt32 = 0x350

        func start() {
            call("InitGraf", [0x2000])
            call("InitFonts")
            call("InitWindows")
        }
        /// NewWindow as the probe's first (in storage given) or second window.
        func newWindow(_ content: [Int16], _ title: String, storage: UInt32 = 0, visible: Bool = true,
                       procID: UInt32 = 0, goAway: Bool = true, refCon: UInt32 = 0) -> UInt32 {
            put(content, at: bounds)
            put(title, at: name)
            return call("NewWindow", [storage, bounds, name, visible ? 1 : 0, procID, 0xFFFF_FFFF,
                                      goAway ? 1 : 0, refCon])
        }
    }

    @Test func createsAndOrdersWindows() throws {
        let guest = Guest()
        guest.start()
        #expect(guest.call("FrontWindow") == 0)

        let first = guest.newWindow([60, 40, 160, 240], "Probe", storage: guest.storage, visible: false,
                                    refCon: 1234)
        #expect(first == guest.storage)
        var record = try guest.record(first)
        #expect(record.kind == 8 && !record.isVisible && !record.isHighlighted && record.hasGoAway)
        #expect(record.port.rowBytes == 2560 && record.port.text.font == 1)
        #expect(record.port.bounds == Rect(top: -60, left: -40, bottom: 420, right: 600))
        #expect(record.port.portRect == Rect(top: 0, left: 0, bottom: 100, right: 200))
        #expect(guest.box(record.structureRegion) == [0, 0, 0, 0])
        #expect(guest.box(record.port.visibleRegion) == [0, 0, 0, 0])
        #expect(guest.title(record) == "Probe" && record.titleWidth > 0 && record.nextWindow == 0)
        #expect(record.referenceConstant == 1234)
        #expect(guest.call("FrontWindow") == 0)

        guest.call("ShowWindow", [first])
        record = try guest.record(first)
        #expect(record.isVisible && record.isHighlighted)
        #expect(guest.box(record.structureRegion) == [38, 34, 167, 247])
        #expect(guest.box(record.contentRegion) == [60, 40, 160, 240])
        #expect(guest.box(record.updateRegion) == [60, 40, 160, 240])
        #expect(guest.box(record.port.visibleRegion) == [0, 0, 100, 200])
        #expect(guest.call("FrontWindow") == first)

        let second = guest.newWindow([100, 100, 220, 300], "Second window", procID: 4, goAway: false,
                                     refCon: 0xFFFF_FFFF)
        #expect(second != 0 && second != first)
        let other = try guest.record(second)
        #expect(other.isHighlighted && !other.hasGoAway && other.nextWindow == first)
        #expect(guest.box(other.structureRegion) == [78, 94, 227, 307])
        #expect(guest.call("GetWVariant", [second]) == 4)
        #expect(try guest.record(first).isHighlighted == false)

        guest.call("SelectWindow", [first])
        #expect(guest.call("FrontWindow") == first)
        #expect(try guest.record(first).nextWindow == second)
        #expect(try guest.record(second).isHighlighted == false)

        guest.call("SendBehind", [first, second])
        #expect(guest.call("FrontWindow") == second)
        #expect(try guest.record(first).isHighlighted == false)

        guest.call("HiliteWindow", [first, 1])
        #expect(try guest.record(first).isHighlighted)
        #expect(guest.call("FrontWindow") == second)
    }

    /// BBEdit makes an invisible window and sends the window definition wCalcRgns to learn how big the frame is.
    @Test func calcRgnsFillsTheRegionsOfAnInvisibleWindow() throws {
        let guest = Guest()
        guest.start()
        let window = guest.newWindow([60, 40, 160, 240], "Probe", storage: guest.storage, visible: false)
        let record = try guest.record(window)
        #expect(guest.box(record.structureRegion) == [0, 0, 0, 0])
        guest.call("CallUniversalProc", [guest.block(record.definitionProc), 0x3BB0, 0, window, 2, 0])
        let after = try guest.record(window)
        #expect(guest.box(after.structureRegion) == [38, 34, 167, 247])
        #expect(guest.box(after.contentRegion) == [60, 40, 160, 240])
        // The frame of a variant with no title bar is thinner.
        guest.call("CallUniversalProc", [guest.block(record.definitionProc), 0x3BB0, 2, window, 2, 0])
        #expect(guest.box(try guest.record(window).structureRegion) == [59, 39, 161, 241])
    }

    @Test func titlesMovesAndUpdatesAWindow() throws {
        let guest = Guest()
        guest.start()
        let window = guest.newWindow([60, 40, 160, 240], "Probe")

        guest.put("A much longer window title", at: guest.name)
        guest.call("SetWTitle", [window, guest.name])
        var record = try guest.record(window)
        #expect(guest.title(record) == "A much longer window title" && record.titleWidth > 0)
        guest.call("GetWTitle", [window, 0x400])
        #expect(guest.read(0x400, 3) == [26, 0x41, 0x20])
        guest.put("", at: guest.name)
        guest.call("SetWTitle", [window, guest.name])
        record = try guest.record(window)
        #expect(guest.title(record) == "" && record.titleWidth == 0)
        guest.call("SetWRefCon", [window, 0x1234_5678])
        #expect(guest.call("GetWRefCon", [window]) == 0x1234_5678)

        guest.call("MoveWindow", [window, 20, 50, 0])
        record = try guest.record(window)
        #expect(record.port.bounds == Rect(top: -50, left: -20, bottom: 430, right: 620))
        #expect(guest.box(record.contentRegion) == [50, 20, 150, 220])
        #expect(guest.box(record.updateRegion) == [50, 20, 150, 220])
        guest.call("SizeWindow", [window, 150, 80, 1])
        record = try guest.record(window)
        #expect(record.port.portRect == Rect(top: 0, left: 0, bottom: 80, right: 150))
        #expect(guest.box(record.structureRegion) == [28, 14, 137, 177])

        guest.call("SetPort", [window])
        guest.put([0, 0, 80, 150], at: guest.rect)
        guest.call("ValidRect", [guest.rect])
        guest.put([5, 5, 20, 30], at: guest.rect)
        guest.call("InvalRect", [guest.rect])
        guest.call("BeginUpdate", [window])
        record = try guest.record(window)
        #expect(guest.box(record.port.visibleRegion) == [5, 5, 20, 30])
        #expect(guest.box(record.updateRegion) == [0, 0, 0, 0])
        #expect(guest.box(record.port.clipRegion) == [-32767, -32767, 32767, 32767])
        guest.call("EndUpdate", [window])
        #expect(guest.box(try guest.record(window).port.visibleRegion) == [0, 0, 80, 150])
    }

    @Test func hidesAndClosesWindows() throws {
        let guest = Guest()
        guest.start()
        let first = guest.newWindow([60, 40, 160, 240], "Probe", storage: guest.storage)
        let second = guest.newWindow([100, 100, 220, 300], "Second window")
        guest.call("SelectWindow", [first])

        guest.call("HideWindow", [first])
        let record = try guest.record(first)
        #expect(!record.isVisible && !record.isHighlighted && record.nextWindow == 0)
        #expect(guest.box(record.contentRegion) == [0, 0, 0, 0])
        #expect(guest.call("FrontWindow") == second)
        guest.call("ShowHide", [first, 1])
        #expect(try guest.record(first).isHighlighted == false)
        #expect(guest.call("FrontWindow") == second)

        guest.call("SetPort", [first])
        guest.call("CloseWindow", [first])
        #expect(guest.call("FrontWindow") == second)
        guest.call("GetPort", [0x400])
        #expect(guest.read(0x400, 4) == [0, 0, 0, 0])
        guest.call("DisposeWindow", [second])
        #expect(guest.call("FrontWindow") == 0)
    }
}
