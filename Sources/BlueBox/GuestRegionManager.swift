import CMORA
import Graphite

/// Region Manager imports: regions are guest handles holding QuickDraw's region record, and
/// Graphite's Region does the set algebra. This only moves records between guest memory and Region.
enum GuestRegionManager {
    static let symbols: Set<String> = [
        "NewRgn", "DisposeRgn", "SetEmptyRgn", "SetRectRgn", "RectRgn", "CopyRgn", "OffsetRgn", "InsetRgn",
        "UnionRgn", "SectRgn", "DiffRgn", "XorRgn", "EmptyRgn", "EqualRgn", "PtInRgn", "RectInRgn",
        "OpenRgn", "CloseRgn",
    ]

    private static func rect(at address: UInt32, _ memory: DispatchGuestMemory) throws(MacError) -> Rect {
        let bytes = try memory.read(address, count: 8)
        func value(_ index: Int) -> Int16 { Int16(bitPattern: UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1])) }
        return Rect(top: value(0), left: value(2), bottom: value(4), right: value(6))
    }

    private static func load(_ handle: UInt32, _ heap: inout GuestHeap) throws(MacError) -> Region {
        let size = heap.handleSize(handle)
        guard heap.lastError == 0, size >= 10 else { throw .parameter }
        let block = try heap.memory.load32(handle)
        return try Region(record: try heap.memory.read(block, count: Int(size)))
    }

    private static func store(_ region: Region, in handle: UInt32, _ heap: inout GuestHeap) throws(MacError) {
        let record = region.record
        heap.setHandleSize(handle, Int32(record.count))
        guard heap.lastError == 0 else { throw .memoryFull }
        try heap.memory.write(record, at: try heap.memory.load32(handle))
    }

    /// Returns false only for a symbol this doesn't serve; a memory fault is kept in the heap.
    /// `port` is the current port, which OpenRgn and CloseRgn record in.
    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                         port: Port? = nil) -> Bool {
        guard symbols.contains(symbol) else { return false }
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(5)) }
        func int16(_ value: UInt32) -> Int16 { Int16(truncatingIfNeeded: value) }
        heap.memory.clearFault()
        do throws(MacError) {
            switch symbol {
            case "NewRgn":
                let handle = heap.newHandle(size: 10, clear: false)
                if handle != 0 { try store(Region(), in: handle, &heap) }
                frame.returnGPR = handle
            case "OpenRgn":
                // With no current port there is nothing to record in.
                port?.beginRegion()
            case "CloseRgn":
                // Mac OS 9.2.2 gave an empty region, and no error, when none was open.
                try store(port?.endRegion() ?? Region(), in: a[0], &heap)
            case "DisposeRgn":
                heap.disposeHandle(a[0])
            case "SetEmptyRgn":
                try store(Region(), in: a[0], &heap)
            case "SetRectRgn":
                // SetRectRgn(rgn, left, top, right, bottom): an inverted rectangle gives an empty region.
                let box = Rect(top: int16(a[2]), left: int16(a[1]), bottom: int16(a[4]), right: int16(a[3]))
                try store(Region(rect: box), in: a[0], &heap)
            case "RectRgn":
                try store(Region(rect: try rect(at: a[1], heap.memory)), in: a[0], &heap)
            case "CopyRgn":
                try store(try load(a[0], &heap), in: a[1], &heap)
            case "OffsetRgn":
                try store(try load(a[0], &heap).offsetBy(dh: int16(a[1]), dv: int16(a[2])), in: a[0], &heap)
            case "InsetRgn":
                try store(try load(a[0], &heap).insetBy(dh: int16(a[1]), dv: int16(a[2])), in: a[0], &heap)
            case "UnionRgn", "SectRgn", "DiffRgn", "XorRgn":
                let (first, second) = (try load(a[0], &heap), try load(a[1], &heap))
                let result = switch symbol {
                case "UnionRgn": first.union(second)
                case "SectRgn": first.intersection(second)
                case "DiffRgn": first.subtracting(second)
                default: first.symmetricDifference(second)
                }
                try store(result, in: a[2], &heap)
            case "EmptyRgn":
                frame.returnGPR = try load(a[0], &heap).isEmpty ? 1 : 0
            case "EqualRgn":
                frame.returnGPR = try load(a[0], &heap) == load(a[1], &heap) ? 1 : 0
            case "PtInRgn":
                // The Point is passed by value: v in the high half, h in the low.
                frame.returnGPR = try load(a[1], &heap).contains(Point(v: int16(a[0] >> 16), h: int16(a[0]))) ? 1 : 0
            default:
                // RectInRgn(rect pointer, rgn)
                frame.returnGPR = try load(a[1], &heap).intersects(try rect(at: a[0], heap.memory)) ? 1 : 0
            }
        } catch {
            // A refused access is the runner's fault to report; a bad record leaves the guest's regions as they were.
            heap.keepMemoryFault()
        }
        return true
    }
}
