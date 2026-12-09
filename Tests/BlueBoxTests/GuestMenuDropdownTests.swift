import CMORA
import Graphite
import Testing
@testable import BlueBox

@Suite struct GuestMenuDropdownTests {
    private func makeManager() throws -> (HeadlessMenuManager, GraphicsDevice, FontRegistry) {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        _ = runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: "InitWindows", symbolClass: .tVector),
                             frame: &frame, writeGuest: { _, _ in true })
        let screen = try #require(runtime.quickDraw.mainDevice)
        _ = runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: "InitMenus", symbolClass: .tVector), frame: &frame)
        let manager = try #require(runtime.menuManager)
        let fonts = FontRegistry()
        _ = fonts.face(family: FontRegistry.systemFont)
        let menu = Menu(menuID: 129, title: PascalString("File"))
        menu.append(classic: "New/N")
        menu.append(classic: "-")
        menu.append(classic: "(Quit/Q")
        manager.bar.insert(menu, beforeID: 0)
        manager.markSeparators()
        return (manager, screen, fonts)
    }

    @Test func dropsAMenuDownAndPutsBackWhatItCovered() throws {
        let (manager, screen, fonts) = try makeManager()
        let menu = try #require(manager.bar.menu(id: 129))
        let title = try #require(manager.titleRects(fonts: fonts)[129])
        let bounds = manager.dropdownBounds(of: menu, title: title, fonts: fonts)
        #expect(bounds.top == 21)
        #expect(bounds.left >= title.left - 1)
        let before = screen.pixels.value(at: Point(v: bounds.top + 1, h: bounds.left + 1))
        let dropdown = try #require(manager.open(menu, bounds: bounds, hilited: 0, fonts: fonts))
        // The first item is hilited, so inverted from the white of the menu.
        #expect(screen.pixels.value(at: Point(v: bounds.top + 1, h: bounds.left + 1)) != before)
        manager.close(dropdown)
        #expect(screen.pixels.value(at: Point(v: bounds.top + 1, h: bounds.left + 1)) == before)
    }

    @Test func dividesAtAHyphen() throws {
        let (manager, _, _) = try makeManager()
        let menu = try #require(manager.bar.menu(id: 129))
        #expect(menu.items.map(\.isSeparator) == [false, true, false])
    }

    @Test func drawsTheAppleMenuTitleAsAnApple() throws {
        let (manager, screen, fonts) = try makeManager()
        manager.bar.insert(Menu(menuID: 128, title: PascalString(bytes: [0x14])), beforeID: 129)
        manager.draw(fonts: fonts)
        let title = try #require(manager.titleRects(fonts: fonts)[128])
        // The middle of the apple's body is black.
        #expect(screen.pixels.value(at: Point(v: 10, h: title.left + 13)) == 0)
    }

    @Test func showsAnEllipsisAsPeriods() {
        #expect(HeadlessMenuManager.displayed([0x4F, 0xC9]) == Array("O...".utf8))
    }
}
