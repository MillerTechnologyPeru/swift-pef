import CMORA
import Graphite
import Testing
@testable import BlueBox

/// Scroll bars in a window, and the coercion, uppercasing and desktop region calls BBEdit Lite makes beside them.
@Suite struct GuestControlTests {
    final class Guest {
        var memory: [UInt32: UInt8] = [:]
        var runtime: ToolboxRuntime

        init(extra: [(resource: Resource, bytes: [UInt8])] = []) throws {
            // 'CNTL' 128, as BBEdit Lite's but for its reference value, 7: an invisible scroll bar with an empty rectangle.
            let bar: [UInt8] = [UInt8](repeating: 0, count: 16) + [0, 16, 0, 0, 0, 7, 0]
            // 'CNTL' 129: a button.
            let button: [UInt8] = [UInt8](repeating: 0, count: 23)
            let window: [UInt8] = [0, 40, 0, 10, 0, 140, 0, 210, 0, 8, 1, 0, 1, 0, 0, 0, 0, 0, 0]
            runtime = ToolboxRuntime(resources: try ResourceFile(bytes: ResourceMap.write([
                (resource: Resource(type: "CNTL", id: 128), bytes: bar),
                (resource: Resource(type: "CNTL", id: 129), bytes: button),
                (resource: Resource(type: "WIND", id: 128), bytes: window)
            ] + extra)))
        }

        func read(_ address: UInt32, _ count: Int) -> [UInt8]? {
            (0 ..< count).map { memory[address &+ UInt32($0)] ?? 0 }
        }
        func write(_ address: UInt32, _ bytes: [UInt8]) -> Bool {
            for (index, byte) in bytes.enumerated() { memory[address &+ UInt32(index)] = byte }
            return true
        }
        func serves(_ name: String, _ arguments: [UInt32] = [], stack: UInt32 = 0,
                    library: String = "InterfaceLib") -> (served: Bool, result: UInt32) {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            frame.callerSP = stack
            let served = runtime.dispatch(GuestImport(library: library, symbol: name, symbolClass: .tVector),
                                          frame: &frame, readGuest: read, writeGuest: write)
            return (served, frame.returnGPR)
        }
        @discardableResult
        func call(_ name: String, _ arguments: [UInt32] = [], stack: UInt32 = 0) -> UInt32 {
            let outcome = serves(name, arguments, stack: stack)
            #expect(outcome.served, "\(name)")
            return outcome.result
        }
        func long(_ address: UInt32) -> UInt32 { GuestPortCodec.long(read(address, 4)!, 0) }
        func record(_ control: UInt32) throws -> GuestControlRecord {
            try GuestControlRecord(bytes: read(long(control), 296)!)
        }
        func window() -> UInt32 {
            call("InitGraf", [0x2000])
            call("InitFonts")
            call("InitWindows")
            return call("GetNewWindow", [128, 0, 0xFFFF_FFFF])
        }
    }

    @Test func aWindowsControlsAreListedNewestFirst() throws {
        let guest = try Guest()
        let window = guest.window()
        let first = guest.call("GetNewControl", [128, window])
        let second = guest.call("GetNewControl", [128, window])
        #expect(first != 0 && second != 0)
        #expect(guest.long(window + 140) == second)
        #expect(try guest.record(second).nextControl == first)
        let record = try guest.record(first)
        #expect(record.owner == window && record.bounds == .zero && !record.isVisible)
        #expect(guest.call("GetHandleSize", [first]) == 41)
        #expect(record.definitionProc != 0 && record.dataHandle != 0)
        #expect(guest.call("GetControlReference", [first]) == 7)

        guest.call("DisposeControl", [first])
        #expect(guest.long(window + 140) == second)
        #expect(try guest.record(second).nextControl == 0)
        guest.call("DisposeWindow", [window])
        #expect(!guest.serves("GetControlValue", [second]).served)
    }

