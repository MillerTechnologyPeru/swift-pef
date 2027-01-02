import CMORA
import Foundation
import Graphite
import Testing
@testable import BlueBox

/// Alerts and dialogs with items that aren't buttons or text, and the keys that answer them.
@Suite struct GuestAlertItemTests {
    private typealias Guest = GuestControlTests.Guest

    /// 'ALRT' and 'DLOG' 128 over 'DITL' 128: an OK button, a line of text, an icon and an item the
    /// program draws.
    private static func resources() -> [(resource: Resource, bytes: [UInt8])] {
        var alert = BigEndianWriter()
        alert.write(Rect(top: 10, left: 10, bottom: 100, right: 210))
        alert.write(Int16(128))
        alert.write(UInt16(0x5555))
        var dialog = BigEndianWriter()
        dialog.write(Rect(top: 10, left: 10, bottom: 100, right: 210))
        dialog.write(Int16(1))
        dialog.write(UInt16(0x0100))
        dialog.write(UInt16(0))
        dialog.write(UInt32(0))
        dialog.write(Int16(128))
        dialog.write(UInt8(0))
        var list = BigEndianWriter()
        list.write(UInt16(3))
        func item(_ rect: Rect, _ type: UInt8, _ data: [UInt8]) {
            list.write(UInt32(0))
            list.write(rect)
            list.write(type)
            list.write(UInt8(data.count))
            list.write(bytes: data)
            list.align(to: 2)
        }
        item(Rect(top: 60, left: 120, bottom: 80, right: 180), 4, Array("OK".utf8))
        item(Rect(top: 10, left: 50, bottom: 50, right: 190), 0x88, Array("Saved.".utf8))
        // An icon, by its resource's ID, and a user item, which has no data.
        item(Rect(top: 10, left: 10, bottom: 42, right: 42), 0xA0, [0, 1])
        item(Rect(top: 55, left: 10, bottom: 85, right: 100), 0x80, [])
        return [(resource: Resource(type: "ALRT", id: 128), bytes: alert.bytes),
                (resource: Resource(type: "DLOG", id: 128), bytes: dialog.bytes),
                (resource: Resource(type: "DITL", id: 128), bytes: list.bytes)]
    }

    private let keyDownMask: UInt32 = 0x0008

    @Test func itemsThatAreNotButtonsOrTextKeepTheirNumbers() throws {
        let file = try ResourceFile(bytes: ResourceMap.write(Self.resources()))
        let alert = try GuestAlert(id: 128, resources: file, parameters: [])
        #expect(alert.items.count == 4)
        #expect(alert.items.map(\.isDrawn) == [true, true, false, false])
        #expect(alert.items[0].isButton && alert.items[1].text == "Saved.")
        // Neither is a button to press.
        #expect(!alert.items[2].isButton && !alert.items[3].isButton)
        #expect(alert.items[2].bounds == Rect(top: 10, left: 10, bottom: 42, right: 42))
    }

    @Test func onlyTheButtonAndTheTextAreDrawn() throws {
        let file = try ResourceFile(bytes: ResourceMap.write(Self.resources()))
        let alert = try GuestAlert(id: 128, resources: file, parameters: [])
        let screen = GraphicsDevice.screen(width: 640, height: 480, depth: 32)
        alert.draw(on: screen, fonts: FontRegistry(), font: 0)
        func isBlank(_ rect: Rect) -> Bool {
            (rect.top ..< rect.bottom).allSatisfy { v in
                (rect.left ..< rect.right).allSatisfy { screen.pixels.color(at: Point(v: v + 10, h: $0 + 10)) == .white }
            }
        }
        #expect(isBlank(alert.items[2].bounds) && isBlank(alert.items[3].bounds))
        #expect(!isBlank(alert.items[0].bounds) && !isBlank(alert.items[1].bounds))
    }

    @Test func theReturnKeyThatAnswersAnAlertIsNotLeftInTheQueue() throws {
        let guest = try Guest(extra: Self.resources())
        _ = guest.window()
        guest.call("InitDialogs")
        guest.runtime.receive(.key(36, down: true, repeats: false))
        #expect(guest.call("EventAvail", [keyDownMask, 0x380]) == 1)
        // The alert is shown, icon and all, and Return presses its first button.
        #expect(guest.call("Alert", [128, 0]) == 1)
        #expect(guest.runtime.pendingAlert == nil)
        #expect(guest.call("GetNextEvent", [keyDownMask, 0x380]) == 0)
    }

    @Test func aKeyStruckWhileAnAlertIsUpAnswersItAndIsNotLeft() throws {
        let guest = try Guest(extra: Self.resources())
        _ = guest.window()
        guest.call("InitDialogs")
        // Enter, pressed and let go between two looks at the keyboard, after a click on no button.
        var polls: [[HostInput]] = [
            [.mouseButton(Point(v: 20, h: 20), down: true), .mouseButton(Point(v: 20, h: 20), down: false)],
            [.key(76, down: true, repeats: false), .key(76, down: false, repeats: false)],
        ]
        guest.runtime.waitForInput = { polls.isEmpty ? nil : polls.removeFirst() }
        #expect(guest.call("StopAlert", [128, 0]) == 1)
        #expect(polls.isEmpty)
        // Neither the key nor the clicks are the program's.
        #expect(guest.call("GetNextEvent", [0x003E, 0x380]) == 0)
    }

    @Test func theReturnKeyThatAnswersADialogIsNotLeftInTheQueue() throws {
        let guest = try Guest(extra: Self.resources())
        _ = guest.window()
        guest.call("InitDialogs")
        let dialog = guest.call("GetNewDialog", [128, 0, 0xFFFF_FFFF])
        #expect(dialog != 0)
        guest.runtime.receive(.key(36, down: true, repeats: false))
        guest.call("ModalDialog", [0, 0x300])
        #expect(guest.read(0x300, 2)! == [0, 1])
        #expect(guest.call("GetNextEvent", [keyDownMask, 0x380]) == 0)
    }
}
