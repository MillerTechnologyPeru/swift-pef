import CMORA
import Graphite
import Testing
@testable import BlueBox

/// Calls a program makes before its first window: what Gestalt says of QuickDraw, ParamText with strings
/// left out, the port InitWindows leaves current, the System file's cursors and a menu bar from an 'MBAR'.
@Suite struct GuestStartupCallsTests {
    typealias Guest = GuestControlTests.Guest

    /// A 'MENU' with a title and no items.
    static func menu(_ id: Int16, _ title: String) -> [UInt8] {
        GuestPortCodec.bytes(UInt16(bitPattern: id)) + [0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF]
            + [UInt8(title.utf8.count)] + title.utf8 + [0]
    }

    @Test func gestaltAnswersColorQuickDraw() throws {
        let guest = try Guest()
        // Gestalt('qd  ', &response): gestalt32BitQD13.
        #expect(guest.call("Gestalt", [0x7164_2020, 0x300]) == 0)
        #expect(guest.long(0x300) == 0x0230)
    }

    @Test func paramTextTakesNILForNoText() throws {
        let guest = try Guest()
        guest.call("InitDialogs")
        _ = guest.write(0x300, [2, 0x4F, 0x4B])
        #expect(guest.serves("ParamText", [0x300, 0, 0, 0]).served)
        #expect(guest.runtime.guestMemoryFault == nil)
    }

    @Test func initWindowsLeavesTheWindowManagerPortCurrent() throws {
        let guest = try Guest()
        guest.call("InitGraf", [0x2000])
        guest.call("InitFonts")
        guest.call("InitWindows")
        guest.call("GetPort", [0x300])
        guest.call("GetWMgrPort", [0x304])
        #expect(guest.long(0x300) != 0 && guest.long(0x300) == guest.long(0x304))
        // thePort is what a program reads the text settings through.
        #expect(guest.long(0x2000) == guest.long(0x304))
    }

    @Test func theSystemsCursorsAreFoundWhenTheProgramHasNone() throws {
        let guest = try Guest()
        let iBeam = guest.call("GetCursor", [1])
        #expect(iBeam != 0)
        #expect(guest.read(guest.long(iBeam), 68) == Cursor.iBeam.curs)
        // The same handle each time, and all four of them.
        #expect(guest.call("GetCursor", [1]) == iBeam)
        #expect(guest.read(guest.long(guest.call("GetCursor", [4])), 68) == Cursor.watch.curs)
        #expect(guest.call("GetCursor", [5]) == 0)
    }

    @Test func aProgramsOwnCursorComesFirst() throws {
        let own = Cursor.arrow.curs
        let guest = try Guest(extra: [(resource: Resource(type: "CURS", id: 1), bytes: own)])
        #expect(guest.read(guest.long(guest.call("GetCursor", [1])), 68) == own)
    }

    @Test func aMenuBarResourceBecomesTheBar() throws {
        let guest = try Guest(extra: [
            // 'MBAR' 128: two menus, and one that isn't there.
            (resource: Resource(type: "MBAR", id: 128), bytes: [0, 3, 0, 129, 0, 130, 0, 131]),
            (resource: Resource(type: "MENU", id: 129), bytes: Self.menu(129, "File")),
            (resource: Resource(type: "MENU", id: 130), bytes: Self.menu(130, "Edit")),
        ])
        guest.call("InitGraf", [0x2000])
        guest.call("InitFonts")
        guest.call("InitWindows")
        guest.call("InitMenus")
        let list = guest.call("GetNewMBar", [128])
        #expect(list != 0)
        // Nothing is in the bar until SetMenuBar.
        #expect(guest.call("GetMenuHandle", [129]) == 0)
        guest.call("SetMenuBar", [list])
        let file = guest.call("GetMenuHandle", [129])
        #expect(file != 0 && guest.call("GetMenuHandle", [130]) != 0)
        #expect(guest.call("GetMenuHandle", [131]) == 0)
        // GetMenu finds the menu GetNewMBar read.
        #expect(guest.call("GetMenu", [129]) == file)
        // GetMenuBar lists the bar: two menus, in order.
        let current = guest.call("GetMenuBar")
        #expect(guest.read(guest.long(current), 6) == [0, 2, 0, 129, 0, 130])
        #expect(guest.call("GetNewMBar", [999]) == 0)
    }
}
