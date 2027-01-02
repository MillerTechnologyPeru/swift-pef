import Graphite

/// Reads and writes the port record at a guest address, of either kind. A color port (CGrafPort) is told
/// from a classic one as the Toolbox tells them: the two high bits of the word at offset 6, where a
/// classic port has its bitmap's rowBytes, are set. Both are 108 bytes, with the port rectangle and the
/// visible and clip regions at the same places; a color port's pixels are named by its PixMap, and its
/// pen, text and colors lie elsewhere (Inside Macintosh: Imaging With QuickDraw).
///
/// A color port's pen and background patterns are pixel pattern handles, which aren't made or read:
/// `GuestPorts` keeps those patterns itself.
enum GuestPortCodec {
    static let colorVersion: UInt16 = 0xC000
    static let pixMapByteCount = 50

    static func isColor(_ address: UInt32, _ heap: GuestHeap) throws(MacError) -> Bool {
        try heap.memory.read(address &+ 6, count: 1)[0] & 0xC0 == 0xC0
    }

    static func read(_ address: UInt32, _ heap: GuestHeap) throws(MacError) -> GrafPortRecord {
        let bytes = try heap.memory.read(address, count: GrafPortRecord.byteCount)
        guard bytes[6] & 0xC0 == 0xC0 else { return try GrafPortRecord(bytes: bytes) }
        let pixMap = try self.pixMap(of: address, heap)
        let bitmap = try heap.memory.read(pixMap, count: 14)
        var record = GrafPortRecord(baseAddress: long(bitmap, 0), rowBytes: word(bitmap, 4) & 0x3FFF,
                                    bounds: rect(bitmap, 6))
        record.portRect = rect(bytes, 16)
        record.visibleRegion = long(bytes, 24)
        record.clipRegion = long(bytes, 28)
        record.pen.location = point(bytes, 48)
        record.pen.size = point(bytes, 52)
        record.pen.mode = TransferMode(rawValue: Int16(bitPattern: word(bytes, 56)))
        record.pen.visibility = Int16(bitPattern: word(bytes, 66))
        record.text.font = Int16(bitPattern: word(bytes, 68))
        record.text.face = bytes[70]
        record.text.mode = TransferMode(rawValue: Int16(bitPattern: word(bytes, 72)))
        record.text.size = Int16(bitPattern: word(bytes, 74))
        record.text.spaceExtra = Fixed(rawValue: Int32(bitPattern: long(bytes, 76)))
        record.foreColor = Int32(bitPattern: long(bytes, 80))
        record.backColor = Int32(bitPattern: long(bytes, 84))
        return record
    }

    /// Writes a record over the port at an address, in the kind that port already is.
    static func write(_ record: GrafPortRecord, at address: UInt32, _ heap: inout GuestHeap) throws(MacError) {
        guard try isColor(address, heap) else { return try heap.memory.write(record.bytes, at: address) }
        let pixMap = try self.pixMap(of: address, heap)
        try heap.memory.write(bytes(record.bounds), at: pixMap &+ 6)
        try heap.memory.write(bytes(record.portRect), at: address &+ 16)
        try heap.memory.write(bytes(record.pen.location) + bytes(record.pen.size)
            + bytes(UInt16(bitPattern: record.pen.mode.rawValue)), at: address &+ 48)
        var text = bytes(UInt16(bitPattern: record.pen.visibility)) + bytes(UInt16(bitPattern: record.text.font))
        text += [record.text.face, 0] + bytes(UInt16(bitPattern: record.text.mode.rawValue))
        text += bytes(UInt16(bitPattern: record.text.size)) + bytes(UInt32(bitPattern: record.text.spaceExtra.rawValue))
        text += bytes(UInt32(bitPattern: record.foreColor)) + bytes(UInt32(bitPattern: record.backColor))
        try heap.memory.write(text, at: address &+ 66)
    }

    /// The depth of the pixels a port draws into: its PixMap's for a color port, and 1 for a classic one.
    static func depth(of port: UInt32, _ heap: GuestHeap) throws(MacError) -> Int16 {
        guard try isColor(port, heap) else { return 1 }
        return Int16(bitPattern: word(try heap.memory.read(try pixMap(of: port, heap) &+ 32, count: 2), 0))
    }

    /// The table of the pixels a color port draws into; nil for a classic port and for deep pixels.
    static func portTable(of port: UInt32, _ heap: GuestHeap) throws(MacError) -> ColorTable? {
        guard try isColor(port, heap) else { return nil }
        return colorTable(ofPixMap: try pixMap(of: port, heap), depth: try depth(of: port, heap), heap)
    }

    /// The color table of a PixMap's pmTable, for pixels of 8 bits or fewer; nil for deeper ones and for a
    /// PixMap without a readable table.
    static func colorTable(ofPixMap pixMap: UInt32, depth: Int16, _ heap: GuestHeap) -> ColorTable? {
        guard depth <= 8, let handle = try? heap.memory.load32(pixMap &+ 42) else { return nil }
        return colorTable(handle: handle, heap)
    }

