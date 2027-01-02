import CMORA
import Graphite
import Testing
@testable import BlueBox

/// The Standard File dialogs: a window worked by keys and clicks, and the reply it leaves.
@Suite struct GuestStandardFileTests {
    private typealias Guest = GuestControlTests.Guest

    /// A reply's name: sfFile is at 6, a volume, a folder and a Pascal string.
    private func name(_ guest: Guest, _ reply: UInt32) -> String {
        let length = Int(guest.read(reply + 12, 1)![0])
        return String(decoding: guest.read(reply + 13, length)!, as: UTF8.self)
    }

    private func ready() throws -> Guest {
        let guest = try Guest()
        _ = guest.window()
        guest.call("InitMenus")
        guest.call("InitDialogs")
        return guest
    }

    @Test func aFileIsSavedUnderTheNameTyped() throws {
        let guest = try ready()
        _ = guest.write(0x300, [5] + Array("Save:".utf8))
        _ = guest.write(0x320, [8] + Array("Untitled".utf8))
        // The name starts selected, so typing replaces it: "ad", then Return.
        for key: UInt8 in [0, 2, 36] { guest.runtime.receive(.key(key, down: true, repeats: false)) }
        guest.call("StandardPutFile", [0x300, 0x320, 0x400])
        #expect(guest.read(0x400, 2)! == [1, 0])
        #expect(name(guest, 0x400) == "ad")
        // The volume is the one a program can write.
        #expect(Int16(bitPattern: GuestPortCodec.word(guest.read(0x406, 2)!, 0)) == GuestFileManager.scratchVolume)
        // The dialog is gone, and its keys with it.
        #expect(guest.runtime.dialogWindows.isEmpty)
        #expect(guest.call("GetNextEvent", [0x003E, 0x380]) == 0)
    }

    @Test func returnAloneKeepsTheDefaultName() throws {
        let guest = try ready()
        _ = guest.write(0x320, [8] + Array("Untitled".utf8))
        guest.runtime.receive(.key(36, down: true, repeats: false))
        guest.call("StandardPutFile", [0, 0x320, 0x400])
        #expect(guest.read(0x400, 1)! == [1] && name(guest, 0x400) == "Untitled")
    }

    @Test func escapeCancels() throws {
        let guest = try ready()
        _ = guest.write(0x320, [8] + Array("Untitled".utf8))
        _ = guest.write(0x400, [1])
        guest.runtime.receive(.key(53, down: true, repeats: false))
        guest.call("StandardPutFile", [0, 0x320, 0x400])
        #expect(guest.read(0x400, 1)! == [0])

        // Every type of file; nothing chosen.
        _ = guest.write(0x400, [1])
        guest.runtime.receive(.key(53, down: true, repeats: false))
        guest.call("StandardGetFile", [0, 0xFFFF_FFFF, 0, 0x400])
        #expect(guest.read(0x400, 1)! == [0])
        #expect(guest.runtime.dialogWindows.isEmpty)
    }

    @Test func withNoInputTheCallIsNotAnswered() throws {
        let guest = try ready()
        _ = guest.write(0x320, [1, 0x61])
        #expect(!guest.serves("StandardPutFile", [0, 0x320, 0x400]).served)
    }
}
