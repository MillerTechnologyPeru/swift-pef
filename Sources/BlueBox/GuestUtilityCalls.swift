import CMORA
import Graphite

/// Small calls that need only their arguments: fixed-point arithmetic, which Graphite's `Fixed` does, and a
/// few questions about text and memory.
enum GuestUtilityCalls {
    static let symbols: Set<String> = [
        "Long2Fix", "Fix2Long", "FixRound", "FixMul", "FixDiv", "FixRatio", "Fix2X", "X2Fix",
        "VisibleLength", "GetSysDirection", "IsOutline", "BlockZero", "BlockZeroUncached",
        "TempMaxMem", "TempFreeMem",
    ]

    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
        func fixed(_ index: Int) -> Fixed { Fixed(rawValue: Int32(bitPattern: a[index])) }
        func result(_ value: Fixed) { frame.returnGPR = UInt32(bitPattern: value.rawValue) }
        heap.memory.clearFault()
        do throws(MacError) {
            switch symbol {
            case "Long2Fix": result(Fixed(Int(Int32(bitPattern: a[0]))))
            case "Fix2Long": frame.returnGPR = UInt32(bitPattern: fixed(0).roundedInteger)
            case "FixRound": frame.returnGPR = UInt32(bitPattern: Int32(fixed(0).rounded))
            case "FixMul": result(fixed(0) * fixed(1))
            case "FixDiv": result(fixed(0) / fixed(1))
            case "FixRatio": result(Fixed(ratio: Int16(truncatingIfNeeded: a[0]), Int16(truncatingIfNeeded: a[1])))
            // A double is returned, and passed, in the first floating-point register.
            case "Fix2X": frame.returnFPR = fixed(0).doubleValue
            case "X2Fix": result(Fixed(frame.fpr.0))
            case "VisibleLength":
                // VisibleLength(textPtr, textLength): the length without the spaces at the end.
                let length = Int32(bitPattern: a[1])
                guard length > 0 else { frame.returnGPR = 0; break }
                frame.returnGPR = UInt32(visibleLength(try heap.memory.read(a[0], count: Int(length))))
            case "GetSysDirection":
                // Left to right.
                frame.returnGPR = 0
            case "IsOutline":
                // IsOutline(numer, denom): the fonts here are drawn from bitmaps.
                frame.returnGPR = 0
            case "BlockZero", "BlockZeroUncached":
                let length = Int32(bitPattern: a[1])
                if length > 0 { try heap.memory.write([UInt8](repeating: 0, count: Int(length)), at: a[0]) }
            case "TempMaxMem":
                // TempMaxMem(grow *): temporary memory is the one heap's, which doesn't grow.
                try heap.memory.write(GuestPortCodec.bytes(UInt32(0)), at: a[0])
                frame.returnGPR = heap.freeBytes
            default:
                // TempFreeMem.
                frame.returnGPR = heap.freeBytes
            }
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
        }
        return true
    }
}