    /// The color table a ctab handle holds.
    static func colorTable(handle: UInt32, _ heap: GuestHeap) -> ColorTable? {
        guard handle != 0,
              let master = try? heap.memory.load32(handle), master != 0,
              let header = try? heap.memory.read(master, count: 8) else { return nil }
        let count = Int(word(header, 6)) + 1
        guard count <= 256, let bytes = try? heap.memory.read(master, count: 8 + 8 * count) else { return nil }
        return try? ColorTable(clut: bytes)
    }

    /// A ctab handle for a table, in device order, with a seed.
    static func newColorTable(_ table: ColorTable, seed: Int32, _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        var bytes = table.clut
        bytes.replaceSubrange(0 ..< 4, with: self.bytes(UInt32(bitPattern: seed)))
        bytes.replaceSubrange(4 ..< 6, with: self.bytes(UInt16(0x8000)))
        // Entries in device order carry no value.
        for entry in 0 ..< table.colors.count { bytes.replaceSubrange(8 + entry * 8 ..< 10 + entry * 8, with: [0, 0]) }
        let handle = heap.newHandle(size: Int32(bytes.count), clear: false)
        guard handle != 0 else { throw .memoryFull }
        try heap.memory.write(bytes, at: try heap.memory.load32(handle))
        return handle
    }

    /// Makes a ctab handle holding the standard table of a depth, as NewGWorld gives a world with none: in
    /// device order (flags 0x8000), its seed the depth.
    static func newColorTable(depth: Int16, _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        guard let table = ColorTable.standard(depth: Int(depth)) else { return 0 }
        return try newColorTable(table, seed: Int32(depth), &heap)
    }

    /// Makes a PixMap over pixels at `base` and returns its handle: indexed to a table for 8 bits or fewer,
    /// RGBDirect for 16 and 32.
    static func newPixMap(base: UInt32, rowBytes: UInt16, bounds: Rect, depth: Int16, table: UInt32 = 0,
                          _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        let handle = heap.newHandle(size: Int32(pixMapByteCount), clear: true)
        guard handle != 0 else { throw .memoryFull }
        var record = bytes(base) + bytes(rowBytes | 0x8000) + bytes(bounds)
        record += [UInt8](repeating: 0, count: 8)               // pmVersion, packType, packSize
        record += bytes(UInt32(72 << 16)) + bytes(UInt32(72 << 16)) // hRes, vRes
        // pixelType, pixelSize, cmpCount, cmpSize.
        let fields: [UInt16] = depth <= 8 ? [0, UInt16(depth), 1, UInt16(depth)]
            : [16, UInt16(depth), 3, depth == 16 ? 5 : 8]
        for value in fields { record += bytes(value) }
        record += [UInt8](repeating: 0, count: 4) + bytes(table)  // planeBytes, pmTable
        record += [UInt8](repeating: 0, count: pixMapByteCount - record.count)
        try heap.memory.write(record, at: try heap.memory.load32(handle))
        return handle
    }

    /// Makes the record at an address a color port over the PixMap, with the application font and black on
    /// white, leaving its rectangle and regions to be written by the caller. An offscreen world's version
    /// has its low bit set, which is how a program tells one from a window.
    static func initializeColor(at address: UInt32, pixMapHandle: UInt32, portRect: Rect, visibleRegion: UInt32,
                                clipRegion: UInt32, font: Int16, isWorld: Bool = false,
                                _ heap: inout GuestHeap) throws(MacError) {
        var port = [UInt8](repeating: 0, count: GrafPortRecord.byteCount)
        func put(_ value: [UInt8], _ offset: Int) { port.replaceSubrange(offset ..< offset + value.count, with: value) }
        put(bytes(pixMapHandle), 2)
        put(bytes(colorVersion | (isWorld ? 1 : 0)), 6)
        // grafVars: a handle for the color record (the port's colors and patterns), which no call here reads.
        let variables = heap.newHandle(size: 20, clear: true)
        guard variables != 0 else { throw .memoryFull }
        put(bytes(variables), 8)
        put(bytes(UInt16(0x8000)), 14)                              // pnLocHFrac
        // Pixel patterns for the background, pen and fill: type 0, a bit pattern of 8 bytes.
        for (offset, byte) in [(32, UInt8(0)), (58, UInt8(0xFF)), (62, UInt8(0xFF))] {
            let pattern = heap.newHandle(size: 28, clear: true)
            guard pattern != 0 else { throw .memoryFull }
            try heap.memory.write([UInt8](repeating: byte, count: 8), at: try heap.memory.load32(pattern) &+ 20)
            put(bytes(pattern), offset)
        }
        put(bytes(portRect), 16)
        put(bytes(visibleRegion), 24)
        put(bytes(clipRegion), 28)
        put([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], 42)              // rgbBkColor: white
        put(bytes(UInt16(1)) + bytes(UInt16(1)), 52)                // pnSize
        put(bytes(UInt16(8)), 56)                                   // pnMode: patCopy
        put(bytes(UInt16(bitPattern: font)), 68)
        put(bytes(UInt16(1)), 72)                                   // txMode: srcOr
        put(bytes(UInt32(33)) + bytes(UInt32(30)), 80)              // fgColor black, bkColor white
        try heap.memory.write(port, at: address)
    }

