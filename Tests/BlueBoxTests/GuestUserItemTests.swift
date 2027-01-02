import CMORA
import Foundation
import Graphite
import Testing
@testable import BlueBox

/// A dialog's user items: the program's procedures draw them, before ModalDialog goes on.
@Suite struct GuestUserItemTests {
    private typealias Guest = GuestControlTests.Guest

    /// 'DLOG' 128 over 'DITL' 128: an OK button and two user items.
    private static func resources() -> [(resource: Resource, bytes: [UInt8])] {
        var dialog = BigEndianWriter()
        dialog.write(Rect(top: 60, left: 40, bottom: 160, right: 240))
        dialog.write(Int16(1))
        dialog.write(UInt16(0x0100))
        dialog.write(UInt16(0))
        dialog.write(UInt32(0))
        dialog.write(Int16(128))
        dialog.write(UInt8(0))
        var list = BigEndianWriter()
        list.write(UInt16(2))
        func item(_ rect: Rect, _ type: UInt8, _ data: [UInt8]) {
            list.write(UInt32(0))
            list.write(rect)
            list.write(type)
            list.write(UInt8(data.count))
            list.write(bytes: data)
            list.align(to: 2)
        }
        item(Rect(top: 70, left: 120, bottom: 90, right: 180), 4, Array("OK".utf8))
        item(Rect(top: 10, left: 10, bottom: 30, right: 100), 0x80, [])
        item(Rect(top: 40, left: 10, bottom: 60, right: 100), 0x80, [])
        return [(resource: Resource(type: "DLOG", id: 128), bytes: dialog.bytes),
                (resource: Resource(type: "DITL", id: 128), bytes: list.bytes)]
    }

    private func dialog(_ guest: Guest, procedures: [UInt32: UInt32]) -> UInt32 {
        _ = guest.window()
        guest.call("InitDialogs")
        let dialog = guest.call("GetNewDialog", [128, 0, 0xFFFF_FFFF])
        for (item, procedure) in procedures {
            guest.call("GetDialogItem", [dialog, item, 0x300, 0x304, 0x308])
            guest.call("SetDialogItem", [dialog, item, 0x80, procedure, 0x308])
        }
        return dialog
    }

    @Test func modalDialogDrawsTheUserItemsThenAnswers() throws {
        let guest = try Guest(extra: Self.resources())
        let dialog = dialog(guest, procedures: [2: 0x5000, 3: 0x5010])
        guest.runtime.receive(.key(36, down: true, repeats: false))
        _ = guest.write(0x320, [0, 0])
        guest.call("ModalDialog", [0, 0x320])
        // Nothing is answered until both procedures have run, each with the dialog and its item.
        #expect(guest.read(0x320, 2)! == [0, 0])
        let taken = guest.runtime.takeAppleEventCallback()
        let first = try #require(taken)
        #expect(first.vector == 0x5000 && first.arguments == [dialog, 2])
        guest.runtime.completeAppleEventCallback(read: guest.read, write: guest.write)
        let next = guest.runtime.takeAppleEventCallback()
        let second = try #require(next)
        #expect(second.vector == 0x5010 && second.arguments == [dialog, 3])
        #expect(guest.read(0x320, 2)! == [0, 0])
        guest.runtime.completeAppleEventCallback(read: guest.read, write: guest.write)
        #expect(guest.runtime.takeAppleEventCallback() == nil)
        #expect(guest.read(0x320, 2)! == [0, 1])

        // The dialog hasn't changed, so the next ModalDialog draws nothing again.
        guest.runtime.receive(.key(36, down: true, repeats: false))
        _ = guest.write(0x320, [0, 0])
        guest.call("ModalDialog", [0, 0x320])
        #expect(guest.runtime.takeAppleEventCallback() == nil)
        #expect(guest.read(0x320, 2)! == [0, 1])
    }

    @Test func drawDialogDrawsThem() throws {
        let guest = try Guest(extra: Self.resources())
        let dialog = dialog(guest, procedures: [3: 0x5010])
        guest.call("DrawDialog", [dialog])
        let taken = guest.runtime.takeAppleEventCallback()
        let call = try #require(taken)
        #expect(call.vector == 0x5010 && call.arguments == [dialog, 3])
        guest.runtime.completeAppleEventCallback(read: guest.read, write: guest.write)
        #expect(guest.runtime.takeAppleEventCallback() == nil)
    }

    @Test func anItemWithNoProcedureIsLeftBlank() throws {
        let guest = try Guest(extra: Self.resources())
        _ = dialog(guest, procedures: [:])
        guest.runtime.receive(.key(36, down: true, repeats: false))
        guest.call("ModalDialog", [0, 0x320])
        #expect(guest.runtime.takeAppleEventCallback() == nil)
        #expect(guest.read(0x320, 2)! == [0, 1])
    }

    @Test func theFilterSeesEachEventFirst() throws {
        let guest = try Guest(extra: Self.resources())
        let dialog = dialog(guest, procedures: [:])
        // An event the filter leaves alone is the dialog's: Return is the first item.
        guest.runtime.receive(.key(36, down: true, repeats: false))
        _ = guest.write(0x320, [0, 0])
        guest.call("ModalDialog", [0x7000, 0x320])
        let taken = guest.runtime.takeAppleEventCallback()
        let call = try #require(taken)
        #expect(call.vector == 0x7000 && call.arguments.count == 3)
        #expect(call.arguments[0] == dialog && call.arguments[2] == 0x320)
        // The event record: a key down.
        #expect(guest.read(call.arguments[1], 2)! == [0, 3])
        #expect(guest.read(0x320, 2)! == [0, 0])
        guest.runtime.completeAppleEventCallback(result: 0, read: guest.read, write: guest.write)
        #expect(guest.read(0x320, 2)! == [0, 1])

        // One it sees to is over, with the item it named.
        guest.runtime.receive(.key(36, down: true, repeats: false))
        guest.call("ModalDialog", [0x7000, 0x320])
        _ = guest.runtime.takeAppleEventCallback()
        _ = guest.write(0x320, [0, 7])
        guest.runtime.completeAppleEventCallback(result: 1, read: guest.read, write: guest.write)
        #expect(guest.read(0x320, 2)! == [0, 7])
        #expect(guest.runtime.takeAppleEventCallback() == nil)
    }
}
