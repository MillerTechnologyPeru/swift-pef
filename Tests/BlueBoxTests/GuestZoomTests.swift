import Graphite
import Testing
@testable import BlueBox

/// ZoomWindow between a window's two states, which its record's data handle holds.
@Suite struct GuestZoomTests {
    private typealias Guest = GuestControlTests.Guest

    @Test func aZoomingWindowKeepsItsStatesAndZoomsBetweenThem() throws {
        let guest = try Guest()
        // The window's procID is zoomDocProc; its content is (40, 10, 140, 210).
        let window = guest.window()
        let states = guest.long(guest.long(window + 130))
        #expect(guest.long(window + 130) != 0)
        let user = Rect(top: 40, left: 10, bottom: 140, right: 210)
        #expect(GuestPortCodec.rect(guest.read(states, 8)!, 0) == user)
        let standard = GuestPortCodec.rect(guest.read(states + 8, 8)!, 0)
        #expect(standard != user && !standard.isEmpty)

        // inZoomOut, then inZoomIn.
        guest.call("ZoomWindow", [window, 8, 0])
        #expect(guest.runtime.windows?.shownWindow?.content == standard)
        guest.call("ZoomWindow", [window, 7, 0])
        #expect(guest.runtime.windows?.shownWindow?.content == user)
    }

    @Test func theStandardStateIsTheProgramsToSet() throws {
        let guest = try Guest()
        let window = guest.window()
        let states = guest.long(guest.long(window + 130))
        _ = guest.write(states + 8, [0, 50, 0, 20, 0, 250, 1, 64])
        guest.call("ZoomWindow", [window, 8, 0])
        #expect(guest.runtime.windows?.shownWindow?.content == Rect(top: 50, left: 20, bottom: 250, right: 320))
    }
}