    static func pixMapHandle(of port: UInt32, _ heap: GuestHeap) throws(MacError) -> UInt32 {
        try heap.memory.load32(port &+ 2)
    }

    static func pixMap(of port: UInt32, _ heap: GuestHeap) throws(MacError) -> UInt32 {
        try heap.memory.load32(try pixMapHandle(of: port, heap))
    }

    static func word(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    static func long(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(word(bytes, offset)) << 16 | UInt32(word(bytes, offset + 2))
    }

    static func point(_ bytes: [UInt8], _ offset: Int) -> Point {
        Point(v: Int16(bitPattern: word(bytes, offset)), h: Int16(bitPattern: word(bytes, offset + 2)))
    }

    static func rect(_ bytes: [UInt8], _ offset: Int) -> Rect {
        let topLeft = point(bytes, offset), bottomRight = point(bytes, offset + 4)
        return Rect(top: topLeft.v, left: topLeft.h, bottom: bottomRight.v, right: bottomRight.h)
    }

    static func bytes(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(truncatingIfNeeded: value)] }
    static func bytes(_ value: UInt32) -> [UInt8] {
        bytes(UInt16(truncatingIfNeeded: value >> 16)) + bytes(UInt16(truncatingIfNeeded: value))
    }
    static func bytes(_ point: Point) -> [UInt8] {
        bytes(UInt16(bitPattern: point.v)) + bytes(UInt16(bitPattern: point.h))
    }
    static func bytes(_ rect: Rect) -> [UInt8] {
        [rect.top, rect.left, rect.bottom, rect.right].flatMap { bytes(UInt16(bitPattern: $0)) }
    }
}

/// A bitmap in guest memory as Graphite pixels: the screen's own, or a copy of other memory that is
/// written back after drawing. Off the screen, 1-bit or 32-bit pixels.
struct GuestBitmap {
    let pixels: PixelBuffer
    private let base: UInt32
    private let rowBytes: Int
    private let isScreen: Bool

    /// Returns nil for pixels that can't be drawn: too large, rows too short for their width, or another
    /// depth. The screen's depth is its own, whatever is said of it: a classic port's record doesn't say.
    init?(base: UInt32, rowBytes: UInt16, bounds: Rect, depth: Int16, table: ColorTable? = nil,
          screen: PixelBuffer, _ heap: GuestHeap) throws(MacError) {
        (self.base, self.rowBytes) = (base, Int(rowBytes))
        isScreen = base == GuestQuickDrawGlobals.screenAddress
        let width = Int(bounds.right) - Int(bounds.left), height = Int(bounds.bottom) - Int(bounds.top)
        let bits = isScreen ? screen.format.depth : Int(depth)
        guard width > 0, height > 0, width <= 4096, height <= 4096, PixelFormat(depth: bits) != nil,
              Int(rowBytes) * 8 >= width * bits else { return nil }
        if isScreen {
            guard Int(rowBytes) == screen.rowBytes, width <= screen.width, height <= screen.height else { return nil }
            pixels = PixelBuffer(wrapping: screen.baseAddress, rowBytes: screen.rowBytes, bounds: bounds,
                                 format: screen.format)
        } else {
            pixels = PixelBuffer(bounds: bounds, format: PixelFormat(depth: bits)!, colorTable: table)
            pixels.alphaByte = 0
            let source = try heap.memory.read(base, count: Int(rowBytes) * height)
            let count = min(pixels.rowBytes, Int(rowBytes))
            source.withUnsafeBytes { bytes in
                for row in 0 ..< height {
                    (pixels.baseAddress + row * pixels.rowBytes)
                        .copyMemory(from: bytes.baseAddress! + row * Int(rowBytes), byteCount: count)
                }
            }
        }
    }

    /// Puts copied pixels back in guest memory; the screen's are already there.
    func store(_ heap: inout GuestHeap) throws(MacError) {
        guard !isScreen else { return }
        var bytes = try heap.memory.read(base, count: rowBytes * pixels.height)
        let count = min(pixels.rowBytes, rowBytes)
        bytes.withUnsafeMutableBytes { output in
            for row in 0 ..< pixels.height {
                (output.baseAddress! + row * rowBytes)
                    .copyMemory(from: pixels.baseAddress + row * pixels.rowBytes, byteCount: count)
            }
        }
        try heap.memory.write(bytes, at: base)
    }
}
