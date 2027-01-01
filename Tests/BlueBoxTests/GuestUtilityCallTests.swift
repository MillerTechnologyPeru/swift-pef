import CMORA
import Graphite
import Testing
@testable import BlueBox

extension GuestControlTests.Guest {
    /// A call with floating-point arguments too; the frame is as the call left it.
    func invoke(_ name: String, _ arguments: [UInt32] = [], doubles: [Double] = [],
                library: String = "InterfaceLib") -> (served: Bool, frame: MORAInvocationFrame) {
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { bytes in
            let registers = bytes.bindMemory(to: UInt32.self)
            for (index, value) in arguments.enumerated() { registers[index] = value }
        }
        withUnsafeMutableBytes(of: &frame.fpr) { bytes in
            let registers = bytes.bindMemory(to: Double.self)
            for (index, value) in doubles.enumerated() { registers[index] = value }
        }
        // A result nobody wrote shows.
        frame.returnGPR = 0xDEAD_BEEF
        let served = runtime.dispatch(GuestImport(library: library, symbol: name, symbolClass: .tVector),
                                      frame: &frame, readGuest: read, writeGuest: write)
        return (served, frame)
    }
}

/// Fixed-point arithmetic and the small questions about text and memory.
@Suite struct GuestUtilityCallTests {
    private typealias Guest = GuestControlTests.Guest

    private func fixed(_ value: Double) -> UInt32 { UInt32(bitPattern: Int32(value * 65536)) }

    @Test func integersBecomeFixedAndBack() throws {
        let guest = try Guest()
        #expect(guest.call("Long2Fix", [3]) == 0x0003_0000)
        #expect(guest.call("Long2Fix", [UInt32(bitPattern: -2)]) == 0xFFFE_0000)
        // Halves round up.
        #expect(guest.call("Fix2Long", [fixed(1.5)]) == 2)
        #expect(guest.call("Fix2Long", [fixed(1.25)]) == 1)
        #expect(Int32(bitPattern: guest.call("Fix2Long", [fixed(-1.5)])) == -1)
        #expect(guest.call("FixRound", [fixed(2.5)]) == 3)
        #expect(guest.call("FixRound", [fixed(2.25)]) == 2)
    }

    @Test func fixedNumbersAreMultipliedAndDivided() throws {
        let guest = try Guest()
        #expect(guest.call("FixMul", [fixed(1.5), fixed(2)]) == fixed(3))
        #expect(guest.call("FixMul", [fixed(-0.5), fixed(4)]) == fixed(-2))
        #expect(guest.call("FixDiv", [fixed(3), fixed(2)]) == fixed(1.5))
        #expect(guest.call("FixRatio", [1, 4]) == fixed(0.25))
        #expect(guest.call("FixRatio", [UInt32(bitPattern: -3), 2]) == fixed(-1.5))
    }

    @Test func aDoubleIsPassedAndReturnedInTheFirstFloatingPointRegister() throws {
        let guest = try Guest()
        let toDouble = guest.invoke("Fix2X", [fixed(1.5)])
        #expect(toDouble.served && toDouble.frame.returnFPR == 1.5)
        let toFixed = guest.invoke("X2Fix", doubles: [2.25])
        #expect(toFixed.served && toFixed.frame.returnGPR == fixed(2.25))
        let negative = guest.invoke("X2Fix", doubles: [-0.5])
        #expect(negative.frame.returnGPR == fixed(-0.5))
    }

    @Test func visibleLengthLeavesOutTheSpacesAtTheEnd() throws {
        let guest = try Guest()
        _ = guest.write(0x300, Array("ab c  ".utf8))
        #expect(guest.call("VisibleLength", [0x300, 6]) == 4)
        #expect(guest.call("VisibleLength", [0x300, 2]) == 2)
        _ = guest.write(0x310, Array("   ".utf8))
        #expect(guest.call("VisibleLength", [0x310, 3]) == 0)
        #expect(guest.call("VisibleLength", [0x300, 0]) == 0)
    }

    @Test func textRunsLeftToRightAndIsNotOutlined() throws {
        let guest = try Guest()
        #expect(guest.call("GetSysDirection") == 0)
        #expect(guest.call("IsOutline", [0x0001_0001, 0x0001_0001]) == 0)
    }

    @Test func blockZeroClearsOnlyItsLength() throws {
        let guest = try Guest()
        _ = guest.write(0x300, [1, 2, 3, 4, 5, 6])
        guest.call("BlockZero", [0x301, 4])
        #expect(guest.read(0x300, 6)! == [1, 0, 0, 0, 0, 6])
        guest.call("BlockZero", [0x300, 0])
        #expect(guest.read(0x300, 6)! == [1, 0, 0, 0, 0, 6])
        guest.call("BlockZeroUncached", [0x300, 1])
        #expect(guest.read(0x300, 1)! == [0])
    }

    @Test func temporaryMemoryIsTheHeapsFreeBytes() throws {
        let guest = try Guest()
        _ = guest.write(0x300, [1, 2, 3, 4])
        let free = guest.call("TempFreeMem")
        #expect(free != 0 && free != 0xDEAD_BEEF)
        // The heap doesn't grow.
        #expect(guest.call("TempMaxMem", [0x300]) == free)
        #expect(guest.long(0x300) == 0)
        // A block taken leaves less.
        #expect(guest.call("NewPtr", [1024]) != 0)
        #expect(guest.call("TempFreeMem") < free)
    }
}
