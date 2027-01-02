import CMORA
import Foundation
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

/// The file dialogs themselves: what the list takes, and where the location pop-up leads.
@Suite struct GuestNavigationDialogTests {
    private typealias Guest = GuestControlTests.Guest

    /// A program with files on the writable volume, which the list has as Alpha, Beta, Delta, Desktop Folder,
    /// Gamma, and the volume's other folders.
    private func ready(_ names: [String] = ["Alpha", "Beta", "Gamma", "Delta"]) throws -> Guest {
        let guest = try Guest()
        _ = guest.window()
        guest.call("InitMenus")
        guest.call("InitDialogs")
        let root = guest.runtime.fileManager.sandbox.root
        for name in names { try Data(name.utf8).write(to: URL(fileURLWithPath: root + "/" + name)) }
        return guest
    }

    /// A point of NavGetFile's dialog, on the screen.
    private func at(_ v: Int16, _ h: Int16) -> Point {
        let layout = NavDialogLayout(title: "", bounds: Rect(top: 0, left: 0, bottom: 240, right: 420), items: [])
        let content = GuestDialogWindow.placed(layout.bounds, position: 0x300A, parent: nil)
        return Point(v: content.top + v, h: content.left + h)
    }

    private func row(_ index: Int16) -> Point { at(38 + 1 + 16 * (index + 1) + 8, 60) }
    private func click(_ point: Point) -> [HostInput] { [.mouseButton(point, down: true), .mouseButton(point, down: false)] }
    private let enter: [HostInput] = [.key(36, down: true, repeats: false)]

    /// NavGetFile with this input, a batch each time it waits: its result, and the names chosen.
    private func choose(_ guest: Guest, flags: UInt32 = 0xE4, _ input: [[HostInput]]) -> (error: Int32, names: [String]) {
        let options = guest.call("NewPtr", [2048]), reply = guest.call("NewPtr", [256])
        #expect(guest.serves("NavGetDefaultDialogOptions", [options], library: "NavigationLib").served)
        _ = guest.write(options + 2, GuestPortCodec.bytes(flags))
        var polls = input
        guest.runtime.waitForInput = { polls.isEmpty ? nil : polls.removeFirst() }
        let outcome = guest.serves("NavGetFile", [0, reply, options, 0, 0, 0, 0, 0], library: "NavigationLib")
        #expect(outcome.served)
        guard outcome.served, outcome.result == 0 else { return (Int32(bitPattern: outcome.result), []) }
        guest.call("AECountItems", [reply + 6, 0x300])
        let names = (1 ... max(1, guest.long(0x300))).map { index in
            guest.call("AEGetNthPtr", [reply + 6, index, 0x6673_7320, 0x310, 0x314, 0x400, 70, 0x318])
            return MacRoman.decode(guest.read(0x407, Int(guest.read(0x406, 1)![0]))!)
        }
        return (0, names)
    }

    @Test func aRowIsChosenAndOpened() throws {
        let guest = try ready()
        #expect(choose(guest, [click(row(1)), enter]).names == ["Beta"])
        // Two clicks on a row do both.
        #expect(choose(guest, [click(row(2)) + click(row(2))]).names == ["Delta"])
        #expect(guest.runtime.dialogWindows.isEmpty)
    }

    @Test func commandAddsAFileWhereTheProgramTakesMoreThanOne() throws {
        let guest = try ready()
        let command: [HostInput] = [.key(0x37, down: true, repeats: false)], up: [HostInput] = [.key(0x37, down: false, repeats: false)]
        let input = [click(row(0)), command, click(row(4)), up, enter]
        #expect(choose(guest, input).names == ["Alpha", "Gamma"])
        // Without kNavAllowMultipleFiles the later one stands.
        #expect(choose(guest, flags: 0x64, input).names == ["Gamma"])
    }

    @Test func aLetterAndTheArrowsMoveTheChoice() throws {
        let guest = try ready()
        // G, then up past the folder to Delta.
        let keys: [UInt8] = [5, 126, 126, 36]
        #expect(choose(guest, keys.map { [.key($0, down: true, repeats: false)] }).names == ["Delta"])
    }

    @Test func theListScrolls() throws {
        let guest = try ready((1 ... 20).map { "File \($0 < 10 ? "0" : "")\($0)" })
        // The page below, with Desktop Folder before the files: nine rows show, so eight go by.
        #expect(choose(guest, [click(at(150, 400)), click(row(0)), enter]).names == ["File 08"])
    }

    @Test func theLocationLeadsToTheDesktopAndNoFurther() throws {
        let guest = try ready()
        let browser = guest.runtime.fileManager.browser
        #expect(browser.pathMenu.map(\.name) == ["Scratch", "Desktop"])
        var above = browser
        try above.goToParent()
        #expect(above.location == .desktop && above.entries.map(\.name) == ["Scratch"])
        #expect(!above.canGoToParent)
    }
}
