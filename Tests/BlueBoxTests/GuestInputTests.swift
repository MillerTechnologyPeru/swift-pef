import CMORA
import Graphite
import GraphiteEvents
import Testing
@testable import BlueBox

/// The host's mouse and keys as a program is told of them.
@Suite struct GuestInputTests {
    private final class Guest {
        var memory: [UInt32: UInt8] = [:]
        var runtime = ToolboxRuntime()
        let event: UInt32 = 0x400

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
        /// The record's what, message, v, h and modifiers.
        var record: [Int] {
            let bytes = read(event, 16)!
            func value(_ range: Range<Int>) -> Int { bytes[range].reduce(0) { $0 << 8 | Int($1) } }
            return [value(0 ..< 2), value(2 ..< 6), value(10 ..< 12), value(12 ..< 14), value(14 ..< 16)]
        }
        func next(_ mask: UInt32 = 0xFBFF) -> [Int]? {
            call("GetNextEvent", [mask, event]) != 0 ? record : nil
        }
    }

    @Test func clicksAreQueuedWithTheirPlace() {
        let guest = Guest()
        guest.runtime.receive(.mouseButton(Point(v: 100, h: 200), down: true))
        // btnState is clear while the button is down.
        #expect(guest.call("OSEventAvail", [0xFFFF, guest.event]) == 1)
        #expect(guest.record == [1, 0, 100, 200, 0])
        #expect(guest.call("EventAvail", [0xFFFF, guest.event]) == 1)
        #expect(guest.next() == [1, 0, 100, 200, 0])
        #expect(guest.call("Button") == 1 && guest.call("StillDown") == 1)
        guest.runtime.receive(.mouseButton(Point(v: 101, h: 201), down: false))
        #expect(guest.call("Button") == 0 && guest.call("StillDown") == 0)
        #expect(guest.next() == [2, 0, 101, 201, 0x80])
        #expect(guest.next() == nil)
        #expect(guest.record == [0, 0, 101, 201, 0x80])
    }

    @Test func keysCarryTheirCodeAndCharacter() {
        let guest = Guest()
        guest.runtime.receive(.key(0x00, down: true, repeats: false))  // a
        guest.runtime.receive(.key(0x00, down: true, repeats: true))
        guest.runtime.receive(.key(0x00, down: false, repeats: false))
        guest.runtime.receive(.key(0x38, down: true, repeats: false))  // shift
        guest.runtime.receive(.key(0x12, down: true, repeats: false))  // 1
        #expect(guest.next() == [3, 0x0061, 0, 0, 0x80])
        #expect(guest.next() == [5, 0x0061, 0, 0, 0x80])
        // No keyUp, and none for shift alone.
        #expect(guest.next() == [3, 0x1221, 0, 0, 0x280])
        #expect(guest.next() == nil)
        guest.call("GetKeys", [0x500])
        #expect(guest.read(0x500 + 7, 1) == [0x01])
    }

    @Test func masksLeaveOtherEventsQueued() {
        let guest = Guest()
        guest.runtime.receive(.mouseButton(.zero, down: true))
        guest.runtime.receive(.key(0x24, down: true, repeats: false))
        #expect(guest.next(1 << 3)?.prefix(2) == [3, 0x240D])
        #expect(guest.next()?.first == 1)
    }

    @Test func waitMouseUpTakesTheMouseUp() {
        let guest = Guest()
        guest.runtime.receive(.mouseButton(.zero, down: true))
        #expect(guest.next()?.first == 1)
        #expect(guest.call("WaitMouseUp") == 1)
        guest.runtime.receive(.mouseButton(.zero, down: false))
        #expect(guest.call("WaitMouseUp") == 0)
        #expect(guest.next() == nil)
    }

