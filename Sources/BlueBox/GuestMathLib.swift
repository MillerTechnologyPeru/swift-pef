import CMORA
import Graphite
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// MathLib, the C math library of the classic Mac OS: the host's functions, on the guest's floating-point
/// registers, where a double is passed and returned in f1 and on.
enum GuestMathLib {
    static let library = "MathLib"

    /// The most digits a decimal record holds on a PowerPC (SIGDIGLEN), and the record's size: its sign, a
    /// byte unused, its exponent, then the digits as a string with a byte after it.
    static let digitCapacity = 36, decimalByteCount = 42

    /// Returns false for a function that isn't served. A double takes a floating-point register and the
    /// place of two general ones, so an integer or a pointer after one double is the third general argument.
    static func dispatch(_ name: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap) -> Bool {
        let (x, y) = withUnsafeBytes(of: frame.fpr) { bytes in
            let registers = bytes.bindMemory(to: Double.self)
            return (registers[0], registers[1])
        }
        heap.memory.clearFault()
        do throws(MacError) {
            switch name {
            case "sqrt": frame.returnFPR = x.squareRoot()
            case "sin": frame.returnFPR = sin(x)
            case "cos": frame.returnFPR = cos(x)
            case "atan2": frame.returnFPR = atan2(x, y)
            case "tan": frame.returnFPR = tan(x)
            case "asin": frame.returnFPR = asin(x)
            case "acos": frame.returnFPR = acos(x)
            case "atan": frame.returnFPR = atan(x)
            case "sinh": frame.returnFPR = sinh(x)
            case "cosh": frame.returnFPR = cosh(x)
            case "tanh": frame.returnFPR = tanh(x)
            case "asinh": frame.returnFPR = asinh(x)
            case "acosh": frame.returnFPR = acosh(x)
            case "atanh": frame.returnFPR = atanh(x)
            case "exp": frame.returnFPR = exp(x)
            case "log": frame.returnFPR = log(x)
            case "log10": frame.returnFPR = log10(x)
            case "pow": frame.returnFPR = pow(x, y)
            case "hypot": frame.returnFPR = hypot(x, y)
            case "fmod": frame.returnFPR = fmod(x, y)
            case "fabs": frame.returnFPR = abs(x)
            case "floor": frame.returnFPR = x.rounded(.down)
            case "ceil": frame.returnFPR = x.rounded(.up)
            // MathLib's gamma is the gamma function itself, not its logarithm.
            case "gamma": frame.returnFPR = tgamma(x)
            case "ldexp": frame.returnFPR = scalbn(x, Int(Int32(bitPattern: frame.gpr.2)))
            case "frexp":
                // frexp(x, int *exponent).
                var exponent: Int32 = 0
                frame.returnFPR = frexp(x, &exponent)
                try heap.memory.write(GuestPortCodec.bytes(UInt32(bitPattern: exponent)), at: frame.gpr.2)
            case "modf":
                // modf(x, double *integerPart).
                var whole = 0.0
                frame.returnFPR = modf(x, &whole)
                try heap.memory.write(bytes(whole.bitPattern), at: frame.gpr.2)
            case "num2dec":
                // num2dec(const decform *f, double_t x, decimal *d). A decform is its style, a byte unused
                // and the number of digits.
                let form = try heap.memory.read(frame.gpr.0, count: 4)
                let decimal = Decimal(x, isFixed: form[0] != 0, digits: Int(Int16(bitPattern: GuestPortCodec.word(form, 2))))
                try heap.memory.write(decimal.bytes, at: frame.gpr.3)
            case "dec2num":
                // dec2num(const decimal *d).
                frame.returnFPR = Decimal(bytes: try heap.memory.read(frame.gpr.0, count: decimalByteCount)).value
            case "dtox80":
                // dtox80(const double *x, extended80 *x80).
                let bits = long(try heap.memory.read(frame.gpr.0, count: 8))
                try heap.memory.write(extended(Double(bitPattern: bits)), at: frame.gpr.1)
            case "x80tod":
                // x80tod(const extended80 *x80).
                frame.returnFPR = double(extended: try heap.memory.read(frame.gpr.0, count: 10))
            default: return false
            }
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
        }
        return true
    }

    /// SANE's decimal record: a sign, digits, and the power of ten the digits (as an integer) are times.
    /// Zero's digits are "0", infinity's "I" and a NaN's "N".
    struct Decimal: Equatable {
        var isNegative: Bool
        var exponent: Int16
        var digits: [UInt8]

