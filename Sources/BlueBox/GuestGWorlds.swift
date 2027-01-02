import CMORA
import Graphite

/// Offscreen graphics worlds and CopyBits, at any depth QuickDraw has: 1, 2, 4, 8, 16 or 32 bits. A world is a color port in
/// the guest's heap over its own pixels, so every drawing call works on it as on a window's port.
enum GuestGWorlds {
    static let symbols: Set<String> = [
        "NewGWorld", "UpdateGWorld", "DisposeGWorld", "GetGWorldDevice", "GetGDevice", "SetGDevice", "GetGWorld", "SetGWorld", "GetGWorldPixMap", "LockPixels", "UnlockPixels", "CopyBits",
    ]

    private static let depthError: Int16 = -157 // cDepthErr
    private static let paramError: Int16 = -50

    /// The depth NewGWorld and UpdateGWorld make for the one asked: 0 and, as Mac OS 9.2.2 did, 24 for the
    /// screen's; or the error.
    private static func resolve(_ depth: Int16) -> (depth: Int16?, error: Int16) {
        switch depth {
        case 0, 24: return (GuestQuickDrawGlobals.screenDepth, 0)
        case 1, 2, 4, 8, 16, 32: return (depth, 0)
        default: return (nil, depth < 0 ? paramError : depthError)
        }
    }

    private enum Flag {
        static let mapPix: UInt32 = 1 << 16, newDepth: UInt32 = 1 << 17, alignPix: UInt32 = 1 << 18
        static let newRowBytes: UInt32 = 1 << 19, reallocPix: UInt32 = 1 << 20
        static let clipPix: UInt32 = 1 << 28, stretchPix: UInt32 = 1 << 29
    }

