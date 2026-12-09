import CMORA
import Graphite
import Testing
@testable import BlueBox

@Suite struct GuestMenuExportTests {
    private func makeRuntime() throws -> (ToolboxRuntime, MORAInvocationFrame) {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        func call(_ name: String) {
            _ = runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                                 frame: &frame, writeGuest: { _, _ in true })
        }
        call("InitWindows")
        call("InitMenus")
        let menu = Menu(menuID: 129, title: PascalString("File"))
        menu.append(classic: "New/N")
        menu.append(classic: "-")
        menu.append(classic: "(Quit/Q")
        runtime.menuManager?.bar.insert(menu, beforeID: 0)
        return (runtime, frame)
    }

    @Test func describesTheBarForAHost() throws {
        let (runtime, _) = try makeRuntime()
        let snapshot = try #require(runtime.menuManager).snapshot
        #expect(snapshot.menus.map(\.title) == ["File"])
        let items = snapshot.menus[0].items
        #expect(items.map(\.text) == ["New", "-", "Quit"])
        #expect(items.map(\.isEnabled) == [true, true, false])
        #expect(items.map(\.isSeparator) == [false, true, false])
        #expect(items.map(\.key) == ["N", "", "Q"])
    }

    @Test func identifiersSayWhichChoiceAnItemIs() throws {
        let (runtime, _) = try makeRuntime()
        let snapshot = try #require(runtime.menuManager).snapshot
        let quit = snapshot.menus[0].items[2].id
        #expect(snapshot.choice(for: quit) == MenuSelection(menuID: 129, itemIndex: 3))
        #expect(snapshot.choice(for: snapshot.menus[0].id) == nil)
        #expect(snapshot.choice(for: 99 << 16 | 1) == nil)
    }

    @Test func aChoiceMadeOutsideAnswersMenuSelect() throws {
        var (runtime, frame) = try makeRuntime()
        runtime.menuChoices.push(MenuSelection(menuID: 129, itemIndex: 1))
        runtime.deliverMenuChoice()
        // It arrives as a mouse-down in the menu bar, which the program answers with MenuSelect.
        #expect(runtime.events.next(mask: 0xFFFF, remove: true)?.what == 1)
        #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: "MenuSelect", symbolClass: .tVector),
                                 frame: &frame))
        #expect(frame.returnGPR == 129 << 16 | 1)
        #expect(runtime.menuManager?.bar.hilitedMenuID == 129)
        #expect(runtime.pendingMenuChoice == nil)
    }

    @Test func tellsTheObserverOnlyWhatChanged() throws {
        var (runtime, _) = try makeRuntime()
        let seen = Seen()
        runtime.menuObserver = { seen.add($0) }
        runtime.publishMenus()
        runtime.publishMenus()
        #expect(seen.count == 1)
        runtime.menuManager?.bar.menus[0].setEnabled(false, at: 0)
        runtime.publishMenus()
        #expect(seen.count == 2)
    }

    @Test func invalMenuBarDrawsTheBarAtTheNextEventCall() throws {
        var (runtime, frame) = try makeRuntime()
        let manager = try #require(runtime.menuManager)
        #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: "InvalMenuBar", symbolClass: .tVector),
                                 frame: &frame))
        #expect(manager.needsDraw)
        manager.draw(fonts: nil)
        #expect(!manager.needsDraw)
    }

    private final class Seen: @unchecked Sendable {
        private(set) var count = 0
        func add(_: GuestMenuSnapshot) { count += 1 }
    }
}
