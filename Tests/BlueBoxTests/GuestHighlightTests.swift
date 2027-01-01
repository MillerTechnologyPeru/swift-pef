import Graphite
import Testing
@testable import BlueBox

/// InvertRect with the highlight bit of HiliteMode clear, which is how a program shows a selection.
@Suite struct GuestHighlightTests {
    private typealias Guest = GuestControlTests.Guest

    /// A window whose content begins at (40, 10): returns the guest, the screen and a local rectangle's address.
    private func start() throws -> (Guest, PixelBuffer) {
        let guest = try Guest()
        let window = guest.window()
        guest.call("SetPort", [window])
        let screen = try #require(guest.runtime.screen)
        // The rectangle (5, 5, 25, 15) in the window, which is white there.
        _ = guest.write(0x300, [0, 5, 0, 5, 0, 25, 0, 15])
        // A black dot standing for text.
        _ = guest.write(0x310, [0, 8, 0, 8, 0, 9, 0, 9])
        guest.call("PaintRect", [0x310])
        // The highlight color.
        _ = guest.write(0x320, [0x33, 0x33, 0x66, 0x66, 0x99, 0x99])
        guest.call("HiliteColor", [0x320])
        return (guest, screen)
    }

    private func color(_ screen: PixelBuffer, _ v: Int16, _ h: Int16) -> RGBColor? {
        screen.color(at: Point(v: 40 + v, h: 10 + h))
    }

    @Test func swapsTheBackgroundAndTheHighlightColor() throws {
        let (guest, screen) = try start()
        guest.call("LMSetHiliteMode", [0x7F])
        guest.call("InvertRect", [0x300])
        #expect(color(screen, 7, 7) == RGBColor(red8: 0x33, green8: 0x66, blue8: 0x99))
        // Text stays as it is.
        #expect(color(screen, 8, 8) == .black)
        // The bit is set again after each use.
        guest.call("LMSetHiliteMode", [0x7F])
        guest.call("InvertRect", [0x300])
        #expect(color(screen, 7, 7) == .white)
    }

    @Test func invertsPlainlyWhileTheBitIsSet() throws {
        let (guest, screen) = try start()
        guest.call("InvertRect", [0x300])
        #expect(color(screen, 7, 7) == .black)
        #expect(color(screen, 8, 8) == .white)
    }
}