    /// UpdateGWorld(&world, PixelDepth, boundsRect, cTable, aGDevice, flags): the flags say what changed.
    /// The world and its pixel map stay where they are; new pixels replace the old ones in the pixel map's
    /// record, with what the old ones held copied over, top left to top left, or stretched.
    private static func update(_ a: [UInt32], _ heap: inout GuestHeap, _ ports: inout GuestPorts,
                               _ screen: PixelBuffer, _ thePort: UInt32?, _ error: inout Int16) throws(MacError) -> UInt32 {
        func failed(_ code: Int16) -> UInt32 { error = code; return UInt32(UInt16(bitPattern: code)) | (code < 0 ? 0xFFFF_0000 : 0) }
        let world = a[0] == 0 ? 0 : try heap.memory.load32(a[0])
        guard world != 0, try GuestPortCodec.isColor(world, heap) else { return failed(paramError) }
        let (resolved, failure) = resolve(Int16(truncatingIfNeeded: a[1]))
        guard let depth = resolved else { return failed(failure) }
        let new = GuestPortCodec.rect(try heap.memory.read(a[2], count: 8), 0)
        guard new.right > new.left, new.bottom > new.top else { return failed(paramError) }

        let handle = try GuestPortCodec.pixMapHandle(of: world, heap), map = try heap.memory.load32(handle)
        let record = try heap.memory.read(map, count: GuestPortCodec.pixMapByteCount)
        let old = GuestPortCodec.rect(record, 6)
        let oldDepth = Int16(bitPattern: GuestPortCodec.word(record, 32))
        var worldAfter = world
        let flags = a[5]
        let sized = new.right - new.left != old.right - old.left || new.bottom - new.top != old.bottom - old.top
        let deepened = depth != oldDepth
        let table = a[3] != 0
        var changes: UInt32 = 0
        if deepened { changes |= Flag.mapPix | Flag.newDepth }
        if table { changes |= Flag.mapPix }
        if new.left != old.left || new.top != old.top { changes |= Flag.alignPix }
        if sized { changes |= flags & Flag.clipPix != 0 ? Flag.clipPix : Flag.stretchPix }

        if sized || deepened || table {
            let width = Int(new.right) - Int(new.left), height = Int(new.bottom) - Int(new.top)
            guard width <= 4096, height <= 4096 else { return failed(paramError) }
            let rowBytes = ((width * Int(depth) + 31) / 32 * 4 + 4 + 15) / 16 * 16
            guard rowBytes < 0x4000 else { return failed(paramError) }
            let base = heap.newPointer(size: Int32(rowBytes * height), clear: true)
            guard base != 0 else { return failed(-108) }
            let oldBase = GuestPortCodec.long(record, 0), oldRowBytes = GuestPortCodec.word(record, 4) & 0x3FFF
            let oldTable = GuestPortCodec.colorTable(ofPixMap: map, depth: oldDepth, heap)
            let newTable: UInt32
            if depth > 8 {
                newTable = 0
            } else if table, let given = GuestPortCodec.colorTable(handle: a[3], heap) {
                newTable = try GuestPortCodec.newColorTable(given, seed: 1024, &heap)
            } else {
                newTable = try GuestPortCodec.newColorTable(depth: depth, &heap)
            }
            let tableColors = depth > 8 ? nil : GuestPortCodec.colorTable(handle: newTable, heap)
            let ruler = PixelBuffer(bounds: new, format: PixelFormat(depth: Int(depth))!, colorTable: tableColors)
            if let from = try GuestBitmap(base: oldBase, rowBytes: oldRowBytes, bounds: old, depth: oldDepth,
                                          table: oldTable, screen: screen, heap) {
                ruler.alphaByte = 0
                let into = Port(pixels: ruler)
                let source = flags & Flag.stretchPix != 0 ? old
                    : Rect(top: old.top, left: old.left, bottom: old.top &+ Int16(truncatingIfNeeded: height),
                           right: old.left &+ Int16(truncatingIfNeeded: width))
                into.copyBits(from: from.pixels, sourceRect: source, destinationRect: new)
            }
            changes |= Flag.reallocPix
            if UInt16(rowBytes) != GuestPortCodec.word(record, 4) & 0x3FFF { changes |= Flag.newRowBytes }
            // The new pixels, as bytes at the new base, in rows of the new rowBytes.
            var bytes = [UInt8](repeating: 0, count: rowBytes * height)
            bytes.withUnsafeMutableBytes { out in
                for row in 0 ..< min(height, ruler.height) {
                    (out.baseAddress! + row * rowBytes).copyMemory(from: ruler.baseAddress + row * ruler.rowBytes,
                                                                    byteCount: min(rowBytes, ruler.rowBytes))
                }
            }
            try heap.memory.write(bytes, at: base)
            // New pixels come in a new pixel map and a new port, as the Macintosh made them; what was the
            // port's, its regions and patterns, goes with it, and the old pixels and map are freed.
            let oldTableHandle = try heap.memory.load32(map &+ 42)
            let replaced = try newRecord(base: base, rowBytes: UInt16(rowBytes), bounds: new, depth: depth, table: newTable,
                                         keeping: record)
            let newMapHandle = heap.newHandle(size: Int32(GuestPortCodec.pixMapByteCount), clear: true)
            let newPort = heap.newPointer(size: Int32(GrafPortRecord.byteCount), clear: true)
            guard newMapHandle != 0, newPort != 0 else { return failed(-108) }
            try heap.memory.write(replaced, at: try heap.memory.load32(newMapHandle))
            var portBytes = try heap.memory.read(world, count: GrafPortRecord.byteCount)
            portBytes.replaceSubrange(2 ..< 6, with: GuestPortCodec.bytes(newMapHandle))
            try heap.memory.write(portBytes, at: newPort)
            try heap.memory.write(GuestPortCodec.bytes(newPort), at: a[0])
            let wasCurrent = ports.current == world
            ports.forget(world)
            heap.disposePointer(oldBase)
            if oldTableHandle != 0 { heap.disposeHandle(oldTableHandle) }
            heap.disposeHandle(handle)
            heap.disposePointer(world)
            worldAfter = newPort
            if let device = ports.worldDevices.removeValue(forKey: world) { ports.worldDevices[newPort] = device }
            if wasCurrent { try ports.setPort(newPort, heap: &heap, thePort: thePort) }
        } else {
            try heap.memory.write(GuestPortCodec.bytes(new), at: map &+ 6)
        }
        if let device = ports.worldDevices[worldAfter], device != ports.mainDevice {
            try deviceChanged(device, world: worldAfter, heap)
        }
        try heap.memory.write(GuestPortCodec.bytes(new), at: worldAfter &+ 16)
        let visible = try heap.memory.load32(worldAfter &+ 24)
        if visible != 0 { try GuestRegionManager.store(Region(rect: new), in: visible, &heap) }
        error = 0
        return changes
    }

