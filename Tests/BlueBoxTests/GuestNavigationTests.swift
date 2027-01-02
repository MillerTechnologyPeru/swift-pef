import CMORA
import Graphite
import Testing
@testable import BlueBox

/// Navigation Services: the dialogs Standard File's calls show, and a reply whose selection is a list.
@Suite struct GuestNavigationTests {
    private typealias Guest = GuestControlTests.Guest

    private func ready() throws -> Guest {
        let guest = try Guest()
        _ = guest.window()
        guest.call("InitMenus")
        guest.call("InitDialogs")
        return guest
    }

    private func nav(_ guest: Guest, _ name: String, _ arguments: [UInt32] = []) -> UInt32 {
        let outcome = guest.serves(name, arguments, library: "NavigationLib")
        #expect(outcome.served, "\(name)")
        return outcome.result
    }

    @Test func theLibraryIsThereForAProgramThatAsks() throws {
        let guest = try Guest()
        #expect(GuestImport.providesWeakLibrary("NavigationLib"))
        #expect(nav(guest, "NavServicesCanRun") & 0xFF == 1)
        #expect(nav(guest, "NavLibraryVersion") >= 0x0110_0000)
        // A program looks at the Code Fragment Manager and the Appearance Manager's version first.
        #expect(guest.call("Gestalt", [0x6366_7267, 0x300]) == 0)
        #expect(guest.long(0x300) & 1 == 1)
        #expect(guest.call("Gestalt", [0x6170_7672, 0x300]) == 0)
        #expect(guest.long(0x300) >= 0x0101)
    }

    @Test func theDefaultOptionsAreFilledIn() throws {
        let guest = try Guest()
        let options = guest.call("NewPtr", [2048])
        _ = guest.write(options, [UInt8](repeating: 0xAA, count: 2048))
        #expect(nav(guest, "NavGetDefaultDialogOptions", [options]) == 0)
        // Version 0, the default flags, a place of -1, -1, and no strings.
        #expect(guest.read(options, 10)! == [0, 0, 0, 0, 0, 0xE4, 0xFF, 0xFF, 0xFF, 0xFF])
        #expect(guest.read(options + 10, 2038)!.allSatisfy { $0 == 0 })
    }

    @Test func aSavedFileIsTheOneItemOfTheSelection() throws {
        let guest = try ready()
        let options = guest.call("NewPtr", [2048]), reply = guest.call("NewPtr", [256])
        #expect(nav(guest, "NavGetDefaultDialogOptions", [options]) == 0)
        _ = guest.write(options + 1034, [5] + Array("Graph".utf8))
        // Return takes the name the program gave.
        guest.runtime.receive(.key(36, down: true, repeats: false))
        #expect(nav(guest, "NavPutFile", [0, reply, options, 0, 0x5445_5854, 0x7474_7874, 0]) == 0)
        // validRecord, and not replacing.
        #expect(guest.read(reply + 2, 2)! == [1, 0])
        #expect(guest.call("AECountItems", [reply + 6, 0x300]) == 0)
        #expect(guest.long(0x300) == 1)
        // AEGetNthPtr(list, 1, typeFSS, keyword, type, data, 70, size): the name is at 6.
        #expect(guest.call("AEGetNthPtr", [reply + 6, 1, 0x6673_7320, 0x310, 0x314, 0x400, 70, 0x318]) == 0)
        #expect(guest.long(0x318) == 70)
        #expect(guest.read(0x406, 6)! == [5] + Array("Graph".utf8))
        #expect(nav(guest, "NavCompleteSave", [reply, 0]) == 0)
        #expect(nav(guest, "NavDisposeReply", [reply]) == 0)
        #expect(guest.read(reply + 2, 1)! == [0] && guest.long(reply + 10) == 0)
        #expect(guest.runtime.dialogWindows.isEmpty)
    }

    @Test func escapeCancelsWithNoSelection() throws {
        let guest = try ready()
        let reply = guest.call("NewPtr", [256])
        _ = guest.write(reply, [UInt8](repeating: 0xAA, count: 256))
        guest.runtime.receive(.key(53, down: true, repeats: false))
        #expect(Int32(bitPattern: nav(guest, "NavGetFile", [0, reply, 0, 0, 0, 0, 0, 0])) == -128)
        #expect(guest.read(reply + 2, 1)! == [0] && guest.long(reply + 10) == 0)
        // Disposing of a reply with no selection is no error.
        #expect(nav(guest, "NavDisposeReply", [reply]) == 0)
    }

    @Test func savingChangesIsAskedWithThreeAnswers() throws {
        let guest = try ready()
        let options = guest.call("NewPtr", [2048])
        #expect(nav(guest, "NavGetDefaultDialogOptions", [options]) == 0)
        // Return is Save, 1; Escape is Cancel, 2.
        guest.runtime.receive(.key(36, down: true, repeats: false))
        #expect(nav(guest, "NavAskSaveChanges", [options, 1, 0x300, 0, 0]) == 0)
        #expect(guest.long(0x300) == 1)
        guest.runtime.receive(.key(53, down: true, repeats: false))
        #expect(nav(guest, "NavAskSaveChanges", [options, 2, 0x300, 0, 0]) == 0)
        #expect(guest.long(0x300) == 2)
        // With no input the call isn't answered.
        #expect(!guest.serves("NavAskSaveChanges", [options, 1, 0x300, 0, 0], library: "NavigationLib").served)
    }
}
