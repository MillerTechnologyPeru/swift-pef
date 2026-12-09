import Graphite
import Testing
@testable import BlueBox

/// TrackControl on a scroll bar, and the thumbCntl message BBEdit Lite sends to drag a thumb itself.
@Suite struct GuestControlTrackingTests {
    private typealias Guest = GuestControlTests.Guest

    /// A vertical bar 100 pixels long at the top left of a window whose content begins at (10, 40).
    private func bar(_ guest: Guest) -> UInt32 {
        let control = guest.call("GetNewControl", [128, guest.window()])
        guest.call("MoveControl", [control, 0, 0])
        guest.call("SizeControl", [control, 16, 100])
        guest.call("SetControlMaximum", [control, 100])
        guest.call("ShowControl", [control])
        return control
    }

    private func global(_ v: Int16, _ h: Int16) -> Point { Point(v: v + 40, h: h + 10) }

    private func finish(_ guest: Guest) -> UInt32? {
        guest.runtime.completeAppleEventCallback(read: guest.read, write: guest.write)
    }

    @Test func anArrowHeldDownRunsTheActionUntilTheButtonIsUp() {
        let guest = try! Guest()
        let control = bar(guest)
        guest.runtime.receive(.mouseButton(global(90, 8), down: true))
        // Held for one more poll, then released.
        var polls: [[HostInput]] = [[], [.mouseButton(global(90, 8), down: false)]]
        guest.runtime.waitForInput = { polls.isEmpty ? nil : polls.removeFirst() }

        guest.call("TrackControl", [control, 90 << 16 | 8, 0x5000])
        for _ in 0 ..< 2 {
            let action = guest.runtime.takeAppleEventCallback()
            #expect(action?.vector == 0x5000 && action?.arguments == [control, 21])
            let result = finish(guest)
            if result != nil {
                #expect(result == 21)
                break
            }
        }
        #expect(guest.runtime.takeAppleEventCallback() == nil && polls.isEmpty)
    }

    /// The part held down is drawn darker while the button is down, and the bar is as it was after.
    @Test func aPressedArrowIsDarkerUntilTheButtonIsUp() throws {
        let guest = try Guest()
        let control = bar(guest)
        let screen = try #require(guest.runtime.screen)
        func light(_ value: UInt32) -> UInt32 { (value >> 16 & 0xFF) + (value >> 8 & 0xFF) + (value & 0xFF) }
        // The lightest pixel of the down arrow, so that darkening shows.
        let candidates = (86 ... 98).flatMap { v in (1 ... 14).map { global(Int16(v), Int16($0)) } }
        let spot = try #require(candidates.max { light(screen.value(at: $0) ?? 0) < light(screen.value(at: $1) ?? 0) })
        let before = try #require(screen.value(at: spot))
        #expect(light(before) > 0)
        guest.runtime.receive(.mouseButton(global(90, 8), down: true))
        var duringPress: UInt32?
        var polls = 0
        guest.runtime.waitForInput = {
            polls += 1
            duringPress = screen.value(at: spot)
            return polls == 1 ? [] : [.mouseButton(global(90, 8), down: false)]
        }
        guest.call("TrackControl", [control, 90 << 16 | 8, 0x5000])
        for _ in 0 ..< 4 {
            _ = guest.runtime.takeAppleEventCallback()
            if finish(guest) != nil { break }
        }
        let during = try #require(duringPress)
        #expect(light(during) < light(before))
        #expect(screen.value(at: spot) == before)
    }

    @Test func releasingOffThePartAnswersZero() {
        let guest = try! Guest()
        let control = bar(guest)
        guest.runtime.receive(.mouseButton(global(90, 8), down: true))
        var polls: [[HostInput]] = [[.mouseButton(global(90, 80), down: false)]]
        guest.runtime.waitForInput = { polls.isEmpty ? nil : polls.removeFirst() }

        guest.call("TrackControl", [control, 90 << 16 | 8, 0x5000])
        #expect(guest.runtime.takeAppleEventCallback() != nil)
        #expect(finish(guest) == 0)
    }

    @Test func aDraggedThumbMovesTheValue() {
        let guest = try! Guest()
        let control = bar(guest)
        guest.runtime.receive(.mouseButton(global(8, 8), down: true))
        // The thumb travels 53 pixels.
        var polls: [[HostInput]] = [[.mouseMoved(global(61, 8)), .mouseButton(global(61, 8), down: false)]]
        guest.runtime.waitForInput = { polls.isEmpty ? nil : polls.removeFirst() }

        #expect(guest.call("TrackControl", [control, 8 << 16 | 8, 0]) == 129)
        #expect(guest.call("GetControlValue", [control]) == 100)
    }

    @Test func theDefinitionSaysHowFarAThumbMayBeDragged() throws {
        let guest = try Guest()
        let control = bar(guest)
        let definition = guest.long(try guest.record(control).definitionProc)
        _ = guest.write(0x3000, [0, 8, 0, 8])
        guest.call("CallUniversalProc", [definition, 0x3BB0, 0, control, 6, 0x3000])
        let words = (0 ..< 9).map { Int16(bitPattern: GuestPortCodec.word(guest.read(0x3000, 18)!, $0 * 2)) }
        // The limit, the slop and the axis.
        #expect(words == [8, 0, 62, 16, -24, -24, 124, 40, 2])
    }
}