    /// The pixel map record for new pixels, the old one's fields kept where they aren't about them.
    private static func newRecord(base: UInt32, rowBytes: UInt16, bounds: Rect, depth: Int16, table: UInt32,
                                  keeping old: [UInt8]) throws(MacError) -> [UInt8] {
        var record = old
        func put(_ value: [UInt8], _ offset: Int) { record.replaceSubrange(offset ..< offset + value.count, with: value) }
        put(GuestPortCodec.bytes(base), 0)
        put(GuestPortCodec.bytes(rowBytes | 0x8000), 4)
        put(GuestPortCodec.bytes(bounds), 6)
        let fields: [UInt16] = depth <= 8 ? [0, UInt16(depth), 1, UInt16(depth)] : [16, UInt16(depth), 3, depth == 16 ? 5 : 8]
        put(fields.flatMap { GuestPortCodec.bytes($0) }, 30)
        put(GuestPortCodec.bytes(table), 42)
        return record
    }

    /// Returns false for pixels this can't draw: of another depth, or a bitmap it can't read.
    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                         ports: inout GuestPorts, screen: PixelBuffer, thePort: UInt32?,
                         error: inout Int16) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(6)) }
        heap.memory.clearFault()
        do throws(MacError) {
            switch symbol {
            case "NewGWorld":
                // NewGWorld(offscreenGWorld, PixelDepth, boundsRect, cTable, aGDevice, flags). Depth 0 is
                // the screen's.
                let (resolved, failure) = Self.resolve(Int16(truncatingIfNeeded: a[1]))
                guard let depth = resolved else {
                    frame.returnGPR = UInt32(UInt16(bitPattern: failure))
                    error = failure
                    return true
                }
                let bounds = GuestPortCodec.rect(try heap.memory.read(a[2], count: 8), 0)
                // noNewDevice (bit 1) has the world use the device it is given, which it must be given.
                let givenDevice = a[5] & 2 != 0
                guard !givenDevice || a[4] != 0 else {
                    frame.returnGPR = UInt32(UInt16(bitPattern: paramError)) | 0xFFFF_0000
                    error = paramError
                    return true
                }
                do throws(MacError) {
                    let world = try newWorld(bounds, depth: depth, &heap)
                    // pixPurge (bit 0) makes the pixels purgeable.
                    if a[5] & 1 != 0 { ports.pixelStates[try GuestPortCodec.pixMapHandle(of: world, heap)] = 0x40 }
                    ports.worldDevices[world] = givenDevice ? a[4] : try newDevice(of: world, depth: depth, bounds, &heap)
                    try heap.memory.write(GuestPortCodec.bytes(world), at: a[0])
                    frame.returnGPR = 0
                } catch let failure where failure == .memoryFull || failure == .parameter {
                    frame.returnGPR = UInt32(bitPattern: failure.code)
                }
                error = Int16(truncatingIfNeeded: frame.returnGPR)
            case "UpdateGWorld":
                frame.returnGPR = try update(a, &heap, &ports, screen, thePort, &error)
            case "GetGWorld":
                // GetGWorld(port, gdh)
                try heap.memory.write(GuestPortCodec.bytes(ports.current), at: a[0])
                try heap.memory.write(GuestPortCodec.bytes(ports.currentDevice == 0 ? ports.mainDevice : ports.currentDevice),
                                      at: a[1])
            case "GetGDevice":
                frame.returnGPR = ports.currentDevice == 0 ? ports.mainDevice : ports.currentDevice
            case "SetGDevice":
                // SetGDevice(gdh) leaves the port alone; no device means the main one.
                ports.currentDevice = a[0] != 0 ? a[0] : ports.mainDevice
            case "GetGWorldDevice":
                frame.returnGPR = ports.worldDevices[a[0]] ?? 0
            case "SetGWorld":
                // A world brings its own device; another port takes the one given, or the main device.
                guard a[0] != 0 else { break }
                try ports.setPort(a[0], heap: &heap, thePort: thePort)
                ports.currentDevice = ports.worldDevices[a[0]] ?? (a[1] != 0 ? a[1] : ports.mainDevice)
            case "DisposeGWorld":
                try dispose(a[0], &heap, &ports)
            case "GetGWorldPixMap":
                frame.returnGPR = try GuestPortCodec.pixMapHandle(of: a[0], heap)
            case "LockPixels":
                // The pixels are in a nonrelocatable block, so they never move or purge.
                ports.pixelStates[a[0], default: 0] |= 0x80
                frame.returnGPR = 1
            case "UnlockPixels":
                ports.pixelStates[a[0], default: 0] &= ~0x80
            default:
                return try copyBits(a, &heap, &ports, screen)
            }
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
        }
        return true
    }

    /// A world's own device, over a copy of its pixel map's record.
    private static func newDevice(of world: UInt32, depth: Int16, _ bounds: Rect,
                                  _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        let map = try heap.memory.load32(try GuestPortCodec.pixMapHandle(of: world, heap))
        return try GuestDevices.newWorldDevice(pixMapRecord: try heap.memory.read(map, count: GuestPortCodec.pixMapByteCount),
                                               depth: depth, bounds: bounds, &heap)
    }

    /// The device's pixel map says what the world's now does.
    private static func deviceChanged(_ device: UInt32, world: UInt32, _ heap: GuestHeap) throws(MacError) {
        guard device != 0, let master = try? heap.memory.load32(device), master != 0 else { return }
        let record = try heap.memory.read(try heap.memory.load32(try GuestPortCodec.pixMapHandle(of: world, heap)),
                                          count: GuestPortCodec.pixMapByteCount)
        let map = try heap.memory.load32(master &+ 22)
        if map != 0 { try heap.memory.write(record, at: try heap.memory.load32(map)) }
        try heap.memory.write(GuestPortCodec.bytes(GuestPortCodec.rect(record, 6)), at: master &+ 34)
    }

    /// DisposeGWorld(world): the pixels, pixel map, color table, regions and port, and the device the
    /// world made for itself.
    private static func dispose(_ world: UInt32, _ heap: inout GuestHeap, _ ports: inout GuestPorts) throws(MacError) {
        guard world != 0, try GuestPortCodec.isColor(world, heap) else { return }
        let device = ports.worldDevices.removeValue(forKey: world) ?? 0
        let pixMap = try GuestPortCodec.pixMapHandle(of: world, heap)
        let master = try heap.memory.load32(pixMap)
        heap.disposePointer(try heap.memory.load32(master))
        let table = try heap.memory.load32(master &+ 42)
        if table != 0 { heap.disposeHandle(table) }
        heap.disposeHandle(pixMap)
        for offset: UInt32 in [24, 28] {
            let region = try heap.memory.load32(world &+ offset)
            if region != 0 { heap.disposeHandle(region) }
        }
        heap.disposePointer(world)
        if ports.currentDevice == device { ports.currentDevice = ports.mainDevice }
        // A device a world made for itself goes with it; one it was given stays.
        if device != 0, device != ports.mainDevice, !ports.worldDevices.values.contains(device) {
            GuestDevices.disposeWorldDevice(device, &heap)
        }
        ports.forget(world)
    }

    /// A color port over the screen itself, as DrawSprocket's front buffer is.
    /// At another depth it has pixels of its own, the screen's size.
    static func screenWorld(depth: Int16, _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        let screen = depth == GuestQuickDrawGlobals.screenDepth
        return try newWorld(GuestQuickDrawGlobals.screenBounds, depth: depth,
                            pixels: screen ? (GuestQuickDrawGlobals.screenAddress, GuestQuickDrawGlobals.screenRowBytes) : nil,
                            &heap)
    }

    private static func newWorld(_ bounds: Rect, depth: Int16, pixels: (base: UInt32, rowBytes: Int)? = nil,
                                 _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        let width = Int(bounds.right) - Int(bounds.left), height = Int(bounds.bottom) - Int(bounds.top)
        guard width > 0, height > 0, width <= 4096, height <= 4096 else { throw .parameter }
        // Rows of whole longs, a long more, in sixteens: as the Memory Manager aligns NewGWorld's pixels.
        let rowBytes = pixels?.rowBytes ?? ((width * Int(depth) + 31) / 32 * 4 + 4 + 15) / 16 * 16
        // A PixMap's rowBytes has 14 bits.
        guard rowBytes < 0x4000 else { throw .parameter }
        // Zeroed 1-bit pixels are white, and 32-bit ones black.
        let base = pixels?.base ?? heap.newPointer(size: Int32(rowBytes * height), clear: true)
        guard base != 0 else { throw .memoryFull }
        let table = depth <= 8 ? try GuestPortCodec.newColorTable(depth: depth, &heap) : 0
        let pixMap = try GuestPortCodec.newPixMap(base: base, rowBytes: UInt16(rowBytes), bounds: bounds,
                                                  depth: depth, table: table, &heap)
        let port = heap.newPointer(size: Int32(GrafPortRecord.byteCount), clear: true)
        let visible = heap.newHandle(size: 10, clear: false), clip = heap.newHandle(size: 10, clear: false)
        guard port != 0, visible != 0, clip != 0 else { throw .memoryFull }
        try GuestRegionManager.store(Region(rect: bounds), in: visible, &heap)
        try GuestRegionManager.store(Region(rect: Rect(top: -32767, left: -32767, bottom: 32767, right: 32767)),
                                     in: clip, &heap)
        try GuestPortCodec.initializeColor(at: port, pixMapHandle: pixMap, portRect: bounds, visibleRegion: visible,
                                           clipRegion: clip, font: 0, isWorld: true, &heap)
        // fgColor and bkColor are black's and white's pixel values at this depth.
        let probe = PixelBuffer(bounds: Rect(top: 0, left: 0, bottom: 1, right: 1), format: PixelFormat(depth: Int(depth))!,
                                colorTable: GuestPortCodec.colorTable(ofPixMap: try heap.memory.load32(pixMap),
                                                                      depth: depth, heap))
        probe.alphaByte = 0
        try heap.memory.write(GuestPortCodec.bytes(probe.value(for: .black)) + GuestPortCodec.bytes(probe.value(for: .white)),
                              at: port &+ 80)
        return port
    }

    /// The pixels a BitMap pointer names: a BitMap, a PixMap, or a color port's portBits, which holds its
    /// PixMap's handle where a BitMap has its address.
    private static func bits(at address: UInt32, _ heap: GuestHeap) throws(MacError)
        -> (base: UInt32, rowBytes: UInt16, bounds: Rect, depth: Int16, table: ColorTable?)? {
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
                GuestPortCodec.rect(record, 6), depth,
                isPixMap ? GuestPortCodec.colorTable(ofPixMap: pixMap, depth: depth, heap) : nil)
    }

    /// CopyBits(srcBits, dstBits, srcRect, dstRect, mode, maskRgn). A copy into the current port's pixels
    /// is clipped to the port; into other pixels, to their bounds.
    private static func copyBits(_ a: [UInt32], _ heap: inout GuestHeap, _ ports: inout GuestPorts,
                                 _ screen: PixelBuffer) throws(MacError) -> Bool {
        guard let source = try bits(at: a[0], heap), let target = try bits(at: a[1], heap),
              let from = try GuestBitmap(base: source.base, rowBytes: source.rowBytes, bounds: source.bounds,
                                         depth: source.depth, table: source.table, screen: screen, heap) else { return false }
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
                                       depth: target.depth, table: target.table, screen: screen, heap) else { return false }
        Port(pixels: to.pixels).copyBits(from: from.pixels, sourceRect: sourceRect,
                                         destinationRect: destinationRect, mode: mode, mask: mask)
        try to.store(&heap)
        return true
    }
}
