import CMORA
import Graphite

/// The Graphics Device Manager's list, which holds one device: the 32-bit screen, as the main device.
struct GuestDevices {
    static let symbols: Set<String> = [
        "GetMainDevice", "DMGetGDeviceByDisplayID", "GetDeviceList", "GetMaxDevice", "GetNextDevice", "TestDeviceAttribute",
    ]

    /// gdFlags as Mac OS 9.2.2 gave its 32-bit main screen (GWorldCapture.c): a color device, the main screen,
    /// a screen device, active, and the bits the Device Manager sets for it.
    private static let flags: UInt16 = 0xBC21
    static let byteCount = 62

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
            case "DMGetGDeviceByDisplayID":
                // DMGetGDeviceByDisplayID(displayID, outDevice, failToMain): the one screen is every ID's.
                try heap.memory.write(GuestPortCodec.bytes(try main(&heap)), at: a[1])
                frame.returnGPR = 0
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

    /// The main device's PixMap record, which says how deep the screen is and where its pixels are.
    mutating func screenPixMap(_ heap: inout GuestHeap) throws(MacError) -> [UInt8] {
        let map = try heap.memory.load32(try heap.memory.load32(try main(&heap)) &+ 22)
        return try heap.memory.read(try heap.memory.load32(map), count: GuestPortCodec.pixMapByteCount)
    }

    /// Makes the main device's PixMap another's, as a switch of display mode does.
    mutating func setScreenPixMap(_ record: [UInt8], _ heap: inout GuestHeap) throws(MacError) {
        let map = try heap.memory.load32(try heap.memory.load32(try main(&heap)) &+ 22)
        try heap.memory.write(record, at: try heap.memory.load32(map))
    }

    mutating func main(_ heap: inout GuestHeap) throws(MacError) -> UInt32 {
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

extension GuestDevices {
    /// A GDevice record for a world's pixels: gdType (direct for more than 8 bits), gdFlags (color, and for
    /// more than 1 bit a color device), gdPMap, gdRect and gdMode -1, as Mac OS 9.2.2 gave a world.
    static func newWorldDevice(pixMapRecord: [UInt8], depth: Int16, bounds: Rect,
                               _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        let map = heap.newHandle(size: Int32(GuestPortCodec.pixMapByteCount), clear: true)
        let handle = heap.newHandle(size: Int32(byteCount), clear: true)
        guard map != 0, handle != 0 else { throw .memoryFull }
        try heap.memory.write(pixMapRecord, at: try heap.memory.load32(map))
        var record = [UInt8](repeating: 0, count: byteCount)
        func put(_ value: [UInt8], _ offset: Int) { record.replaceSubrange(offset ..< offset + value.count, with: value) }
        put(GuestPortCodec.bytes(UInt16(depth <= 8 ? 0 : 2)), 4)
        put(GuestPortCodec.bytes(UInt16(depth == 1 ? 0x4000 : 0x4001)), 20)
        put(GuestPortCodec.bytes(map), 22)
        put(GuestPortCodec.bytes(bounds), 34)
        put(GuestPortCodec.bytes(UInt32(bitPattern: -1)), 42)
        try heap.memory.write(record, at: try heap.memory.load32(handle))
        return handle
    }

    /// Frees a world's device and its pixel map.
    static func disposeWorldDevice(_ handle: UInt32, _ heap: inout GuestHeap) {
        guard handle != 0, let master = try? heap.memory.load32(handle), master != 0,
              let map = try? heap.memory.load32(master &+ 22) else { return }
        if map != 0 { heap.disposeHandle(map) }
        heap.disposeHandle(handle)
    }
}
