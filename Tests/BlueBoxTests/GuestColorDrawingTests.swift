import Graphite
import Testing
@testable import BlueBox

/// Pictures being recorded, highlighting of round rectangles, and the color calls beside them: pixel
/// patterns, a port's saved colors, GetGray, DeviceLoop and the versions of color ports.
@Suite struct GuestColorDrawingTests {
    private typealias Guest = GuestControlTests.Guest

    /// 'ppat' 128: a pattern of type 0 whose eight rows are all set.
    private static let solid: [UInt8] = [UInt8](repeating: 0, count: 20) + [UInt8](repeating: 0xFF, count: 8)

    private func guest() throws -> Guest {
        try Guest(extra: [(resource: Resource(type: "ppat", id: 128), bytes: Self.solid)])
    }

    /// A color window from 'WIND' 128, whose content begins at (40, 10), as the current port.
    private func colorWindow(_ guest: Guest) -> UInt32 {
        guest.call("InitGraf", [0x2000])
        guest.call("InitFonts")
        guest.call("InitWindows")
        let window = guest.call("GetNewCWindow", [128, 0, 0xFFFF_FFFF])
        guest.call("SetPort", [window])
        return window
    }

    private func color(_ guest: Guest, _ v: Int16, _ h: Int16) throws -> RGBColor? {
        try #require(guest.runtime.screen).color(at: Point(v: 40 + v, h: 10 + h))
    }

    @Test func anOpenPictureTakesTheDrawingUntilItIsClosed() throws {
        let guest = try guest()
        guest.call("SetPort", [guest.window()])
        _ = guest.write(0x300, [0, 1, 0, 2, 0, 30, 0, 40])
        let picture = guest.call("OpenPicture", [0x300])
        #expect(picture != 0)
        // The size, the frame, version 2's header with the frame again, and the end of the picture.
        let size = guest.call("GetHandleSize", [picture])
        #expect(size == 42)
        let bytes = guest.read(guest.long(picture), Int(size))!
        #expect(Array(bytes[0 ..< 10]) == [0, 42, 0, 1, 0, 2, 0, 30, 0, 40])
        #expect(Array(bytes[10 ..< 14]) == [0x00, 0x11, 0x02, 0xFF])
        #expect(Array(bytes[28 ..< 36]) == [0, 1, 0, 2, 0, 30, 0, 40])
        #expect(Array(bytes.suffix(2)) == [0x00, 0xFF])

        // What is drawn meanwhile doesn't show.
        guest.call("MoveTo", [0, 5])
        guest.call("LineTo", [20, 5])
        #expect(try color(guest, 5, 10) == .white)
        guest.call("ClosePicture")
        guest.call("MoveTo", [0, 5])
        guest.call("LineTo", [20, 5])
        #expect(try color(guest, 5, 10) == .black)
        // The picture is no longer the empty one it began as.
        #expect(guest.call("GetHandleSize", [picture]) > 42)
        // Closing again is nothing.
        guest.call("ClosePicture")
        guest.call("HidePen")
        guest.call("MoveTo", [0, 8])
        guest.call("LineTo", [20, 8])
        #expect(try color(guest, 8, 10) == .white)
    }

    @Test func aRoundRectangleIsHighlightedWithTheBitClear() throws {
        let guest = try guest()
        guest.call("SetPort", [guest.window()])
        _ = guest.write(0x300, [0, 5, 0, 5, 0, 25, 0, 35])
        _ = guest.write(0x320, [0x33, 0x33, 0x66, 0x66, 0x99, 0x99])
        guest.call("HiliteColor", [0x320])
        let highlight = RGBColor(red8: 0x33, green8: 0x66, blue8: 0x99)

        guest.call("LMSetHiliteMode", [0x7F])
        guest.call("InvertRoundRect", [0x300, 8, 8])
        #expect(try color(guest, 15, 20) == highlight)
        // Outside the rounded corner nothing changed.
        #expect(try color(guest, 5, 5) == .white)
        // The bit is set again once it is used.
        #expect(guest.call("LMGetHiliteMode") & 0x80 != 0)
        guest.call("LMSetHiliteMode", [0x7F])
        guest.call("InvertRoundRect", [0x300, 8, 8])
        #expect(try color(guest, 15, 20) == .white)
        // With the bit set the pixels are inverted.
        guest.call("InvertRoundRect", [0x300, 8, 8])
        #expect(try color(guest, 15, 20) == .black)
    }

    @Test func opColorIsServedOnAColorPort() throws {
        let guest = try guest()
        _ = colorWindow(guest)
        _ = guest.write(0x320, [0x80, 0, 0x80, 0, 0x80, 0])
        #expect(guest.serves("OpColor", [0x320]).served)
    }

    @Test func aWindowsPortAndAWorldsHaveDifferentVersions() throws {
        let guest = try guest()
        let window = colorWindow(guest)
        #expect(guest.read(window + 6, 2)! == [0xC0, 0x00])
        _ = guest.write(0x300, [0, 0, 0, 0, 0, 20, 0, 20])
        #expect(guest.call("NewGWorld", [0x310, 0, 0x300, 0, 0, 0]) == 0)
        let world = guest.long(0x310)
        // The low bit says an offscreen world.
        #expect(world != 0 && guest.read(world + 6, 2)! == [0xC0, 0x01])
    }

