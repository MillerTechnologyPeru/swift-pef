import Graphite
import Testing
@testable import BlueBox

/// PlotIconID draws the program's icon resources.
@Suite struct GuestIconTests {
    private typealias Guest = GuestControlTests.Guest

    /// A small icon, 'ics#' 300: all black, with its mask all set.
    private func start() throws -> (Guest, PixelBuffer) {
        let icon = [UInt8](repeating: 0xFF, count: 32) + [UInt8](repeating: 0xFF, count: 32)
        let guest = try Guest(extra: [(resource: Resource(type: "ics#", id: 300), bytes: icon)])
        let window = guest.window()
        guest.call("SetPort", [window])
        // Content begins at (40, 10): the rectangle (10, 10, 34, 34) in it is 24 pixels square, so the icon is
        // centered with 4 pixels each side.
        _ = guest.write(0x300, [0, 10, 0, 10, 0, 34, 0, 34])
        return (guest, try #require(guest.runtime.screen))
    }

    private func color(_ screen: PixelBuffer, _ v: Int16, _ h: Int16) -> RGBColor? {
        screen.color(at: Point(v: 40 + v, h: 10 + h))
    }

    @Test func drawsTheIconCenteredInItsRectangle() throws {
        let (guest, screen) = try start()
        #expect(guest.call("PlotIconID", [0x300, 0, 0, 300]) == 0)
        #expect(color(screen, 14, 14) == .black && color(screen, 29, 29) == .black)
        #expect(color(screen, 13, 14) == .white && color(screen, 30, 29) == .white)
    }

    @Test func aDisabledIconIsLighter() throws {
        let (guest, screen) = try start()
        guest.call("PlotIconID", [0x300, 0, 1, 300])
        let drawn = try #require(color(screen, 20, 20))
        #expect(drawn != .black && drawn != .white)
    }

    @Test func anIconThatIsNotThereIsNotServed() throws {
        let (guest, _) = try start()
        #expect(!guest.serves("PlotIconID", [0x300, 0, 0, 999]).served)
    }
}
