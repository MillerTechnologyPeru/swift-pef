import Graphite
import Testing
@testable import BlueBox

/// Windows with no document frame: a dialog box's border, a window whose definition is the program's
/// own, and a window that is moved.
@Suite struct GuestWindowFrameTests {
    private typealias Guest = GuestControlTests.Guest

    private func newWindow(_ guest: Guest, bounds: [UInt8], procID: UInt32) -> UInt32 {
        _ = guest.window()
        _ = guest.write(0x300, bounds)
        _ = guest.write(0x310, [0])
        // NewCWindow(storage, bounds, title, visible, procID, behind, goAway, refCon).
        return guest.call("NewCWindow", [0, 0x300, 0x310, 1, procID, 0xFFFF_FFFF, 0, 0])
    }

    @Test func aDialogBoxHasItsDoubleBorder() throws {
        let guest = try Guest()
        // dBoxProc, content (200, 100, 300, 300): a structure 6 pixels out all round.
        let window = newWindow(guest, bounds: [0, 200, 0, 100, 1, 44, 1, 44], procID: 1)
        let screen = try #require(guest.runtime.screen)
        #expect(guest.runtime.windows?.content(of: window) == Rect(top: 200, left: 100, bottom: 300, right: 300))
        func pixel(_ v: Int16, _ h: Int16) -> RGBColor? { screen.color(at: Point(v: v, h: h)) }
        // Outside it white; then a line, white, two lines, white, and the content.
        #expect(pixel(250, 93) == .white && pixel(250, 94) == .black && pixel(250, 95) == .white)
        #expect(pixel(250, 97) == .black && pixel(250, 98) == .black && pixel(250, 99) == .white)
        #expect(pixel(250, 100) == .white)
        #expect(pixel(194, 200) == .black && pixel(197, 200) == .black && pixel(199, 200) == .white)
    }

    @Test func aWindowWithItsOwnDefinitionIsKeptBelowTheMenuBar() throws {
        let guest = try Guest()
        // Definition 128, variant 1, and a content that begins under the menu bar.
        let window = newWindow(guest, bounds: [0, 24, 0, 6, 0, 124, 0, 106], procID: 128 * 16 + 1)
        let content = try #require(guest.runtime.windows?.content(of: window))
        #expect(content.top >= 42 && content.height == 100 && content.width == 100)
        #expect(content.left == 6)
    }

    @Test func aWindowCollapsesToItsTitleBarAndBack() throws {
        let guest = try Guest()
        let window = guest.window()
        let content = try #require(guest.runtime.windows?.content(of: window))
        #expect(guest.call("IsWindowCollapsed", [window]) & 0xFF == 0)
        #expect(guest.call("CollapseWindow", [window, 1]) == 0)
        #expect(guest.call("IsWindowCollapsed", [window]) & 0xFF == 1)
        // Where its content was is the desktop's again.
        let screen = try #require(guest.runtime.screen)
        #expect(screen.color(at: Point(v: content.bottom - 2, h: content.left + 2)) == .white)
        #expect(guest.call("CollapseWindow", [window, 0]) == 0)
        #expect(guest.call("IsWindowCollapsed", [window]) & 0xFF == 0)
        #expect(guest.runtime.windows?.content(of: window) == content)
    }

    @Test func aMovedWindowAsksToBeDrawnAgain() throws {
        let guest = try Guest()
        let window = guest.window()
        // The update the window began with is done.
        guest.call("BeginUpdate", [window])
        guest.call("EndUpdate", [window])
        #expect(guest.runtime.windows?.windowNeedingUpdate == nil)
        guest.call("MoveWindow", [window, 60, 90, 0])
        #expect(guest.runtime.windows?.content(of: window)?.topLeft == Point(v: 90, h: 60))
        #expect(guest.runtime.windows?.windowNeedingUpdate == window)
    }
}
