import Graphite
import Testing
@testable import BlueBox

/// Balloon help, the international resources, a device's search procedures and components: none of them
/// is here, and the calls say so.
@Suite struct GuestMiscCallTests {
    private typealias Guest = GuestControlTests.Guest

    @Test func balloonHelpIsOffAndNoBalloonIsUp() throws {
        let guest = try Guest()
        #expect(guest.call("HMGetBalloons") == 0)
        #expect(guest.call("HMIsBalloon") == 0)
        _ = guest.write(0x300, [1, 2, 3, 4])
        #expect(guest.call("HMGetBalloonWindow", [0x300]) == 0)
        #expect(guest.long(0x300) == 0)
        // hmNoBalloonUp and hmHelpDisabled.
        #expect(Int32(bitPattern: guest.call("HMRemoveBalloon")) == -862)
        #expect(Int32(bitPattern: guest.call("HMShowBalloon", [0x300, 0, 0, 0, 0, 0, 0])) == -850)
    }

    @Test func thereAreNoInternationalResources() throws {
        let guest = try Guest()
        #expect(guest.call("GetIntlResource", [0]) == 0)
        for address in [0x300, 0x310, 0x320] as [UInt32] { _ = guest.write(address, [9, 9, 9, 9]) }
        // NIL and zeros for a table that can't be found.
        guest.call("GetIntlResourceTable", [0, 1, 0x300, 0x310, 0x320])
        #expect(guest.long(0x300) == 0 && guest.long(0x310) == 0 && guest.long(0x320) == 0)
    }

    @Test func searchAndComplementProceduresAreTaken() throws {
        let guest = try Guest()
        for name in ["AddSearch", "DelSearch", "AddComp", "DelComp"] {
            #expect(guest.serves(name, [0x5000]).served, "\(name)")
        }
        // They are never called.
        #expect(guest.runtime.takeAppleEventCallback() == nil)
        #expect(guest.serves("PicComment", [100, 0, 0]).served)
    }

    @Test func thereIsNoComponentToOpen() throws {
        let guest = try Guest()
        #expect(guest.invoke("OpenDefaultComponent", [0x696D6463, 0x67696620]).frame.returnGPR == 0)
    }

    @Test func withoutHostFontsNoFaceIsLookedUp() {
        var runtime = ToolboxRuntime()
        #expect(runtime.hostFonts == nil)
        let fonts = runtime.initializeFonts()
        #expect(fonts.lookUp == nil)
        // The registry is made once.
        #expect(runtime.initializeFonts() === fonts)
    }
}
