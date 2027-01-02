import Graphite
import Testing
@testable import BlueBox

/// The printer that prints to files: a page drawn in the printing port is a 'PICT' file.
@Suite struct GuestPrintingTests {
    private typealias Guest = GuestControlTests.Guest

    @Test func aPrintRecordIsFilledWithAPage() throws {
        let guest = try Guest()
        _ = guest.window()
        guest.call("PrOpen")
        #expect(guest.call("PrError") == 0)
        let record = guest.call("NewHandleClear", [120])
        // A record never filled is changed by PrValidate; a filled one isn't.
        #expect(guest.call("PrValidate", [record]) & 0xFF == 1)
        #expect(guest.call("PrValidate", [record]) & 0xFF == 0)
        let bytes = guest.read(guest.long(record), 120)!
        #expect(GuestPortCodec.rect(bytes, 8) == Rect(top: 0, left: 0, bottom: 730, right: 552))
        #expect(GuestPortCodec.rect(bytes, 16) == Rect(top: -31, left: -30, bottom: 761, right: 582))
        // Every page, once.
        #expect(Array(bytes[62 ..< 68]) == [0, 1, 0x27, 0x0F, 0, 1])
        #expect(guest.call("PrJobDialog", [record]) & 0xFF == 1)
        #expect(guest.call("PrStlDialog", [record]) & 0xFF == 1)
        guest.call("PrSetError", [0xFFFF_FF80])
        #expect(Int16(truncatingIfNeeded: guest.call("PrError")) == -128)
        guest.call("PrClose")
        #expect(guest.call("PrError") == 0)
    }

    @Test func aPageDrawnIsAPictureFile() throws {
        let guest = try Guest()
        let window = guest.window()
        let screen = try #require(guest.runtime.screen)
        let before = screen.bytes
        guest.call("PrOpen")
        let record = guest.call("NewHandleClear", [120])
        guest.call("PrintDefault", [record])
        let port = guest.call("PrOpenDoc", [record, 0, 0])
        #expect(port != 0 && guest.call("PrError") == 0)
        // The port is the page's size.
        #expect(GuestPortCodec.rect(guest.read(port + 16, 8)!, 0) == Rect(top: 0, left: 0, bottom: 730, right: 552))
        guest.call("PrOpenPage", [port, 0])
        _ = guest.write(0x300, [0, 100, 0, 50, 0, 200, 0, 150])
        guest.call("PaintRect", [0x300])
        guest.call("PrClosePage", [port])
        #expect(guest.call("PrError") == 0)
        guest.call("PrCloseDoc", [port])
        guest.call("PrPicFile", [record, 0, 0, 0, 0x400])
        guest.call("PrClose")
        // None of it was drawn on the screen.
        #expect(screen.bytes == before)
        _ = window

        // The file: 512 bytes, then a picture of the page.
        let name = Array("Printed Page 1".utf8)
        _ = guest.write(0x500, [UInt8(name.count)] + name)
        #expect(guest.call("FSOpen", [0x500, 0, 0x540]) == 0)
        let reference = UInt32(GuestPortCodec.word(guest.read(0x540, 2)!, 0))
        #expect(guest.call("GetEOF", [reference, 0x544]) == 0)
        let size = guest.long(0x544)
        #expect(size > 512)
        let buffer = guest.call("NewPtr", [size])
        #expect(guest.call("FSRead", [reference, 0x544, buffer]) == 0)
        guest.call("FSClose", [reference])
        let picture = try Picture(file: try #require(guest.read(buffer, Int(size))))
        #expect(picture.frame == Rect(top: 0, left: 0, bottom: 730, right: 552))
        let pixels = PixelBuffer(bounds: picture.frame, format: .argb32)
        picture.draw(in: Port(pixels: pixels), destination: picture.frame)
        #expect(pixels.color(at: Point(v: 150, h: 100)) == .black)
        #expect(pixels.color(at: Point(v: 50, h: 100)) == .white)
    }

    @Test func theJobDialogIsMadeByTheProgramThenRun() throws {
        let guest = try Guest()
        _ = guest.window()
        guest.call("InitDialogs")
        guest.call("PrOpen")
        let record = guest.call("NewHandleClear", [120])
        guest.call("PrintDefault", [record])
        // PrDlgMain calls the program's procedure with the record; it answers the dialog PrJobInit made.
        guest.call("PrDlgMain", [record, 0x5000])
        let taken = guest.runtime.takeAppleEventCallback()
        let made = try #require(taken)
        #expect(made.vector == 0x5000 && made.arguments == [record])
        let dialog = guest.call("PrJobInit", [record])
        #expect(dialog != 0)
        // The record holds the print record, and an item procedure to call.
        #expect(guest.long(dialog + 178) == record)
        #expect(guest.long(dialog + 174) != 0)
        #expect(guest.call("CountDITL", [dialog]) == 3)
        // Return confirms it.
        guest.runtime.receive(.key(36, down: true, repeats: false))
        #expect(guest.runtime.completeAppleEventCallback(result: dialog, read: guest.read, write: guest.write) == 1)
        #expect(guest.runtime.takeAppleEventCallback() == nil)
    }

    @Test func theProgramsItemProcedureSeesEachItem() throws {
        let guest = try Guest()
        _ = guest.window()
        guest.call("InitDialogs")
        let record = guest.call("NewHandleClear", [120])
        guest.call("PrDlgMain", [record, 0x5000])
        _ = guest.runtime.takeAppleEventCallback()
        let dialog = guest.call("PrJobInit", [record])
        // The standard procedure, which a program's own calls through, is answered without running anything.
        guest.call("CallUniversalProc", [guest.long(dialog + 174), 0x2C0, dialog, 2])
        #expect(guest.runtime.takeAppleEventCallback() == nil)
        _ = guest.write(dialog + 174, [0, 0, 0x60, 0])
        // Escape is the second item, which the program's procedure is told of; it cancels.
        guest.runtime.receive(.key(53, down: true, repeats: false))
        #expect(guest.runtime.completeAppleEventCallback(result: dialog, read: guest.read, write: guest.write) == nil)
        let taken = guest.runtime.takeAppleEventCallback()
        let hit = try #require(taken)
        #expect(hit.vector == 0x6000 && hit.arguments == [dialog, 2])
        #expect(guest.runtime.completeAppleEventCallback(read: guest.read, write: guest.write) == 0)
    }
}
