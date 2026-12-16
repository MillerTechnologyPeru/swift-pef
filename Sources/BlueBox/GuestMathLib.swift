import CMORA
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// MathLib, the C math library of the classic Mac OS: the host's functions, on the guest's floating-point
/// registers, where a double is passed and returned in f1 and on.
enum GuestMathLib {
    static let library = "MathLib"

    static func dispatch(_ name: String, frame: inout MORAInvocationFrame) -> Bool {
        let (x, y) = withUnsafeBytes(of: frame.fpr) { bytes in
            let registers = bytes.bindMemory(to: Double.self)
            return (registers[0], registers[1])
        }
        switch name {
        case "sqrt": frame.returnFPR = x.squareRoot()
        case "sin": frame.returnFPR = sin(x)
        case "cos": frame.returnFPR = cos(x)
        case "atan2": frame.returnFPR = atan2(x, y)
        default: return false
        }
        return true
    }
}