    @Test func callsChangeTheRecord() throws {
        let guest = try Guest()
        let control = guest.call("GetNewControl", [128, guest.window()])
        guest.call("ShowControl", [control])
        guest.call("HiliteControl", [control, 254])
        guest.call("SetControlMaximum", [control, 100])
        guest.call("SetControlValue", [control, 200])
        var record = try guest.record(control)
        #expect(record.isVisible && record.hilite == 254 && record.value == 100 && record.maximum == 100)
        guest.call("SetControlMaximum", [control, 25])
        #expect(guest.call("GetControlValue", [control]) == 25)
        guest.call("MoveControl", [control, 50, 60])
        guest.call("SizeControl", [control, 16, 120])
        #expect(try guest.record(control).bounds == Rect(top: 60, left: 50, bottom: 180, right: 66))
        // A longer title grows the handle.
        _ = guest.write(0x300, [3] + Array("Bar".utf8))
        guest.call("SetControlTitle", [control, 0x300])
        #expect(guest.call("GetHandleSize", [control]) == 44)
        guest.call("GetControlTitle", [control, 0x320])
        #expect(guest.read(0x320, 4)! == [3] + Array("Bar".utf8))
        // A value the program writes itself is what is read.
        _ = guest.write(guest.long(control) + 18, [0, 9])
        #expect(guest.call("GetControlValue", [control]) == 9)
        record = try guest.record(control)
        #expect(record.value == 9)
    }

    @Test func newControlTakesItsReferenceFromTheStack() throws {
        let guest = try Guest()
        let window = guest.window()
        _ = guest.write(0x300, [0, 10, 0, 20, 0, 210, 0, 36])
        _ = guest.write(0x310, [0])
        _ = guest.write(0x1038, [0, 0, 4, 210])
        let control = guest.call("NewControl", [window, 0x300, 0x310, 1, 5, 0, 10, 16], stack: 0x1000)
        let record = try guest.record(control)
        #expect(record.bounds == Rect(top: 10, left: 20, bottom: 210, right: 36))
        #expect(record.isVisible && record.value == 5 && record.maximum == 10 && record.referenceConstant == 1234)
    }

    @Test func onlyControlsInTheProgramsWindowsAreServed() throws {
        let guest = try Guest()
        let window = guest.window()
        // A button is a standard control too.
        #expect(guest.serves("GetNewControl", [129, window]).result != 0)
        #expect(!guest.serves("GetNewControl", [128, 0x1234]).served)
        let missing = guest.serves("GetNewControl", [130, window])
        #expect(missing.served && missing.result == 0)
    }

    @Test func aDescriptorIsCoerced() throws {
        let guest = try Guest()
        #expect(guest.call("AECreateDesc", [0x66616C73, 0, 0, 0x200]) == 0)
        #expect(guest.call("AECoerceDesc", [0x200, 0x626F6F6C, 0x208]) == 0)
        #expect(guest.call("AEGetDescData", [0x208, 0x300, 1]) == 0)
        #expect(guest.long(0x208) == 0x626F6F6C && guest.read(0x300, 1)! == [0])
        _ = guest.write(0x300, [0, 7])
        #expect(guest.call("AECoercePtr", [0x73686F72, 0x300, 2, 0x6C6F6E67, 0x210]) == 0)
        #expect(guest.call("AEGetDescData", [0x210, 0x320, 4]) == 0)
        #expect(guest.read(0x320, 4)! == [0, 0, 0, 7])
        // No such coercion: errAECoercionFail, and a null result.
        #expect(Int32(bitPattern: guest.call("AECoerceDesc", [0x210, 0x7A7A7A7A, 0x208])) == -1700)
        #expect(guest.long(0x208) == 0x6E756C6C)
    }

    @Test func aStringIsUppercasedAndTheDesktopIsBelowTheMenuBar() throws {
        let guest = try Guest()
        _ = guest.write(0x300, [3] + Array("aBc".utf8))
        guest.call("UpperString", [0x300, 1])
        #expect(guest.read(0x300, 4)! == [3] + Array("ABC".utf8))
        // Stripping diacritics isn't served.
        #expect(!guest.serves("UpperString", [0x300, 0]).served)
        let region = guest.call("GetGrayRgn")
        #expect(region != 0 && guest.call("GetGrayRgn") == region)
        let bytes = guest.read(guest.long(region), 10)!
        #expect(bytes == [0, 10, 0, 20, 0, 0, 1, 224, 2, 128])
    }
}

/// The rest of what BBEdit Lite calls on the way to its event loop.
@Suite struct GuestUntitledWindowTests {
    @Test func colorsAreTheOldOnes() throws {
        let guest = try GuestControlTests.Guest()
        guest.call("SetPort", [guest.window()])
        guest.call("GetForeColor", [0x200])
        guest.call("GetBackColor", [0x208])
        #expect(guest.read(0x200, 6)! == [0, 0, 0, 0, 0, 0])
        #expect(guest.read(0x208, 6)! == [255, 255, 255, 255, 255, 255])
        guest.call("RGBForeColor", [0x208])
        guest.call("GetForeColor", [0x210])
        #expect(guest.read(0x210, 6)! == guest.read(0x208, 6)!)
        // No other color is matched to one of the old ones.
        _ = guest.write(0x220, [0x12, 0x34, 0, 0, 0, 0])
        #expect(!guest.serves("RGBForeColor", [0x220]).served)
    }

