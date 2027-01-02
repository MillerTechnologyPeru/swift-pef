import CMORA
import Graphite
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// MathLib's complex functions (complex.h). A complex number is a structure of two doubles, so it is
/// passed in the general registers, four words each, and the words that don't fit in r3 to r10 are in the
/// caller's parameter area; one is returned through a pointer that comes before the arguments, in r3. A
/// plain double among the arguments takes a floating-point register and the place of two general ones.
extension GuestMathLib {

    struct Complex: Equatable {
        var re: Double
        var im: Double

        static func + (a: Complex, b: Complex) -> Complex { Complex(re: a.re + b.re, im: a.im + b.im) }
        static func - (a: Complex, b: Complex) -> Complex { Complex(re: a.re - b.re, im: a.im - b.im) }
        static func * (a: Complex, b: Complex) -> Complex {
            Complex(re: a.re * b.re - a.im * b.im, im: a.re * b.im + a.im * b.re)
        }
        static func / (a: Complex, b: Complex) -> Complex {
            // Scaled by the larger part of the divisor, so its square doesn't overflow.
            if abs(b.re) >= abs(b.im) {
                let ratio = b.im / b.re, denominator = b.re + b.im * ratio
                return Complex(re: (a.re + a.im * ratio) / denominator, im: (a.im - a.re * ratio) / denominator)
            }
            let ratio = b.re / b.im, denominator = b.re * ratio + b.im
            return Complex(re: (a.re * ratio + a.im) / denominator, im: (a.im * ratio - a.re) / denominator)
        }

        static let i = Complex(re: 0, im: 1), one = Complex(re: 1, im: 0)

        var magnitude: Double { hypot(re, im) }
        var argument: Double { atan2(im, re) }
        /// The number times i.
        var turned: Complex { Complex(re: -im, im: re) }
        /// The number over i.
        var turnedBack: Complex { Complex(re: im, im: -re) }

        var exponential: Complex {
            let scale = exp(re)
            return im == 0 ? Complex(re: scale, im: 0) : Complex(re: scale * cos(im), im: scale * sin(im))
        }
        var logarithm: Complex { Complex(re: log(magnitude), im: argument) }
        /// The root in the right half plane.
        var squareRoot: Complex {
            if re == 0, im == 0 { return Complex(re: 0, im: im) }
            let part = ((magnitude + abs(re)) / 2).squareRoot()
            return re >= 0 ? Complex(re: part, im: im / (2 * part))
                : Complex(re: abs(im) / (2 * part), im: im.sign == .minus ? -part : part)
        }
        var sine: Complex { Complex(re: sin(re) * cosh(im), im: cos(re) * sinh(im)) }
        var cosine: Complex { Complex(re: cos(re) * cosh(im), im: -(sin(re) * sinh(im))) }
        var hyperbolicSine: Complex { Complex(re: sinh(re) * cos(im), im: cosh(re) * sin(im)) }
        var hyperbolicCosine: Complex { Complex(re: cosh(re) * cos(im), im: sinh(re) * sin(im)) }
        var inverseHyperbolicSine: Complex { (self + (self * self + .one).squareRoot).logarithm }
        var inverseHyperbolicCosine: Complex {
            (self + (self + .one).squareRoot * (self - .one).squareRoot).logarithm
        }
        var inverseHyperbolicTangent: Complex {
            let half = ((.one + self).logarithm - (.one - self).logarithm)
            return Complex(re: half.re / 2, im: half.im / 2)
        }

        /// This number to a power: 1 for any number to the power 0, and 0 for 0 to any other.
        func power(_ exponent: Complex) -> Complex {
            if exponent.re == 0, exponent.im == 0 { return .one }
            if re == 0, im == 0 { return Complex(re: 0, im: 0) }
            return (exponent * logarithm).exponential
        }
    }

    static let complexSymbols: Set<String> = [
        "cmul", "cdiv", "xdivc", "cxpwry", "cabs", "carg", "csqrt", "cexp", "cLog", "clog",
        "csin", "ccos", "ctan", "csinh", "ccosh", "ctanh",
        "casin", "cacos", "catan", "casinh", "cacosh", "catanh",
    ]

    static func complex(_ name: String, _ z: Complex, _ w: Complex) -> Complex? {
        switch name {
        case "cmul": return z * w
        case "cdiv", "xdivc": return z / w
        case "cxpwry": return z.power(w)
        case "csqrt": return z.squareRoot
        case "cexp": return z.exponential
        case "cLog", "clog": return z.logarithm
        case "csin": return z.sine
        case "ccos": return z.cosine
        case "ctan": return z.sine / z.cosine
        case "csinh": return z.hyperbolicSine
        case "ccosh": return z.hyperbolicCosine
        case "ctanh": return z.hyperbolicSine / z.hyperbolicCosine
        case "casinh": return z.inverseHyperbolicSine
        case "cacosh": return z.inverseHyperbolicCosine
        case "catanh": return z.inverseHyperbolicTangent
        // asin z = -i asinh(iz), acos z = pi/2 - asin z, atan z = -i atanh(iz).
        case "casin": return z.turned.inverseHyperbolicSine.turnedBack
        case "cacos":
            let sine = z.turned.inverseHyperbolicSine.turnedBack
            return Complex(re: Double.pi / 2 - sine.re, im: -sine.im)
        case "catan": return z.turned.inverseHyperbolicTangent.turnedBack
        default: return nil
        }
    }

    /// Returns false for a function that isn't one of these.
    static func complexDispatch(_ name: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap) -> Bool {
        guard complexSymbols.contains(name) else { return false }
        let registers = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(8)) }
        let x = withUnsafeBytes(of: frame.fpr) { $0.bindMemory(to: Double.self)[0] }
        heap.memory.clearFault()
        do throws(MacError) {
            // The argument words in order: r3 to r10, then the parameter area past their eight places.
            var words = registers
            for index in 8 ..< 10 { words.append(try heap.memory.load32(frame.callerSP &+ 24 &+ UInt32(index) * 4)) }
            func number(at index: Int) -> Complex {
                func double(_ index: Int) -> Double { Double(bitPattern: UInt64(words[index]) << 32 | UInt64(words[index + 1])) }
                return Complex(re: double(index), im: double(index + 2))
            }
            switch name {
            case "cabs": frame.returnFPR = number(at: 0).magnitude
            case "carg": frame.returnFPR = number(at: 0).argument
            default:
                let z: Complex, w: Complex
                switch name {
                // xdivc(double x, complex y): the double has the places of r4 and r5.
                case "xdivc": (z, w) = (Complex(re: x, im: 0), number(at: 3))
                case "cmul", "cdiv", "cxpwry": (z, w) = (number(at: 1), number(at: 5))
                default: (z, w) = (number(at: 1), .one)
                }
                guard let result = complex(name, z, w) else { return false }
                func bytes(_ value: Double) -> [UInt8] { (0 ..< 8).map { UInt8(truncatingIfNeeded: value.bitPattern >> (56 - $0 * 8)) } }
                try heap.memory.write(bytes(result.re) + bytes(result.im), at: registers[0])
                frame.returnGPR = registers[0]
            }
        } catch {
            heap.keepMemoryFault()
            return false
        }
        return true
    }
}
