import CMORA
import Graphite
import Testing
@testable import BlueBox

/// Activate events through the dispatcher, in the order Mac OS 9.2.2 gave them (Graphite's
/// ReferenceTests/Retro68, ActivateEventCapture.c and FirstWindowCapture.c).
@Suite struct GuestActivateEventTests {
    private final class Guest {
        var memory: [UInt32: UInt8] = [:]
        var runtime = ToolboxRuntime()
        let event: UInt32 = 0x400, bounds: UInt32 = 0x300, name: UInt32 = 0x310
        var a: UInt32 = 0, b: UInt32 = 0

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

        init() {
            call("InitGraf", [0x2000])
            call("InitFonts")
            call("InitWindows")
        }

        /// A zoomDocProc window in front, as the probes made theirs.
        func newWindow(left: Int16, visible: Bool = false) -> UInt32 {
            _ = write(bounds, [Int16(80), left, 220, left + 200].flatMap {
                [UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0)]
            })
            _ = write(name, [0])
            return call("NewWindow", [0, bounds, name, visible ? 1 : 0, 8, 0xFFFF_FFFF, 1, 0])
        }

        private func name(of window: UInt32) -> String {
            window == a ? "A" : window == b ? "B" : "\(window)"
        }

        /// The event in the record, as the probes' lines name it. An update is drawn.
        private func report() -> String {
            let bytes = read(event, 16)!
            let window = bytes[2 ..< 6].reduce(0) { $0 << 8 | UInt32($1) }
            switch bytes[1] {
            case 8: return "activate \(name(of: window)) \(bytes[15] & 1 != 0 ? "on" : "off")"
            case 6:
                call("BeginUpdate", [window])
                call("EndUpdate", [window])
                return "update \(name(of: window))"
            default: return "what \(bytes[1])"
            }
        }

        /// The events waiting that a mask allows.
        func events(_ mask: UInt32 = 0x0140) -> [String] {
            var events: [String] = []
            while events.count < 8, call("GetNextEvent", [mask, event]) != 0 { events.append(report()) }
            return events
        }

        /// The records' hilited, A then B.
        func hilited() throws -> [Bool] {
            try [a, b].filter { $0 != 0 }.map {
                try GuestWindowRecord(bytes: read($0, GuestWindowRecord.byteCount)!).isHighlighted
            }
        }
    }

    @Test func showingSelectingHidingAndDisposingActivate() throws {
        let guest = Guest()
        guest.a = guest.newWindow(left: 20, visible: true)
        #expect(guest.events() == ["activate A on", "update A"])

        guest.b = guest.newWindow(left: 260)
        #expect(try guest.events() == [] && guest.hilited() == [true, false])
        guest.call("ShowWindow", [guest.b])
        #expect(try guest.hilited() == [false, true])
        #expect(guest.events() == ["activate A off", "activate B on", "update B"])
        guest.call("SelectWindow", [guest.a])
        #expect(guest.events().prefix(2) == ["activate B off", "activate A on"])
        guest.call("SelectWindow", [guest.a])
        #expect(guest.events() == [])

        guest.call("HideWindow", [guest.a])
        #expect(guest.events().prefix(2) == ["activate A off", "activate B on"])
        // Shown behind the front window, and hidden and shown there: nothing but drawing.
        guest.call("ShowWindow", [guest.a])
        #expect(guest.events() == ["update A"])
        guest.call("ShowHide", [guest.a, 0])
        guest.call("ShowHide", [guest.a, 1])
        #expect(try guest.events() == ["update A"] && guest.hilited() == [false, true])

        // A window deselected before it heard it was selected hears nothing.
        guest.call("SelectWindow", [guest.a])
        guest.events()
        guest.call("SelectWindow", [guest.b])
        guest.call("SelectWindow", [guest.a])
        #expect(guest.events().filter { $0.hasPrefix("activate") } == ["activate A off", "activate A on"])

        // Without activMask the events stay.
        guest.call("SelectWindow", [guest.b])
        #expect(guest.events(0x0040).allSatisfy { $0.hasPrefix("update") })
        #expect(guest.events() == ["activate A off", "activate B on"])

        guest.call("DisposeWindow", [guest.b])
        guest.b = 0
        #expect(guest.events().filter { $0.hasPrefix("activate") } == ["activate A on"])
        guest.call("DisposeWindow", [guest.a])
        #expect(guest.events() == [])
    }

    @Test func aWindowAloneIsActivated() throws {
        let guest = Guest()
        guest.a = guest.newWindow(left: 20)
        guest.call("ShowWindow", [guest.a])
        #expect(guest.events() == ["activate A on", "update A"])
        guest.call("HideWindow", [guest.a])
        #expect(guest.events() == ["activate A off"])
        guest.call("SelectWindow", [guest.a])
        #expect(try guest.events() == ["activate A on"] && guest.hilited() == [true])
        guest.call("ShowHide", [guest.a, 1])
        #expect(guest.events() == ["update A"])
        guest.call("SelectWindow", [guest.a])
        #expect(guest.events() == [])
    }

    /// The exception to what the probes showed: BBEdit's way of showing its first window activates it.
    @Test func showHideActivatesAnUnhighlightedWindowShownAlone() throws {
        let guest = Guest()
        guest.a = guest.newWindow(left: 20)
        guest.call("SendBehind", [guest.a, 0])
        guest.call("HiliteWindow", [guest.a, 0])
        guest.call("ShowHide", [guest.a, 1])
        #expect(try guest.hilited() == [true])
        #expect(guest.events() == ["activate A on", "update A"])

        // With another window shown, ShowHide activates nothing.
        guest.b = guest.newWindow(left: 260)
        guest.call("ShowHide", [guest.b, 1])
        #expect(try guest.events() == ["update B"] && guest.hilited() == [true, false])
    }

    @Test func selectingAnUnhighlightedFrontWindowActivatesIt() throws {
        let guest = Guest()
        guest.a = guest.newWindow(left: 20, visible: true)
        guest.events()
        guest.call("HiliteWindow", [guest.a, 0])
        #expect(try guest.events() == [] && guest.hilited() == [false])
        guest.call("SelectWindow", [guest.a])
        #expect(try guest.events() == ["activate A on"] && guest.hilited() == [true])
    }

    @Test func eventAvailLeavesTheEvent() {
        let guest = Guest()
        guest.a = guest.newWindow(left: 20, visible: true)
        #expect(guest.call("EventAvail", [0x0100, guest.event]) == 1)
        #expect(guest.call("EventAvail", [0x0100, guest.event]) == 1)
        #expect(guest.events() == ["activate A on", "update A"])
    }
}
