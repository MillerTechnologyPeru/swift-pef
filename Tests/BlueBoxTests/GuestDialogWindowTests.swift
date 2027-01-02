import CMORA
import Foundation
import Graphite
import Testing
@testable import BlueBox

/// Dialogs as windows: their items, the keys and clicks that work them, and pop-up menus among them.
@Suite struct GuestDialogWindowTests {
    private typealias Guest = GuestControlTests.Guest

    /// 'DLOG' 128 over 'DITL' 128: OK, Cancel, a line of text, two fields and a pop-up menu, which is
    /// 'CNTL' 200 over 'MENU' 200.
    private static func resources() -> [(resource: Resource, bytes: [UInt8])] {
        var dialog = BigEndianWriter()
        dialog.write(Rect(top: 60, left: 40, bottom: 260, right: 340))
        dialog.write(Int16(1))
        dialog.write(UInt16(0x0100))
        dialog.write(UInt16(0))
        dialog.write(UInt32(0x1234))
        dialog.write(Int16(128))
        dialog.write(UInt8(0))
        var list = BigEndianWriter()
        list.write(UInt16(5))
        func item(_ rect: Rect, _ type: UInt8, _ data: [UInt8]) {
            list.write(UInt32(0))
            list.write(rect)
            list.write(type)
            list.write(UInt8(data.count))
            list.write(bytes: data)
            list.align(to: 2)
        }
        item(Rect(top: 160, left: 220, bottom: 180, right: 280), 4, Array("OK".utf8))
        item(Rect(top: 160, left: 140, bottom: 180, right: 200), 4, Array("Cancel".utf8))
        item(Rect(top: 10, left: 10, bottom: 26, right: 200), 0x88, Array("Name:".utf8))
        item(Rect(top: 40, left: 10, bottom: 56, right: 200), 0x10, Array("one".utf8))
        item(Rect(top: 70, left: 10, bottom: 86, right: 200), 0x10, [])
        item(Rect(top: 100, left: 10, bottom: 120, right: 200), 0x07, [0, 200])
        var control = BigEndianWriter()
        control.write(Rect(top: 0, left: 0, bottom: 20, right: 190))
        control.write(Int16(0))
        control.write(UInt8(1))
        control.write(UInt8(0))
        control.write(Int16(0))
        control.write(Int16(200))
        control.write(Int16(1008))
        control.write(UInt32(0))
        control.write(UInt8(0))
        var menu = BigEndianWriter()
        menu.write(Int16(200))
        menu.write(UInt16(0))
        menu.write(UInt16(0))
        menu.write(UInt16(0))
        menu.write(UInt16(0))
        menu.write(UInt32(0xFFFF_FFFF))
        menu.write(UInt8(1))
        menu.write(bytes: Array("P".utf8))
        for name in ["Black", "White", "Gray"] {
            menu.write(UInt8(name.utf8.count))
            menu.write(bytes: Array(name.utf8))
            menu.write(UInt32(0))
        }
        menu.write(UInt8(0))
        return [(resource: Resource(type: "DLOG", id: 128), bytes: dialog.bytes),
                (resource: Resource(type: "DITL", id: 128), bytes: list.bytes),
                (resource: Resource(type: "CNTL", id: 200), bytes: control.bytes),
                (resource: Resource(type: "MENU", id: 200), bytes: menu.bytes)]
    }

    private func dialog(_ guest: Guest) -> UInt32 {
        _ = guest.window()
        guest.call("InitMenus")
        guest.call("InitDialogs")
        return guest.call("GetNewDialog", [128, 0, 0xFFFF_FFFF])
    }

    private func text(_ guest: Guest, _ dialog: UInt32, item: UInt32) -> String {
        guest.call("GetDialogItem", [dialog, item, 0x300, 0x304, 0x308])
        let handle = guest.long(0x304)
        let size = Int(guest.call("GetHandleSize", [handle]))
        return String(decoding: guest.read(guest.long(handle), size)!, as: UTF8.self)
    }

