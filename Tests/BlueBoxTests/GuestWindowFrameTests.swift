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

    @Test func aWindowKeepsWhetherItIsModifiedAndItsFile() throws {
        let guest = try Guest()
        let window = guest.window()
        #expect(guest.call("IsWindowModified", [window]) & 0xFF == 0)
        #expect(guest.call("SetWindowModified", [window, 1]) == 0)
        #expect(guest.call("IsWindowModified", [window]) & 0xFF == 1)
        #expect(guest.call("SetWindowModified", [window, 0]) == 0)
        #expect(guest.call("IsWindowModified", [window]) & 0xFF == 0)
        // A window with no file has no proxy; one given a file gives it back.
        #expect(Int32(bitPattern: guest.call("GetWindowProxyFSSpec", [window, 0x400])) == -5604)
        let spec = [0xFF, 0x9B, 0, 0, 0, 2, 5] + Array("graph".utf8) + [UInt8](repeating: 0, count: 58)
        _ = guest.write(0x300, spec)
        #expect(guest.call("SetWindowProxyFSSpec", [window, 0x300]) == 0)
        #expect(guest.call("GetWindowProxyFSSpec", [window, 0x400]) == 0)
        #expect(guest.read(0x400, 70)! == spec)
        #expect(guest.call("SetWindowProxyCreatorAndType", [window, 0x74747874, 0x54455854, 0xFFFF8000]) == 0)
        // No icon is there to click or drag: the program is told to drag the window.
        #expect(guest.call("IsWindowPathSelectClick", [window, 0x300]) & 0xFF == 0)
        #expect(Int32(bitPattern: guest.call("TrackWindowProxyDrag", [window, 0x0010_0010])) == -5607)
    }

    @Test func aWindowZoomsToItsIdealSizeAndBack() throws {
        let guest = try Guest()
        let window = guest.window()
        let content = try #require(guest.runtime.windows?.content(of: window))
        // The ideal size, height then width, fits where the window is.
        _ = guest.write(0x300, [0, 90, 0, 120])
        #expect(guest.call("IsWindowInStandardState", [window, 0x300, 0x310]) & 0xFF == 0)
        let ideal = GuestPortCodec.rect(guest.read(0x310, 8)!, 0)
        #expect(ideal.width == 120 && ideal.height == 90, "\(ideal) from \(content)")
        #expect(ideal.top >= 20 && ideal.bottom <= 480 && ideal.left >= 0 && ideal.right <= 640)
        #expect(guest.call("ZoomWindowIdeal", [window, 8, 0x300]) == 0)
        #expect(guest.runtime.windows?.content(of: window) == ideal)
        #expect(guest.call("IsWindowInStandardState", [window, 0x300, 0]) & 0xFF == 1)
        #expect(guest.call("ZoomWindowIdeal", [window, 7, 0x300]) == 0)
        #expect(guest.runtime.windows?.content(of: window) == content)
    }

    @Test func anIdealSizeTooLargeIsTheRoomUnderTheMenuBar() {
        let content = Rect(top: 100, left: 200, bottom: 200, right: 400)
        let structure = Rect(top: 80, left: 194, bottom: 206, right: 406)
        let ideal = GuestWindows.idealStandardState(content: content, structure: structure,
                                                    idealSize: Point(v: 2000, h: 2000))
        // The frame fills the screen under the menu bar.
        #expect(ideal == Rect(top: 40, left: 6, bottom: 474, right: 634))
        // No size asked for is all the room too.
        #expect(GuestWindows.idealStandardState(content: content, structure: structure, idealSize: .zero) == ideal)
    }

    @Test func aWindowIsCenteredOrPutWhereAnAlertGoes() throws {
        let guest = try Guest()
        let window = guest.window()
        let content = try #require(guest.runtime.windows?.content(of: window))
        #expect(guest.call("RepositionWindow", [window, 0, 1]) == 0)
        let centered = try #require(guest.runtime.windows?.content(of: window))
        #expect(centered.width == content.width && centered.height == content.height)
        #expect(Int(centered.left) + Int(centered.right) == 640)
        #expect(Int(centered.top) + Int(centered.bottom) == 500)
        #expect(guest.call("RepositionWindow", [window, 0, 7]) == 0)
        let alert = try #require(guest.runtime.windows?.content(of: window))
        #expect(alert.left == centered.left && alert.top < centered.top)
        // Cascading one window leaves it where it is.
        #expect(guest.call("RepositionWindow", [window, 0, 4]) == 0)
        #expect(guest.runtime.windows?.content(of: window) == alert)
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
