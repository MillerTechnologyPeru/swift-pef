import Graphite
import Testing
@testable import BlueBox

/// OpenPicture to ClosePicture: what is drawn meanwhile is the picture, and not on the screen.
@Suite struct GuestPictureRecordingTests {
    private typealias Guest = GuestControlTests.Guest

    @Test func whatIsDrawnWhileAPictureIsOpenIsThePicture() throws {
        let guest = try Guest()
        let window = guest.window()
        guest.call("SetPort", [window])
        let screen = try #require(guest.runtime.screen)
        let before = screen.bytes

        // A picture 40 by 60, with a rectangle painted in it.
        _ = guest.write(0x300, [0, 0, 0, 0, 0, 40, 0, 60])
        #expect(screen.color(at: Point(v: 60, h: 40)) == .white)
        _ = guest.write(0x310, [0, 10, 0, 20, 0, 30, 0, 50])
        let handle = guest.call("OpenPicture", [0x300])
        #expect(handle != 0)
        guest.call("PaintRect", [0x310])
        #expect(screen.bytes == before)
        guest.call("ClosePicture")

        let size = Int(guest.call("GetHandleSize", [handle]))
        let bytes = try #require(guest.read(guest.long(handle), size))
        let picture = try Picture(bytes: bytes)
        #expect(picture.frame == Rect(top: 0, left: 0, bottom: 40, right: 60))
        let pixels = PixelBuffer(bounds: picture.frame, format: .argb32)
        picture.draw(in: Port(pixels: pixels), destination: picture.frame)
        #expect(pixels.color(at: Point(v: 20, h: 30)) == .black)
        #expect(pixels.color(at: Point(v: 5, h: 5)) == .white)
        #expect(pixels.color(at: Point(v: 30, h: 50)) == .white)

        // The port draws on the screen again.
        guest.call("PaintRect", [0x310])
        // The window's content begins at (40, 10).
        #expect(screen.color(at: Point(v: 60, h: 40)) == .black)
        guest.call("KillPicture", [handle])
    }

    @Test func aPictureWithNothingDrawnIsBlank() throws {
        let guest = try Guest()
        guest.call("SetPort", [guest.window()])
        _ = guest.write(0x300, [0, 0, 0, 0, 0, 8, 0, 8])
        let handle = guest.call("OpenPicture", [0x300])
        guest.call("ClosePicture")
        // Closing again is nothing.
        guest.call("ClosePicture")
        let size = Int(guest.call("GetHandleSize", [handle]))
        let picture = try Picture(bytes: try #require(guest.read(guest.long(handle), size)))
        let pixels = PixelBuffer(bounds: picture.frame, format: .argb32)
        pixels.fill(picture.frame, with: 0xFF00_0000)
        picture.draw(in: Port(pixels: pixels), destination: picture.frame)
        #expect(pixels.color(at: Point(v: 4, h: 4)) == .white)
    }
}