    @Test func aDialogIsAWindowWithItsItems() throws {
        let guest = try Guest(extra: Self.resources())
        let dialog = dialog(guest)
        #expect(dialog != 0 && guest.call("FrontWindow") == dialog)
        // windowKind is a dialog's, and the reference constant the template's.
        #expect(guest.read(dialog + 108, 2)! == [0, 2])
        #expect(guest.call("GetWRefCon", [dialog]) == 0x1234)
        #expect(guest.call("CountDITL", [dialog]) == 6)

        guest.call("GetDialogItem", [dialog, 1, 0x300, 0x304, 0x308])
        #expect(guest.read(0x300, 2)! == [0, 4])
        #expect(GuestPortCodec.rect(guest.read(0x308, 8)!, 0) == Rect(top: 160, left: 220, bottom: 180, right: 280))
        // A button's handle is its control's.
        #expect(guest.call("GetControlMaximum", [guest.long(0x304)]) == 1)
        guest.call("GetDialogItem", [dialog, 3, 0x300, 0x304, 0x308])
        #expect(guest.read(0x300, 2)! == [0, 0x88])
        #expect(text(guest, dialog, item: 3) == "Name:" && text(guest, dialog, item: 4) == "one")

        // FindDialogItem numbers from 0, with -1 for nowhere.
        #expect(guest.call("FindDialogItem", [dialog, 45 << 16 | 20]) == 3)
        #expect(guest.call("FindDialogItem", [dialog, 190 << 16 | 5]) == 0xFFFF_FFFF)

        guest.call("DisposeDialog", [dialog])
        #expect(guest.runtime.dialogWindows.isEmpty && guest.call("FrontWindow") != dialog)
    }

    @Test func typingReplacesTheSelectedFieldAndTabMovesOn() throws {
        let guest = try Guest(extra: Self.resources())
        let dialog = dialog(guest)
        // The first field starts selected: 'a' replaces it, and the field is the item hit.
        guest.runtime.receive(.key(0, down: true, repeats: false))
        guest.call("ModalDialog", [0, 0x320])
        #expect(guest.read(0x320, 2)! == [0, 4])
        #expect(text(guest, dialog, item: 4) == "a")
        // Another key adds to it, and delete takes one off.
        guest.runtime.receive(.key(1, down: true, repeats: false))
        guest.call("ModalDialog", [0, 0x320])
        #expect(text(guest, dialog, item: 4) == "as")
        guest.runtime.receive(.key(51, down: true, repeats: false))
        guest.call("ModalDialog", [0, 0x320])
        #expect(text(guest, dialog, item: 4) == "a")
        // Tab, then a key: the second field's.
        guest.runtime.receive(.key(48, down: true, repeats: false))
        guest.runtime.receive(.key(2, down: true, repeats: false))
        guest.call("ModalDialog", [0, 0x320])
        #expect(guest.read(0x320, 2)! == [0, 5])
        #expect(text(guest, dialog, item: 5) == "d" && text(guest, dialog, item: 4) == "a")
    }

