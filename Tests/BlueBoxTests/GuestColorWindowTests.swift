import CMORA
import Graphite
import Testing
@testable import BlueBox

/// The calls BigClock needs beyond classic windows and drawing: color windows, offscreen worlds, CopyBits,
/// menus, dates and update events.
@Suite struct GuestColorWindowTests {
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
        func long(_ address: UInt32) -> UInt32 { GuestPortCodec.long(read(address, 4)!, 0) }
        func words(_ address: UInt32, _ count: Int) -> [Int16] {
            let bytes = read(address, count * 2)!
            return (0 ..< count).map { Int16(bitPattern: GuestPortCodec.word(bytes, $0 * 2)) }
        }
        func put(_ values: [Int16], at address: UInt32) {
            _ = write(address, values.flatMap { GuestPortCodec.bytes(UInt16(bitPattern: $0)) })
        }
        func put(_ string: String, at address: UInt32) {
            _ = write(address, [UInt8(string.utf8.count)] + string.utf8)
        }
        func isBlack(_ h: Int16, _ v: Int16) -> Bool { runtime.screen?.color(at: Point(v: v, h: h)) == .black }

        let bounds: UInt32 = 0x300, name: UInt32 = 0x310, rect: UInt32 = 0x350, out: UInt32 = 0x360
        let event: UInt32 = 0x380, thePort: UInt32 = 0x2000

        func start() {
            call("InitGraf", [thePort])
            call("InitFonts")
            call("InitWindows")
            call("InitMenus")
        }
        /// A visible color window whose content is 200 by 100 at (60, 60).
        func newColorWindow() -> UInt32 {
            put([60, 60, 160, 260], at: bounds)
            put("Clock", at: name)
            return call("NewCWindow", [0, bounds, name, 1, 4, 0xFFFF_FFFF, 1, 0])
        }
    }

    @Test func aColorWindowsPortDrawsIntoTheScreen() throws {
        let guest = Guest()
        guest.start()
        let window = guest.newColorWindow()
        #expect(window != 0)
        // portVersion marks a color port, whose portRect is where a classic port has it.
        #expect(guest.read(window + 6, 1)![0] & 0xC0 == 0xC0)
        #expect(guest.words(window + 16, 4) == [0, 0, 100, 200])
        guest.call("SetPort", [window])
        guest.put([0, 0, 10, 10], at: guest.rect)
        guest.call("PaintRect", [guest.rect])
        #expect(guest.isBlack(60, 60) && guest.isBlack(69, 69) && !guest.isBlack(70, 70))
    }

    @Test func copyBitsBringsAnOffscreenWorldToTheWindow() {
        let guest = Guest()
        guest.start()
        let window = guest.newColorWindow()
        guest.put([0, 0, 100, 200], at: guest.bounds)
        #expect(guest.call("NewGWorld", [guest.out, 0, guest.bounds, 0, 0, 0]) == 0)
        let world = guest.long(guest.out)
        guest.call("SetGWorld", [world, 0])
        // A new 32-bit world is black until it is erased.
        guest.call("EraseRect", [guest.bounds])
        guest.put([5, 5, 15, 15], at: guest.rect)
        guest.call("PaintRect", [guest.rect])
        #expect(!guest.isBlack(65, 65))

        guest.call("SetGWorld", [window, 0])
        let pixMap = guest.long(guest.call("GetGWorldPixMap", [world]))
        guest.call("CopyBits", [pixMap, window + 2, guest.bounds, guest.bounds, 0, 0])
        #expect(guest.isBlack(65, 65) && guest.isBlack(74, 74) && !guest.isBlack(75, 75))
    }

    @Test func offscreenWorldsHaveTheDepthsQuickDrawHas() {
        let guest = Guest()
        guest.start()
        guest.put([0, 0, 10, 10], at: guest.bounds)
        #expect(Int16(truncatingIfNeeded: guest.call("NewGWorld", [guest.out, 3, guest.bounds, 0, 0, 0])) == -157)
        for depth: UInt32 in [1, 2, 4, 8, 16, 32] {
            #expect(guest.call("NewGWorld", [guest.out, depth, guest.bounds, 0, 0, 0]) == 0)
            let pixMap = guest.long(guest.call("GetGWorldPixMap", [guest.long(guest.out)]))
            #expect(guest.words(pixMap + 32, 1) == [Int16(depth)])
        }
    }

    @Test func anUncoveredWindowGetsAnUpdateEvent() {
        let guest = Guest()
        guest.start()
        var slept: [UInt32] = []
        guest.runtime.idle = { slept.append($0) }
        let window = guest.newColorWindow()
        // The launch event comes first, then the new window's activate event.
        guest.call("WaitNextEvent", [0xFFFF, guest.event, 10, 0])
        guest.call("WaitNextEvent", [0xFFFF, guest.event, 10, 0])
        #expect(guest.words(guest.event, 1) == [8])
        guest.call("WaitNextEvent", [0xFFFF, guest.event, 10, 0])
        #expect(guest.words(guest.event, 1) == [6])
        #expect(guest.long(guest.event + 2) == window)
        guest.call("BeginUpdate", [window])
        guest.call("EndUpdate", [window])
        #expect(slept.isEmpty)
        #expect(guest.call("WaitNextEvent", [0xFFFF, guest.event, 10, 0]) == 0)
        #expect(guest.words(guest.event, 1) == [0] && slept == [10])
    }

    @Test func findWindowNamesTheWindowUnderAPoint() {
        let guest = Guest()
        guest.start()
        let window = guest.newColorWindow()
        // inContent is 3, inDesk 0; the point is passed by value, v high.
        #expect(guest.call("FindWindow", [70 << 16 | 70, guest.out]) == 3)
        #expect(guest.long(guest.out) == window)
        #expect(guest.call("FindWindow", [400 << 16 | 500, guest.out]) == 0)
        #expect(guest.long(guest.out) == 0)
    }

    @Test func menusKeepItemsAndAnswerTheirKeys() {
        let guest = Guest()
        guest.start()
        guest.put("File", at: guest.name)
        let menu = guest.call("NewMenu", [129, guest.name])
        guest.put("About;Quit/Q", at: guest.name)
        guest.call("AppendMenu", [menu, guest.name])
        guest.call("InsertMenu", [menu, 0])
        guest.call("DrawMenuBar")
        #expect((10 ..< 40).contains { h in (4 ..< 16).contains { guest.isBlack(Int16(h), Int16($0)) } })
        #expect(guest.call("GetMenuHandle", [129]) == menu)
        guest.call("GetMenuItemText", [menu, 2, guest.out])
        #expect(guest.read(guest.out, 5)! == [4] + Array("Quit".utf8))
        #expect(guest.call("MenuKey", [UInt32(UInt8(ascii: "q"))]) == 129 << 16 | 2)
        #expect(guest.call("MenuKey", [UInt32(UInt8(ascii: "z"))]) == 0)
        guest.call("HiliteMenu", [0])
    }

    @Test func secondsBecomeADate() {
        let guest = Guest()
        // 1904-01-02 00:01:01, a Saturday (day 7).
        guest.call("SecondsToDate", [86_400 + 61, guest.out])
        #expect(guest.words(guest.out, 7) == [1904, 1, 2, 0, 1, 1, 7])
    }
}