    @Test func trimmingsAreAcceptedAndNotDrawn() throws {
        let guest = try GuestControlTests.Guest()
        let window = guest.window()
        let control = guest.call("GetNewControl", [128, window])
        guest.call("Draw1Control", [control])
        guest.call("DrawGrowIcon", [window])
        #expect(!guest.serves("DrawGrowIcon", [0x1234]).served)
        // The program has no icon 500.
        #expect(!guest.serves("PlotIconID", [0x300, 0, 0, 500]).served)
    }

    @Test func aDocumentWindowAndItsScrollBarAreDrawn() throws {
        let guest = try GuestControlTests.Guest()
        let window = guest.window()
        let screen = try #require(guest.runtime.screen)
        func pixel(_ v: Int16, _ h: Int16) -> UInt32 { screen.value(at: Point(v: v, h: h))! & 0xFF_FFFF }
        // 'WIND' 128: content (40, 10, 140, 210), procID 8, so a structure from (18, 4) to (147, 217).
        #expect(pixel(18, 4) == 0 && pixel(19, 5) == 0xFF_FFFF && pixel(20, 6) == 0xCC_CCCC)
        #expect(pixel(40, 10) == 0xFF_FFFF)
        // A scroll bar along the right edge, drawn when it is shown.
        _ = guest.write(0x300, [255, 255, 0, 185, 0, 86, 0, 201])
        _ = guest.write(0x310, [0])
        _ = guest.write(0x1038, [0, 0, 0, 0])
        let control = guest.call("NewControl", [window, 0x300, 0x310, 0, 0, 0, 100, 16], stack: 0x1000)
        #expect(pixel(60, 200) == 0xFF_FFFF)
        guest.call("ShowControl", [control])
        // Its thumb at the top, and the line along its content side.
        #expect(pixel(40, 197) == 0xCC_CCFF && pixel(60, 195) == 0)
        guest.call("HideControl", [control])
        #expect(pixel(60, 195) == 0xFF_FFFF)
        guest.call("DrawGrowIcon", [window])
        #expect(pixel(126, 196) == 0xFF_FFFF && pixel(130, 196 + 2) == 0xCC_CCCC)
        guest.call("HideWindow", [window])
        #expect(pixel(18, 4) == 0xFF_FFFF)
    }

    @Test func aStringThatFitsIsNotTruncated() throws {
        let guest = try GuestControlTests.Guest()
        guest.call("SetPort", [guest.window()])
        _ = guest.write(0x300, [3] + Array("Bar".utf8))
        #expect(guest.call("TruncString", [200, 0x300, 0]) == 0)
        #expect(!guest.serves("TruncString", [1, 0x300, 0]).served)
    }

    @Test func anObjectSpecifierIsMade() throws {
        let guest = try GuestControlTests.Guest()
        let create = { (dispose: UInt32) in
            guest.serves("CreateObjSpecifier", [0x54787457, 0x200, 0x696E6478, 0x208, dispose, 0x210],
                         library: "ObjectSupportLib")
        }
        #expect(guest.call("AECreateDesc", [0x6E756C6C, 0, 0, 0x200]) == 0)
        _ = guest.write(0x300, Array("all ".utf8))
        #expect(guest.call("AECreateDesc", [0x6162736F, 0x300, 4, 0x208]) == 0)
        let made = create(0)
        #expect(made.served && made.result == 0)
        #expect(guest.long(0x210) == 0x6F626A20)
        #expect(guest.call("GetHandleSize", [guest.long(0x214)]) == 68)
        // It isn't counted, and duplicating it keeps its bytes.
        #expect(Int32(bitPattern: guest.call("AECountItems", [0x210, 0x320])) == -1704)
        #expect(guest.call("AEDuplicateDesc", [0x210, 0x218]) == 0)
        #expect(guest.call("GetHandleSize", [guest.long(0x21C)]) == 68)
        #expect(guest.call("AEDisposeDesc", [0x218]) == 0)
        // Disposing of the inputs isn't served.
        #expect(!create(1).served)
    }
}
