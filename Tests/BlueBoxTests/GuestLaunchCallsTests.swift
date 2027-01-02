import CMORA
import Graphite
import Testing
@testable import BlueBox

/// Calls BBEdit Lite makes while it launches: the weakly imported libraries BlueBox offers, the desk scrap,
/// the volume queue, the main device, and an Apple event a program sends itself.
@Suite struct GuestLaunchCallsTests {
    private final class Guest {
        var memory: [UInt32: UInt8] = [:]
        var runtime = ToolboxRuntime()

        func read(_ address: UInt32, _ count: Int) -> [UInt8]? {
            (0 ..< count).map { memory[address &+ UInt32($0)] ?? 0 }
        }
        func write(_ address: UInt32, _ bytes: [UInt8]) -> Bool {
            for (index, byte) in bytes.enumerated() { memory[address &+ UInt32(index)] = byte }
            return true
        }
        @discardableResult
        func call(_ name: String, _ arguments: [UInt32] = [], library: String = "InterfaceLib") -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: library, symbol: name, symbolClass: .tVector),
                                     frame: &frame, readGuest: read, writeGuest: write), "\(name)")
            return frame.returnGPR
        }
        func long(_ address: UInt32) -> UInt32 { GuestPortCodec.long(read(address, 4)!, 0) }
        func word(_ address: UInt32) -> UInt16 { GuestPortCodec.word(read(address, 2)!, 0) }
    }

    @Test func offersTheWeakLibrariesEveryMacOS9Has() {
        #expect(GuestImport.providesWeakLibrary("ObjectSupportLib"))
        #expect(GuestImport.providesWeakLibrary("ThreadsLib"))
        // Gestalt says QuickTime is installed, so its library is there for a program that asks.
        #expect(GuestImport.providesWeakLibrary("QuickTimeLib"))
        // Some programs import every library weakly, the ones no Mac OS is without included.
        // Gestalt says the Appearance Manager is there too, and the Window Manager of Mac OS 8.5 comes with it.
        for library in ["InterfaceLib", "MathLib", "DragLib", "DrawSprocketLib", "InputSprocketLib", "AppearanceLib",
                        "WindowsLib"] {
            #expect(GuestImport.providesWeakLibrary(library), "\(library)")
        }
        // The ones BlueBox has no handlers for stay absent, so a program takes its path without them.
        for library in ["NavigationLib", "OTClientLib", "URLAccessLib"] {
            #expect(!GuestImport.providesWeakLibrary(library), "\(library)")
        }
        let guest = Guest()
        #expect(guest.call("AEObjectInit", library: "ObjectSupportLib") == 0)
        #expect(guest.call("YieldToAnyThread", library: "ThreadsLib") == 0)
        #expect(guest.call("GetCurrentThread", [0x300], library: "ThreadsLib") == 0)
        #expect(guest.long(0x300) == 2)
    }

    @Test func theDeskScrapKeepsWhatIsPutInIt() {
        let guest = Guest()
        _ = guest.write(0x300, Array("hello".utf8))
        let text = FourCharCode("TEXT").rawValue
        #expect(guest.call("ZeroScrap") == 0)
        #expect(guest.call("PutScrap", [5, text, 0x300]) == 0)
        #expect(guest.call("GetScrap", [0, text, 0x400]) == 5)
        #expect(guest.long(0x400) == 8)
        let record = guest.call("InfoScrap")
        // The entry is its type, length and data padded to an even length.
        #expect(guest.long(record) == 14 && guest.word(record + 8) == 1)
        #expect(Int32(bitPattern: guest.call("GetScrap", [0, FourCharCode("PICT").rawValue, 0])) == -102)
    }

    @Test func theVolumeQueueNamesTheMountedVolume() {
        let guest = Guest()
        let header = guest.call("GetVCBQHdr")
        let block = guest.long(header + 2)
        #expect(block != 0 && guest.word(block + 8) == 0x4244 && Int16(bitPattern: guest.word(block + 78)) < 0)
    }

    @Test func setGDeviceMakesADeviceCurrent() {
        let guest = Guest()
        let device = guest.call("GetMainDevice")
        guest.call("SetGDevice", [0x7000])
        #expect(guest.call("GetGDevice") == 0x7000)
        // No device is the main one.
        guest.call("SetGDevice", [0])
        #expect(guest.call("GetGDevice") == device)
    }

    @Test func theMainDeviceIsTheOnlyOne() {
        let guest = Guest()
        let device = guest.call("GetMainDevice")
        #expect(device != 0 && guest.call("GetDeviceList") == device)
        #expect(guest.call("GetNextDevice", [device]) == 0)
        #expect(guest.call("TestDeviceAttribute", [device, 11]) == 1)
        // gdDevType: a color device.
        #expect(guest.call("TestDeviceAttribute", [device, 0]) == 1)
    }

    @Test func anEventSentToTheProgramItselfRunsItsHandler() {
        let guest = Guest()
        let psn: UInt32 = 0x300, address: UInt32 = 0x310, event: UInt32 = 0x320, reply: UInt32 = 0x330
        let count: UInt32 = 0x340
        let eventClass = FourCharCode("core").rawValue, eventID = FourCharCode("crel").rawValue
        _ = guest.write(psn, [0, 0, 0, 0, 0, 0, 0, 2])
        #expect(guest.call("AECreateDesc", [FourCharCode("psn ").rawValue, psn, 8, address]) == 0)
        #expect(guest.call("AECreateAppleEvent", [eventClass, eventID, address, 0xFFFF_FFFF, 0, event]) == 0)
        #expect(guest.call("AECountItems", [event, count]) == 0 && guest.long(count) == 0)
        #expect(guest.call("AEInstallEventHandler", [eventClass, eventID, 0x5000, 7, 0]) == 0)
        // kAEWaitReply.
        #expect(guest.call("AESend", [event, reply, 3, 0, 0, 0, 0]) == 0)
        let callback = guest.runtime.takeAppleEventCallback()
        #expect(callback?.vector == 0x5000 && callback?.arguments.last == 7)
        guest.runtime.completeAppleEventCallback(read: guest.read, write: guest.write)
        // The sender owns the reply.
        #expect(guest.long(reply) == FourCharCode("aevt").rawValue)
        #expect(guest.call("AEDisposeDesc", [reply]) == 0)
    }
}
