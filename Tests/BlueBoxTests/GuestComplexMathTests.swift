import CMORA
import Foundation
import Testing
@testable import BlueBox

/// MathLib's complex functions, and how their structures are passed.
@Suite struct GuestComplexMathTests {
    private typealias Guest = GuestControlTests.Guest
    private typealias Complex = GuestMathLib.Complex

    private func close(_ a: Complex?, _ re: Double, _ im: Double, tolerance: Double = 1e-12) -> Bool {
        guard let a else { return false }
        return abs(a.re - re) <= tolerance && abs(a.im - im) <= tolerance
    }

    @Test func arithmeticAndPowers() {
        let z = Complex(re: 1, im: 2), w = Complex(re: 3, im: 4)
        #expect(GuestMathLib.complex("cmul", z, w) == Complex(re: -5, im: 10))
        #expect(close(GuestMathLib.complex("cdiv", z, w), 0.44, 0.08))
        #expect(close(GuestMathLib.complex("cxpwry", z, w), 0.129009594074467, 0.0339240929051702))
        #expect(GuestMathLib.complex("cxpwry", Complex(re: 0, im: 0), w) == Complex(re: 0, im: 0))
        #expect(GuestMathLib.complex("cxpwry", z, Complex(re: 0, im: 0)) == Complex(re: 1, im: 0))
        #expect(close(GuestMathLib.complex("csqrt", Complex(re: -4, im: 0), .one), 0, 2))
        #expect(close(GuestMathLib.complex("csqrt", Complex(re: 3, im: -4), .one), 2, -1))
        #expect(close(GuestMathLib.complex("cexp", Complex(re: 0, im: 2), .one), cos(2), sin(2)))
        #expect(close(GuestMathLib.complex("cLog", Complex(re: -1, im: 0), .one), 0, Double.pi))
        #expect(GuestMathLib.complex("cfrob", z, w) == nil)
    }

    @Test func circularAndHyperbolicFunctionsUndoTheirInverses() {
        let z = Complex(re: 1, im: 1)
        #expect(close(GuestMathLib.complex("csin", z, .one), 1.2984575814159773, 0.6349639147847361))
        #expect(close(GuestMathLib.complex("ccos", z, .one), 0.8337300251311491, -0.9888977057628651))
        #expect(close(GuestMathLib.complex("ctan", z, .one), 0.2717525853195117, 1.0839233273386946))
        let small = Complex(re: 0.3, im: -0.4)
        for (function, inverse) in [("csin", "casin"), ("ccos", "cacos"), ("ctan", "catan"),
                                    ("csinh", "casinh"), ("ccosh", "cacosh"), ("ctanh", "catanh")] {
            let there = GuestMathLib.complex(inverse, small, .one)!
            #expect(close(GuestMathLib.complex(function, there, .one), small.re, small.im, tolerance: 1e-9), "\(inverse)")
        }
    }

    private func words(_ value: Double) -> [UInt32] {
        [UInt32(truncatingIfNeeded: value.bitPattern >> 32), UInt32(truncatingIfNeeded: value.bitPattern)]
    }
    private func double(_ guest: Guest, _ address: UInt32) -> Double {
        Double(bitPattern: UInt64(guest.long(address)) << 32 | UInt64(guest.long(address + 4)))
    }

    @Test func aResultGoesThroughThePointerBeforeTheArguments() throws {
        let guest = try Guest()
        // csin(1 + i): the pointer in r3, then the number's four words.
        let outcome = guest.serves("csin", [0x400] + words(1) + words(1), library: "MathLib")
        #expect(outcome.served && outcome.result == 0x400)
        #expect(abs(double(guest, 0x400) - 1.2984575814159773) < 1e-12)
        #expect(abs(double(guest, 0x408) - 0.6349639147847361) < 1e-12)
    }

    @Test func theWordsPastTheRegistersAreInTheParameterArea() throws {
        let guest = try Guest()
        // cmul(1 + 2i, 3 + 4i): the last word of the second number is the ninth, at 56 past the stack pointer.
        let four = words(4)
        _ = guest.write(0x1000 + 56, GuestPortCodec.bytes(four[1]))
        _ = guest.write(0x1000 + 60, [0, 0, 0, 0])
        let outcome = guest.serves("cmul", [0x400] + words(1) + words(2) + words(3) + [four[0]], stack: 0x1000,
                                   library: "MathLib")
        #expect(outcome.served)
        #expect(double(guest, 0x400) == -5 && double(guest, 0x408) == 10)
    }

    @Test func magnitudeAndArgumentAreDoubles() throws {
        let guest = try Guest()
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { bytes in
            let registers = bytes.bindMemory(to: UInt32.self)
            for (index, value) in (words(3) + words(4)).enumerated() { registers[index] = value }
        }
        frame.callerSP = 0x1000
        #expect(guest.runtime.dispatch(GuestImport(library: "MathLib", symbol: "cabs", symbolClass: .tVector),
                                       frame: &frame, readGuest: guest.read, writeGuest: guest.write))
        #expect(frame.returnFPR == 5)
    }
}