    @Test func returnEscapeAndAClickAnswerWithTheirButtons() throws {
        let guest = try Guest(extra: Self.resources())
        let dialog = dialog(guest)
        guest.runtime.receive(.key(36, down: true, repeats: false))
        guest.call("ModalDialog", [0, 0x320])
        #expect(guest.read(0x320, 2)! == [0, 1])
        guest.runtime.receive(.key(53, down: true, repeats: false))
        guest.call("ModalDialog", [0, 0x320])
        #expect(guest.read(0x320, 2)! == [0, 2])

        // Pressed and let go on Cancel; then pressed on OK and let go off it, which answers nothing, so
        // the Return after it does.
        let content = try #require(guest.runtime.windows?.content(of: dialog))
        func global(_ v: Int16, _ h: Int16) -> Point { Point(v: content.top + v, h: content.left + h) }
        var polls: [[HostInput]] = [[.mouseButton(global(170, 170), down: false)]]
        guest.runtime.waitForInput = { polls.isEmpty ? nil : polls.removeFirst() }
        guest.runtime.receive(.mouseButton(global(170, 170), down: true))
        guest.call("ModalDialog", [0, 0x320])
        #expect(guest.read(0x320, 2)! == [0, 2])

        polls = [[.mouseMoved(global(100, 100))], [.mouseButton(global(100, 100), down: false)],
                 [.key(36, down: true, repeats: false)]]
        guest.runtime.receive(.mouseButton(global(170, 250), down: true))
        guest.call("ModalDialog", [0, 0x320])
        #expect(guest.read(0x320, 2)! == [0, 1])
        #expect(polls.isEmpty)
        // None of it is left for the program.
        #expect(guest.call("GetNextEvent", [0x003E, 0x380]) == 0)
    }

    @Test func aPopUpRunsOverItsMenusItems() throws {
        let guest = try Guest(extra: Self.resources())
        let dialog = dialog(guest)
        guest.call("GetDialogItem", [dialog, 6, 0x300, 0x304, 0x308])
        let control = guest.long(0x304)
        #expect(guest.read(0x300, 2)! == [0, 7] && control != 0)
        #expect(guest.call("GetControlMinimum", [control]) == 1)
        #expect(guest.call("GetControlMaximum", [control]) == 3)
        #expect(guest.call("GetControlValue", [control]) == 1)
        // The control's data names the menu: its handle, then its ID.
        let data = guest.long(try guest.record(control).dataHandle)
        #expect(guest.long(data) != 0 && guest.long(data) == guest.call("GetMenu", [200]))
        #expect(guest.read(data + 4, 2)! == [0, 200])
        // It is where the item list put it.
        #expect(try guest.record(control).bounds.topLeft == Point(v: 100, h: 10))

        // Pressed on the pop-up and let go on its menu's third item, which drops down from the control.
        let content = try #require(guest.runtime.windows?.content(of: dialog))
        let top = content.top + 100, left = content.left + 40
        var chosen: UInt32 = 0
        for offset in stride(from: Int16(8), to: 80, by: 4) where chosen != 3 {
            guest.call("SetControlValue", [control, 1])
            let there = Point(v: top + offset, h: left)
            var polls: [[HostInput]] = [[.mouseMoved(there)], [.mouseButton(there, down: false)],
                                        [.key(36, down: true, repeats: false)]]
            guest.runtime.waitForInput = { polls.isEmpty ? nil : polls.removeFirst() }
            guest.runtime.receive(.mouseButton(Point(v: top + 10, h: left), down: true))
            guest.call("ModalDialog", [0, 0x320])
            if guest.read(0x320, 2)! == [0, 6] { chosen = guest.call("GetControlValue", [control]) }
            _ = guest.call("GetNextEvent", [0x003E, 0x380])
        }
        #expect(chosen == 3)
    }

    @Test func aHiddenItemIsNotFound() throws {
        let guest = try Guest(extra: Self.resources())
        let dialog = dialog(guest)
        guest.call("HideDialogItem", [dialog, 4])
        #expect(guest.call("FindDialogItem", [dialog, 45 << 16 | 20]) == 0xFFFF_FFFF)
        guest.call("ShowDialogItem", [dialog, 4])
        #expect(guest.call("FindDialogItem", [dialog, 45 << 16 | 20]) == 3)
        // SetDialogItemText is by the item's handle.
        guest.call("GetDialogItem", [dialog, 3, 0x300, 0x304, 0x308])
        _ = guest.write(0x340, [3] + Array("New".utf8))
        guest.call("SetDialogItemText", [guest.long(0x304), 0x340])
        #expect(text(guest, dialog, item: 3) == "New")
    }
}
