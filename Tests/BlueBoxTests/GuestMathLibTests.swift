import CMORA
import Testing
@testable import BlueBox

@Suite struct GuestMathLibTests {
    /// A heap whose memory is a dictionary of bytes.
    final class Guest {
        var memory: [UInt32: UInt8] = [:]
        var heap = GuestHeap()
        var frame = MORAInvocationFrame()

        init() {
            heap.memory.reader = { [unowned self] address, count in
                (0 ..< count).map { memory[address &+ UInt32($0)] ?? 0 }
            }
            heap.memory.writer = { [unowned self] address, bytes in
                for (index, byte) in bytes.enumerated() { memory[address &+ UInt32(index)] = byte }
                return true
            }
        }

        func read(_ address: UInt32, _ count: Int) -> [UInt8] {
            (0 ..< count).map { memory[address &+ UInt32($0)] ?? 0 }
        }
        func write(_ address: UInt32, _ bytes: [UInt8]) {
            for (index, byte) in bytes.enumerated() { memory[address &+ UInt32(index)] = byte }
        }
        /// Calls a function with general and floating-point arguments; false if it isn't served.
        @discardableResult
        func call(_ name: String, _ arguments: [UInt32] = [], _ x: Double = 0, _ y: Double = 0) -> Bool {
            frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            frame.fpr.0 = x
            frame.fpr.1 = y
            return GuestMathLib.dispatch(name, frame: &frame, heap: &heap)
        }
    }

    @Test func functionsTakeAndReturnFloatingPointRegisters() {
        let guest = Guest()
        #expect(guest.call("atan2", [], 1, -1))
        #expect(guest.frame.returnFPR == 3 * Double.pi / 4)
        #expect(guest.call("sqrt", [], 16))
        #expect(guest.frame.returnFPR == 4)
        #expect(!guest.call("erf", [], 1))
    }

    @Test func frexpAndModfWriteTheirSecondResult() {
        let guest = Guest()
        // A pointer after one double is the third general argument.
        #expect(guest.call("frexp", [0, 0, 0x300], 8))
        #expect(guest.frame.returnFPR == 0.5)
        #expect(guest.read(0x300, 4) == [0, 0, 0, 4])
        #expect(guest.call("frexp", [0, 0, 0x300], -0.375))
        #expect(guest.frame.returnFPR == -0.75)
        #expect(guest.read(0x300, 4) == [0xFF, 0xFF, 0xFF, 0xFF])
        // The integer part is a double.
        #expect(guest.call("modf", [0, 0, 0x310], -3.25))
        #expect(guest.frame.returnFPR == -0.25)
        #expect(guest.read(0x310, 8) == [0xC0, 0x08, 0, 0, 0, 0, 0, 0])
    }

    /// num2dec with a decform at 0x300 and the record at 0x310; returns the record read back by dec2num.
    private func roundTrip(_ guest: Guest, _ x: Double, fixed: Bool, digits: Int16) -> Double {
        guest.write(0x300, [fixed ? 1 : 0, 0] + GuestPortCodec.bytes(UInt16(bitPattern: digits)))
        #expect(guest.call("num2dec", [0x300, 0, 0, 0x310], x))
        #expect(guest.call("dec2num", [0x310]))
        return guest.frame.returnFPR
    }

    @Test func aNumberBecomesADecimalRecordAndBack() {
        let guest = Guest()
        // Three significant digits: 125 times ten to the -1.
        #expect(roundTrip(guest, 12.5, fixed: false, digits: 3) == 12.5)
        // The sign, a byte unused, the exponent, then the digits as a string.
        #expect(guest.read(0x310, 8) == [0, 0, 0xFF, 0xFF, 3] + Array("125".utf8))
        #expect(guest.read(0x310, GuestMathLib.decimalByteCount).dropFirst(8).allSatisfy { $0 == 0 })
        // Fixed style: two digits after the decimal point.
        #expect(roundTrip(guest, -0.5, fixed: true, digits: 2) == -0.5)
        #expect(guest.read(0x310, 7) == [1, 0, 0xFF, 0xFE, 2] + Array("50".utf8))
        #expect(roundTrip(guest, 1234, fixed: false, digits: 2) == 1200)
        #expect(guest.read(0x310, 7) == [0, 0, 0, 2, 2] + Array("12".utf8))
    }

    @Test func zeroInfinityAndNaNHaveTheirOwnDigits() {
        let guest = Guest()
        #expect(roundTrip(guest, 0, fixed: false, digits: 5) == 0)
        #expect(guest.read(0x310, 6) == [0, 0, 0, 0, 1, UInt8(ascii: "0")])
        #expect(roundTrip(guest, -.infinity, fixed: false, digits: 5) == -.infinity)
        #expect(guest.read(0x310, 6) == [1, 0, 0, 0, 1, UInt8(ascii: "I")])
        #expect(roundTrip(guest, .nan, fixed: false, digits: 5).isNaN)
        #expect(guest.read(0x310, 6)[4...] == [1, UInt8(ascii: "N")])
    }

    @Test func aDoubleBecomesAnExtendedAndBack() {
        let guest = Guest()
        func extended(_ x: Double) -> [UInt8] {
            guest.write(0x300, (0 ..< 8).map { UInt8(truncatingIfNeeded: x.bitPattern >> UInt64(56 - 8 * $0)) })
            #expect(guest.call("dtox80", [0x300, 0x310]))
            return guest.read(0x310, 10)
        }
        func back() -> Double {
            #expect(guest.call("x80tod", [0x310]))
            return guest.frame.returnFPR
        }
        // The sign and exponent, then the significand with its leading one.
        #expect(extended(1) == [0x3F, 0xFF, 0x80, 0, 0, 0, 0, 0, 0, 0])
        #expect(back() == 1)
        #expect(extended(-2.5) == [0xC0, 0x00, 0xA0, 0, 0, 0, 0, 0, 0, 0])
        #expect(back() == -2.5)
        #expect(extended(0) == [UInt8](repeating: 0, count: 10))
        #expect(back() == 0)
        for value in [0.1, -1e300, Double.leastNonzeroMagnitude, .infinity] {
            _ = extended(value)
            #expect(back() == value)
        }
        _ = extended(.nan)
        #expect(back().isNaN)
    }
}