    @Test func getMouseAnswersInTheCurrentPort() {
        let guest = Guest()
        guest.call("InitGraf", [0x2000])
        guest.call("InitFonts")
        guest.call("InitWindows")
        _ = guest.write(0x300, [0, 80, 0, 20, 0, 220, 1, 0])
        _ = guest.write(0x310, [0])
        let window = guest.call("NewWindow", [0, 0x300, 0x310, 1, 0, 0xFFFF_FFFF, 0, 0])
        guest.call("SetPort", [window])
        guest.runtime.receive(.mouseMoved(Point(v: 100, h: 50)))
        guest.call("GetMouse", [0x500])
        #expect(guest.read(0x500, 4) == [0, 20, 0, 30])
    }

    @Test func trackingTheCloseBoxWaitsForTheButton() {
        let guest = Guest()
        guest.call("InitGraf", [0x2000])
        guest.call("InitFonts")
        guest.call("InitWindows")
        _ = guest.write(0x300, [0, 80, 0, 20, 0, 220, 1, 0])
        _ = guest.write(0x310, [0])
        let window = guest.call("NewWindow", [0, 0x300, 0x310, 1, 0, 0xFFFF_FFFF, 1, 0])
        // In the close box of a documentProc window, left of its title bar.
        let box = Point(v: 69, h: 24)
        guest.runtime.receive(.mouseButton(box, down: true))
        guest.runtime.waitForInput = { [.mouseButton(box, down: false)] }
        #expect(guest.call("TrackGoAway", [window, 69 << 16 | 24]) == 1)
        #expect(guest.call("Button") == 0)
    }

    /// BBEdit Lite reads the layout to type with.
    @Test func theSystemKeyboardLayoutIsAResource() {
        let layout = HostKeys.keyboardResource
        #expect(layout.count == 2 + 256 + 2 + 3 * 128 + 2)
        func typed(_ code: Int, modifiers: Int) -> UInt8 { layout[260 + Int(layout[2 + modifiers]) * 128 + code] }
        #expect(typed(0x00, modifiers: 0) == UInt8(ascii: "a") && typed(0x00, modifiers: 2) == UInt8(ascii: "A"))
        // Caps lock capitalizes letters alone.
        #expect(typed(0x00, modifiers: 4) == UInt8(ascii: "A") && typed(0x12, modifiers: 4) == UInt8(ascii: "1"))
        #expect(typed(0x24, modifiers: 0) == 13)
        let guest = Guest()
        let handle = guest.call("GetResource", [0x4B43_4852, 0])
        #expect(handle != 0 && guest.call("GetResource", [0x4B43_4852, 0]) == handle)
    }

    @Test func sdlEventsBecomeHostInput() {
        func input(_ type: UInt32, _ fields: [(Int, [UInt8])]) -> [HostInput] {
            var event = [UInt8](repeating: 0, count: 56)
            withUnsafeBytes(of: type) { event.replaceSubrange(0 ..< 4, with: $0) }
            for (offset, bytes) in fields { event.replaceSubrange(offset ..< offset + bytes.count, with: bytes) }
            return event.withUnsafeBytes { HostKeys.input(sdlEvent: $0, origin: Point(v: 40, h: 8)) }
        }
        func long(_ value: Int32) -> [UInt8] { withUnsafeBytes(of: value) { Array($0) } }
        let place = [(20, long(5)), (24, long(7))]
        #expect(input(0x400, place) == [.mouseMoved(Point(v: 47, h: 13))])
        #expect(input(0x401, place + [(16, [1, 1])]) == [.mouseButton(Point(v: 47, h: 13), down: true)])
        // Only the left button is the Mac's.
        #expect(input(0x401, place + [(16, [3, 1])]) == [])
        // The A key, scancode 4, with caps lock on.
        let capsOn = withUnsafeBytes(of: UInt16(0x2000)) { Array($0) }
        #expect(input(0x300, [(12, [1, 0]), (16, long(4)), (24, capsOn)])
                == [.capsLock(true), .key(0x00, down: true, repeats: false)])
        #expect(HostKeys.keyCode(scancode: 40) == 0x24 && HostKeys.keyCode(scancode: 82) == 0x7E)
        #expect(HostKeys.keyCode(scancode: 227) == 0x37 && HostKeys.keyCode(scancode: 29) == 0x06)
    }
}