    @Test func aPixelMapsStateIsSetAndRead() throws {
        let guest = try guest()
        _ = colorWindow(guest)
        _ = guest.write(0x300, [0, 0, 0, 0, 0, 20, 0, 20])
        #expect(guest.call("NewGWorld", [0x310, 0, 0x300, 0, 0, 0]) == 0)
        let pixels = guest.call("GetGWorldPixMap", [guest.long(0x310)])
        #expect(guest.call("GetPixelsState", [pixels]) == 0)
        // Only the locked and purgeable bits are kept.
        guest.call("SetPixelsState", [pixels, 0xFF])
        #expect(guest.call("GetPixelsState", [pixels]) == 0xC0)
        guest.call("SetPixelsState", [pixels, 0x40])
        #expect(guest.call("GetPixelsState", [pixels]) == 0x40)
        guest.call("LockPixels", [pixels])
        let locked = guest.call("GetPixelsState", [pixels])
        guest.call("UnlockPixels", [pixels])
        guest.call("SetPixelsState", [pixels, locked])
        #expect(guest.call("GetPixelsState", [pixels]) == 0xC0)
    }

    @Test func aPixelPatternIsMadeFromItsResourceAndFilledWith() throws {
        let guest = try guest()
        _ = colorWindow(guest)
        let pattern = guest.call("GetPixPat", [128])
        #expect(pattern != 0)
        // A PixPat record: the pattern's type, then its rows of bits at the end.
        #expect(guest.call("GetHandleSize", [pattern]) == 28)
        let record = guest.read(guest.long(pattern), 28)!
        #expect(Array(record[0 ..< 2]) == [0, 0] && Array(record[20 ..< 28]) == [UInt8](repeating: 0xFF, count: 8))
        // There is no 'ppat' 129.
        #expect(guest.call("GetPixPat", [129]) == 0)

        _ = guest.write(0x300, [0, 5, 0, 5, 0, 15, 0, 15])
        guest.call("FillCRect", [0x300, pattern])
        #expect(try color(guest, 10, 10) == .black)
        #expect(try color(guest, 20, 20) == .white)

        guest.call("DisposePixPat", [pattern])
        // It is gone: another dispose isn't served.
        #expect(!guest.serves("DisposePixPat", [pattern]).served)
    }

    @Test func aPortsBackColorIsSavedAndPutBack() throws {
        let guest = try guest()
        _ = colorWindow(guest)
        _ = guest.write(0x320, [0x11, 0x11, 0x22, 0x22, 0x33, 0x33])
        guest.call("RGBBackColor", [0x320])
        // A ColorSpec: a value of two bytes, left alone, then the color.
        _ = guest.write(0x340, [0xAB, 0xCD])
        guest.call("SaveBack", [0x340])
        #expect(guest.read(0x340, 8)! == [0xAB, 0xCD, 0x11, 0x11, 0x22, 0x22, 0x33, 0x33])
        _ = guest.write(0x330, [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        guest.call("RGBBackColor", [0x330])
        guest.call("RestoreBack", [0x340])
        guest.call("GetBackColor", [0x350])
        #expect(guest.read(0x350, 6)! == guest.read(0x320, 6)!)

        // The foreground the same way.
        guest.call("RGBForeColor", [0x320])
        guest.call("SaveFore", [0x360])
        guest.call("RGBForeColor", [0x330])
        guest.call("RestoreFore", [0x360])
        guest.call("GetForeColor", [0x350])
        #expect(guest.read(0x350, 6)! == guest.read(0x320, 6)!)
    }

    @Test func theGrayBetweenTwoColorsGoesInTheForeground() throws {
        let guest = try guest()
        _ = guest.write(0x300, [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        _ = guest.write(0x310, [0, 0, 0, 0, 0x10, 0x00])
        #expect(guest.call("GetGray", [0, 0x300, 0x310]) == 1)
        #expect(guest.read(0x310, 6)! == [0x7F, 0xFF, 0x7F, 0xFF, 0x87, 0xFF])
        #expect(guest.read(0x300, 6)! == [UInt8](repeating: 0xFF, count: 6))
        // No color is between two that are the same.
        _ = guest.write(0x310, [UInt8](repeating: 0xFF, count: 6))
        #expect(guest.call("GetGray", [0, 0x300, 0x310]) == 0)
    }

    @Test func deviceLoopCallsTheProcedureOnceForTheScreen() throws {
        let guest = try guest()
        _ = colorWindow(guest)
        let device = guest.call("GetMainDevice")
        #expect(device != 0)
        guest.call("DeviceLoop", [0, 0x5000, 0x1234_5678, 0])
        let taken = guest.runtime.takeAppleEventCallback()
        let drawing = try #require(taken)
        // The depth, the device's flags, the device and the caller's data.
        let flags = UInt32(GuestPortCodec.word(guest.read(guest.long(device) + 20, 2)!, 0))
        #expect(drawing.vector == 0x5000)
        #expect(drawing.arguments == [UInt32(GuestQuickDrawGlobals.screenDepth), flags, device, 0x1234_5678])
        #expect(guest.runtime.completeAppleEventCallback(read: guest.read, write: guest.write) == nil)
        #expect(guest.runtime.takeAppleEventCallback() == nil)
        // No procedure, nothing to call.
        guest.call("DeviceLoop", [0, 0, 0, 0])
        #expect(guest.runtime.takeAppleEventCallback() == nil)
    }

    @Test func aWindowIsBroughtToTheFront() throws {
        let guest = try guest()
        let first = guest.window()
        let second = guest.call("GetNewWindow", [128, 0, 0xFFFF_FFFF])
        #expect(guest.call("FrontWindow") == second)
        guest.call("BringToFront", [first])
        #expect(guest.call("FrontWindow") == first)
    }
}
