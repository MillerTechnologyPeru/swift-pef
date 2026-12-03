import CMORA
import Graphite

/// The Graphics Device Manager's list, which holds one device: the 32-bit screen, as the main device.
struct GuestDevices {
    static let symbols: Set<String> = [
        "GetMainDevice", "GetDeviceList", "GetMaxDevice", "GetNextDevice", "TestDeviceAttribute",
    ]

    /// gdFlags: gdDevType, bit 0, set for a color device, mainScreen, screenDevice and screenActive.
    private static let flags: UInt16 = 1 | 1 << 11 | 1 << 13 | 1 << 15
    private static let byteCount = 62

    /// The main device's GDHandle, once a program has asked for it.
    private var device: UInt32 = 0

    mutating func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
        heap.memory.clearFault()
        do throws(MacError) {
            switch symbol {
            case "GetMainDevice", "GetDeviceList", "GetMaxDevice":
                // The one screen holds the largest part of any rectangle.
                frame.returnGPR = try main(&heap)
            case "GetNextDevice":
                frame.returnGPR = 0
            case "TestDeviceAttribute":
                // TestDeviceAttribute(gdh, attribute): the attribute is a bit number in gdFlags.
                let bit = Int(Int16(truncatingIfNeeded: a[1]))
                frame.returnGPR = a[0] == (try main(&heap)) && (0 ..< 16).contains(bit) && Self.flags & 1 << bit != 0 ? 1 : 0
            default:
                return false
            }
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
            frame.returnGPR = 0
        }
        return true
    }

    private mutating func main(_ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        if device != 0 { return device }
        let bounds = GuestQuickDrawGlobals.screenBounds
        let pixMap = try GuestPortCodec.newPixMap(base: GuestQuickDrawGlobals.screenAddress,
                                                  rowBytes: UInt16(GuestQuickDrawGlobals.screenRowBytes),
                                                  bounds: bounds,
                                                  depth: GuestQuickDrawGlobals.screenDepth, &heap)
        let handle = heap.newHandle(size: Int32(Self.byteCount), clear: true)
        guard handle != 0 else { throw .memoryFull }
        var record = [UInt8](repeating: 0, count: Self.byteCount)
        func put(_ value: [UInt8], _ offset: Int) { record.replaceSubrange(offset ..< offset + value.count, with: value) }
        // gdType (directType, 2), gdFlags, gdPMap, gdRect and gdMode (the 32-bit video mode, 133).
        put(GuestPortCodec.bytes(UInt16(2)), 4)
        put(GuestPortCodec.bytes(Self.flags), 20)
        put(GuestPortCodec.bytes(pixMap), 22)
        put(GuestPortCodec.bytes(bounds), 34)
        put(GuestPortCodec.bytes(UInt32(133)), 42)
        try heap.memory.write(record, at: GuestPortCodec.long(try heap.memory.read(handle, count: 4), 0))
        device = handle
        return handle
    }
}
