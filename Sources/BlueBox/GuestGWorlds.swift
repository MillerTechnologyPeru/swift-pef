import CMORA
import Graphite

/// Offscreen graphics worlds and CopyBits, 1 bit deep or 32, as the screen is. A world is a color port in
/// the guest's heap over its own pixels, so every drawing call works on it as on a window's port.
enum GuestGWorlds {
    static let symbols: Set<String> = [
        "NewGWorld", "GetGWorld", "SetGWorld", "GetGWorldPixMap", "LockPixels", "UnlockPixels", "CopyBits",
    ]

    private static let depthError: Int16 = -157 // cDepthErr

    /// Returns false for pixels this can't draw: of another depth, or a bitmap it can't read.
    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                         ports: inout GuestPorts, screen: PixelBuffer, thePort: UInt32?) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(6)) }
        heap.memory.clearFault()
        do throws(MacError) {
            switch symbol {
            case "NewGWorld":
                // NewGWorld(offscreenGWorld, PixelDepth, boundsRect, cTable, aGDevice, flags). Depth 0 is
                // the screen's.
                var depth = Int16(truncatingIfNeeded: a[1])
                if depth == 0 { depth = GuestQuickDrawGlobals.screenDepth }
                guard depth == 1 || depth == 32 else {
                    frame.returnGPR = UInt32(UInt16(bitPattern: depthError))
                    return true
                }
                let bounds = GuestPortCodec.rect(try heap.memory.read(a[2], count: 8), 0)
                do throws(MacError) {
                    try heap.memory.write(GuestPortCodec.bytes(try newWorld(bounds, depth: depth, &heap)), at: a[0])
                    frame.returnGPR = 0
                } catch let error where error == .memoryFull || error == .parameter {
                    frame.returnGPR = UInt32(bitPattern: error.code)
                }
            case "GetGWorld":
                // GetGWorld(port, gdh). There is no GDevice record in the guest, so the device is nil.
                try heap.memory.write(GuestPortCodec.bytes(ports.current), at: a[0])
                try heap.memory.write(GuestPortCodec.bytes(UInt32(0)), at: a[1])
            case "SetGWorld":
                try ports.setPort(a[0], heap: &heap, thePort: thePort)
            case "GetGWorldPixMap":
                frame.returnGPR = try GuestPortCodec.pixMapHandle(of: a[0], heap)
            case "LockPixels":
                // The pixels are in a nonrelocatable block, so they never move or purge.
                frame.returnGPR = 1
            case "UnlockPixels":
                break
            default:
                return try copyBits(a, &heap, &ports, screen)
            }
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
        }
        return true
    }

    private static func newWorld(_ bounds: Rect, depth: Int16, _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        let width = Int(bounds.right) - Int(bounds.left), height = Int(bounds.bottom) - Int(bounds.top)
        guard width > 0, height > 0, width <= 4096, height <= 4096 else { throw .parameter }
        let rowBytes = (width * Int(depth) + 31) / 32 * 4
        // A PixMap's rowBytes has 14 bits.
        guard rowBytes < 0x4000 else { throw .parameter }
        // Zeroed 1-bit pixels are white, and 32-bit ones black.
        let base = heap.newPointer(size: Int32(rowBytes * height), clear: true)
        guard base != 0 else { throw .memoryFull }
        let pixMap = try GuestPortCodec.newPixMap(base: base, rowBytes: UInt16(rowBytes), bounds: bounds,
                                                  depth: depth, &heap)
        let port = heap.newPointer(size: Int32(GrafPortRecord.byteCount), clear: true)
        let visible = heap.newHandle(size: 10, clear: false), clip = heap.newHandle(size: 10, clear: false)
        guard port != 0, visible != 0, clip != 0 else { throw .memoryFull }
        try GuestRegionManager.store(Region(rect: bounds), in: visible, &heap)
        try GuestRegionManager.store(Region(rect: Rect(top: -32767, left: -32767, bottom: 32767, right: 32767)),
                                     in: clip, &heap)
        try GuestPortCodec.initializeColor(at: port, pixMapHandle: pixMap, portRect: bounds, visibleRegion: visible,
                                           clipRegion: clip, font: 1, &heap)
        return port
    }

    /// The pixels a BitMap pointer names: a BitMap, a PixMap, or a color port's portBits, which holds its
    /// PixMap's handle where a BitMap has its address.
    private static func bits(at address: UInt32, _ heap: GuestHeap) throws(MacError)
        -> (base: UInt32, rowBytes: UInt16, bounds: Rect, depth: Int16)? {
        var record = try heap.memory.read(address, count: 14)
        let flags = GuestPortCodec.word(record, 4) & 0xC000
        var isPixMap = flags == 0x8000
        var pixMap = address
        if flags == 0xC000 {
            pixMap = try heap.memory.load32(GuestPortCodec.long(record, 0))
            record = try heap.memory.read(pixMap, count: 14)
            isPixMap = true
        }
        // pixelSize, at offset 32; a BitMap is 1 bit deep.
        let depth = isPixMap
            ? Int16(bitPattern: GuestPortCodec.word(try heap.memory.read(pixMap &+ 32, count: 2), 0)) : 1
        return (GuestPortCodec.long(record, 0), GuestPortCodec.word(record, 4) & 0x3FFF,
                GuestPortCodec.rect(record, 6), depth)
    }

    /// CopyBits(srcBits, dstBits, srcRect, dstRect, mode, maskRgn). A copy into the current port's pixels
    /// is clipped to the port; into other pixels, to their bounds.
    private static func copyBits(_ a: [UInt32], _ heap: inout GuestHeap, _ ports: inout GuestPorts,
                                 _ screen: PixelBuffer) throws(MacError) -> Bool {
        guard let source = try bits(at: a[0], heap), let target = try bits(at: a[1], heap),
              let from = try GuestBitmap(base: source.base, rowBytes: source.rowBytes, bounds: source.bounds,
                                         depth: source.depth, screen: screen, heap) else { return false }
        let sourceRect = GuestPortCodec.rect(try heap.memory.read(a[2], count: 8), 0)
        let destinationRect = GuestPortCodec.rect(try heap.memory.read(a[3], count: 8), 0)
        let mode = TransferMode(rawValue: Int16(truncatingIfNeeded: a[4]))
        let mask = a[5] == 0 ? nil : try GuestRegionManager.load(a[5], &heap)

        if ports.current != 0, try GuestPortCodec.read(ports.current, heap).baseAddress == target.base {
            return try ports.draw(on: screen, heap: &heap) { port in
                port.copyBits(from: from.pixels, sourceRect: sourceRect, destinationRect: destinationRect,
                              mode: mode, mask: mask)
            }
        }
        guard let to = try GuestBitmap(base: target.base, rowBytes: target.rowBytes, bounds: target.bounds,
                                       depth: target.depth, screen: screen, heap) else { return false }
        Port(pixels: to.pixels).copyBits(from: from.pixels, sourceRect: sourceRect,
                                         destinationRect: destinationRect, mode: mode, mask: mask)
        try to.store(&heap)
        return true
    }
}
