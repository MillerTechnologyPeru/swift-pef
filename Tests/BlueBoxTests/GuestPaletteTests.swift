import Graphite
import Testing
@testable import BlueBox

/// The Palette Manager calls a program reads its window's colors with.
@Suite struct GuestPaletteTests {
    private typealias Guest = GuestControlTests.Guest

    /// 'pltt' 128, the ID of the window's 'WIND': two entries, each a color, a usage, a tolerance and six
    /// bytes more, after a header of sixteen.
    private static let palette: [UInt8] = [0, 2] + [UInt8](repeating: 0, count: 14)
        + [0x11, 0x11, 0x22, 0x22, 0x33, 0x33, 0, 2, 0, 0] + [UInt8](repeating: 0, count: 6)
        + [0xFF, 0xFF, 0, 0, 0x80, 0x00, 0, 2, 0, 0] + [UInt8](repeating: 0, count: 6)

    private func guest() throws -> Guest {
        let guest = try Guest(extra: [(resource: Resource(type: "pltt", id: 128), bytes: Self.palette)])
        guest.call("InitGraf", [0x2000])
        guest.call("InitFonts")
        guest.call("InitWindows")
        return guest
    }

    @Test func aPaletteIsMadeFromItsResource() throws {
        let guest = try guest()
        let palette = guest.call("GetNewPalette", [128])
        #expect(palette != 0)
        // The record is laid out as the resource is.
        #expect(guest.call("GetHandleSize", [palette]) == 48)
        #expect(guest.read(guest.long(palette), 48)! == Self.palette)
        // Each call's palette is the program's own.
        let another = guest.call("GetNewPalette", [128])
        #expect(another != 0 && another != palette)
        #expect(guest.call("GetNewPalette", [129]) == 0)
    }

    @Test func anEntrysColorIsRead() throws {
        let guest = try guest()
        let palette = guest.call("GetNewPalette", [128])
        guest.call("GetEntryColor", [palette, 0, 0x300])
        #expect(guest.read(0x300, 6)! == [0x11, 0x11, 0x22, 0x22, 0x33, 0x33])
        guest.call("GetEntryColor", [palette, 1, 0x300])
        #expect(guest.read(0x300, 6)! == [0xFF, 0xFF, 0, 0, 0x80, 0x00])
        // An entry the palette doesn't have leaves the color.
        guest.call("GetEntryColor", [palette, 2, 0x300])
        #expect(guest.read(0x300, 6)! == [0xFF, 0xFF, 0, 0, 0x80, 0x00])
        // A color the program wrote in the record is the one read.
        _ = guest.write(guest.long(palette) + 16, [0, 1, 0, 2, 0, 3])
        guest.call("GetEntryColor", [palette, 0, 0x300])
        #expect(guest.read(0x300, 6)! == [0, 1, 0, 2, 0, 3])
    }

    @Test func aColorWindowHasThePaletteWithItsID() throws {
        let guest = try guest()
        let window = guest.call("GetNewCWindow", [128, 0, 0xFFFF_FFFF])
        let palette = guest.call("GetPalette", [window])
        #expect(palette != 0)
        // The window's palette is made once.
        #expect(guest.call("GetPalette", [window]) == palette)
        guest.call("GetEntryColor", [palette, 0, 0x300])
        #expect(guest.read(0x300, 6)! == [0x11, 0x11, 0x22, 0x22, 0x33, 0x33])
    }

    @Test func otherWindowsHaveNone() throws {
        let guest = try guest()
        // A window that isn't a color one, and one not made from a resource.
        let plain = guest.call("GetNewWindow", [128, 0, 0xFFFF_FFFF])
        #expect(guest.call("GetPalette", [plain]) == 0)
        _ = guest.write(0x300, [0, 60, 0, 60, 0, 160, 0, 200])
        _ = guest.write(0x310, [0])
        let made = guest.call("NewCWindow", [0, 0x300, 0x310, 1, 4, 0xFFFF_FFFF, 1, 0])
        #expect(made != 0 && guest.call("GetPalette", [made]) == 0)
        // The application's own is 'pltt' 0, which this program hasn't.
        #expect(guest.call("GetPalette", [0xFFFF_FFFF]) == 0)
    }
}