        /// num2dec. Floating style gives `digits` significant digits; fixed style gives that many after the
        /// decimal point, or with a negative count rounds to a power of ten. A number with more digits than
        /// a record holds is "?".
        init(_ x: Double, isFixed: Bool, digits count: Int) {
            isNegative = x.sign == .minus
            exponent = 0
            let magnitude = abs(x)
            guard !x.isNaN else { digits = [UInt8(ascii: "N")]; return }
            guard !x.isInfinite else { digits = [UInt8(ascii: "I")]; return }
            guard magnitude != 0 else { digits = [UInt8(ascii: "0")]; return }
            var text: [UInt8]
            if isFixed {
                let places = min(count, digitCapacity)
                let scaled = places >= 0 ? magnitude : (magnitude / pow(10, Double(-places))).rounded(.toNearestOrEven)
                text = Array(String(format: "%.*f", max(0, places), scaled).utf8).filter { $0 != UInt8(ascii: ".") }
                text = Array(text.drop { $0 == UInt8(ascii: "0") })
                exponent = Int16(clamping: -places)
                if text.isEmpty { text = [UInt8(ascii: "0")]; exponent = 0 }
            } else {
                let significant = max(1, min(count, digitCapacity))
                let parts = String(format: "%.*e", significant - 1, magnitude).split(separator: "e")
                text = Array(parts[0].utf8).filter { $0 != UInt8(ascii: ".") }
                exponent = Int16(clamping: (Int(parts[1]) ?? 0) - (significant - 1))
            }
            digits = text.count <= digitCapacity ? text : [UInt8(ascii: "?")]
        }

        /// A record in guest memory; a length past the record's end is cut off.
        init(bytes: [UInt8]) {
            isNegative = bytes[0] != 0
            exponent = Int16(bitPattern: GuestPortCodec.word(bytes, 2))
            digits = Array(bytes[5 ..< 5 + min(Int(bytes[4]), digitCapacity)])
        }

        var bytes: [UInt8] {
            var record = [UInt8](repeating: 0, count: decimalByteCount)
            record[0] = isNegative ? 1 : 0
            record.replaceSubrange(2 ..< 4, with: GuestPortCodec.bytes(UInt16(bitPattern: exponent)))
            record[4] = UInt8(digits.count)
            record.replaceSubrange(5 ..< 5 + digits.count, with: digits)
            return record
        }

        /// dec2num: the nearest double. Digits that aren't a number are a NaN.
        var value: Double {
            let magnitude: Double
            switch digits.first {
            case UInt8(ascii: "I"): magnitude = .infinity
            case UInt8(ascii: "0"), nil: magnitude = 0
            default: magnitude = Double("\(String(decoding: digits, as: UTF8.self))e\(exponent)") ?? .nan
            }
            return isNegative ? -magnitude : magnitude
        }
    }

    private static func bytes(_ value: UInt64) -> [UInt8] {
        (0 ..< 8).map { UInt8(truncatingIfNeeded: value >> UInt64(56 - 8 * $0)) }
    }

    private static func long(_ bytes: [UInt8]) -> UInt64 {
        bytes.prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// A double as SANE's 80-bit extended: the sign and a 15-bit exponent, then 64 bits of significand with
    /// its leading one written.
    static func extended(_ x: Double) -> [UInt8] {
        let sign: UInt16 = x.sign == .minus ? 0x8000 : 0
        let fraction = x.bitPattern & 0x000F_FFFF_FFFF_FFFF
        let biased = Int((x.bitPattern >> 52) & 0x7FF)
        var exponent: UInt16, significand: UInt64
        if biased == 0x7FF {
            (exponent, significand) = (0x7FFF, fraction == 0 ? 0 : 0x8000_0000_0000_0000 | fraction << 11)
        } else if biased == 0 {
            // Zero, or a subnormal, which an extended holds normalized.
            guard fraction != 0 else { return GuestPortCodec.bytes(sign) + [UInt8](repeating: 0, count: 8) }
            let shift = fraction.leadingZeroBitCount
            (exponent, significand) = (UInt16(16383 - 1022 - (shift - 11)), fraction << UInt64(shift))
        } else {
            (exponent, significand) = (UInt16(biased - 1023 + 16383), 0x8000_0000_0000_0000 | fraction << 11)
        }
        return GuestPortCodec.bytes(sign | exponent) + bytes(significand)
    }

    /// The nearest double to an 80-bit extended.
    static func double(extended bytes: [UInt8]) -> Double {
        let head = GuestPortCodec.word(bytes, 0)
        let significand = long(Array(bytes[2 ..< 10]))
        let exponent = Int(head & 0x7FFF)
        let magnitude: Double
        if exponent == 0x7FFF {
            magnitude = significand << 1 == 0 ? .infinity : .nan
        } else {
            // The significand is an integer of 64 bits whose top bit is worth one.
            magnitude = scalbn(Double(significand), exponent - 16383 - 63)
        }
        return head & 0x8000 != 0 ? -magnitude : magnitude
    }
}
