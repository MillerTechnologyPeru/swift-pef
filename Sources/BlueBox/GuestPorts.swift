import CMORA
import Graphite

/// The guest's GrafPorts and the calls that open, switch and change them. A port's record and its two
/// region handles in guest memory are the truth, since programs read and write the fields themselves;
/// each call reads the record, changes it as Mac OS 9.2.2 did (Graphite's ReferenceTests/Retro68,
/// GrafPortCapture.c) and writes it back. Graphite `Port`s mirror them for the services that take one.
struct GuestPorts {
    /// The current port's address; 0 before any port is opened.
    private(set) var current: UInt32 = 0
    private var ports: [UInt32: Port] = [:]
    /// The ports with a picture open (OpenPicture).
    var picturePorts: [UInt32: OpenPicture] = [:]

    /// A picture being made: its handle, and the pixels that take the port's drawing until ClosePicture.
    struct OpenPicture {
        var handle: UInt32
        var pixels: PixelBuffer
    }
    /// Color ports keep their patterns here, since their records hold pixel pattern handles.
    private var colorPatterns: [UInt32: (pen: Pattern, back: Pattern, fill: Pattern)] = [:]

    /// The current graphics device, as GetGWorld says it (0 until a program asks), the main device's handle,
    /// and the device each world made for itself, or was given.
    var currentDevice: UInt32 = 0
    var mainDevice: UInt32 = 0
    var worldDevices: [UInt32: UInt32] = [:]
    /// GetPixelsState for each pixel map: locked (bit 7) and purgeable (bit 6).
    var pixelStates: [UInt32: UInt32] = [:]

    /// The Graphite port for the current guest port.
    var currentPort: Port? { ports[current] }

    static let symbols: Set<String> = [
        "SetPort", "GetPort", "OpenPort", "InitPort", "ClosePort", "SetOrigin", "PortSize", "MovePortTo",
        "SetPortBits", "ClipRect", "SetClip", "GetClip", "LocalToGlobal", "GlobalToLocal",
        "MoveTo", "Move", "GetPen", "HidePen", "ShowPen", "PenSize", "PenMode", "PenPat", "PenNormal",
        "GetPenState", "SetPenState", "TextFont", "TextFace", "TextMode", "TextSize", "SpaceExtra",
        "ForeColor", "BackColor", "BackPat", "GetForeColor", "GetBackColor",
        "RGBForeColor", "RGBBackColor", "OpColor",
    ]

    /// The constants ForeColor and BackColor take.
    private static let oldColors: [Int32] = [33, 30, 205, 341, 409, 273, 137, 69]

    /// The old color an RGBColor in guest memory is exactly, if any.
    private static func oldColor(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> Int32? {
        let bytes = try heap.memory.read(address, count: 6)
        func part(_ offset: Int) -> UInt16 { GuestPortCodec.word(bytes, offset) }
        let color = RGBColor(red: part(0), green: part(2), blue: part(4))
        return oldColors.first { RGBColor(classic: $0) == color }
    }

    private static let wide = Rect(top: -32767, left: -32767, bottom: 32767, right: 32767)

    private static func newRecord() -> GrafPortRecord {
        GrafPortRecord(baseAddress: GuestQuickDrawGlobals.screenAddress,
                       rowBytes: UInt16(GuestQuickDrawGlobals.screenRowBytes),
                       bounds: GuestQuickDrawGlobals.screenBounds)
    }

    /// A port whose memory is gone; if it was current, there is no current port.
    mutating func forget(_ address: UInt32) {
        ports[address] = nil
        colorPatterns[address] = nil
        if current == address { current = 0 }
    }

    /// Draws with the current port, then writes back what drawing changed (the pen's location). The port is
    /// read from its record each time, regions included, since the window calls and the program both
    /// change them. Its pixels are the screen's, or other 1-bit or 32-bit memory's. Returns false when there is no
    /// current port or its pixels can't be drawn into.
    mutating func draw(on screen: PixelBuffer, heap: inout GuestHeap, into address: UInt32? = nil,
                       _ body: (Port) -> Void) throws(MacError) -> Bool {
        let target = address ?? current
        guard target != 0 else { return false }
        var record = try record(at: target, heap)
        guard let bitmap = try GuestBitmap(base: record.baseAddress, rowBytes: record.rowBytes,
                                           bounds: record.bounds,
                                           depth: try GuestPortCodec.depth(of: target, heap),
                                           table: try GuestPortCodec.portTable(of: target, heap),
                                           screen: screen, heap) else { return false }
        let port = try mirror(target, record, heap)
        port.pixels = bitmap.pixels
        port.apply(record)
        if record.visibleRegion != 0 {
            port.visibleRegion = try GuestRegionManager.load(record.visibleRegion, &heap)
        }
        if record.clipRegion != 0 {
            port.clipRegion = try GuestRegionManager.load(record.clipRegion, &heap)
        }
        // A picture being recorded takes the drawing: none of it reaches the port's pixels.
        // It is drawn where the picture's frame is, whatever of the port shows.
        if let picture = picturePorts[target] {
            port.pixels = picture.pixels
            port.visibleRegion = Region(rect: picture.pixels.bounds)
        }
        let bits = (record.baseAddress, record.rowBytes, record.bounds)
        body(port)
        port.store(in: &record)
        // The port's own pixels are where they were, whatever took the drawing.
        (record.baseAddress, record.rowBytes, record.bounds) = bits
        // The mirror must not keep pixels that were only a copy.
        port.pixels = nil
        try bitmap.store(&heap)
        try GuestPortCodec.write(record, at: target, &heap)
        return true
    }

    /// SetPort for a port made by another call (SetGWorld). Nil changes nothing.
    mutating func setPort(_ address: UInt32, heap: inout GuestHeap, thePort: UInt32?) throws(MacError) {
        guard address != 0 else { return }
        try select(address, try record(at: address, heap), &heap, thePort: thePort)
    }

    /// Returns false for a symbol this doesn't serve, and for a call that needs a current port when there
    /// is none. `thePort` is the address of QuickDraw's thePort global, once InitGraf has given it.
    mutating func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                           thePort: UInt32?) -> Bool {
        guard Self.symbols.contains(symbol) else { return false }
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
        let needsPort = !["SetPort", "GetPort", "OpenPort", "InitPort", "ClosePort"].contains(symbol)
        if needsPort, current == 0 { return false }
        // A color that isn't one of the old ones has no RGB here.
        let isColor = (try? GuestPortCodec.isColor(current, heap)) ?? false
        if !isColor, symbol == "GetForeColor" || symbol == "GetBackColor", let record = try? record(at: current, heap),
           RGBColor(classic: symbol == "GetForeColor" ? record.foreColor : record.backColor) == nil { return false }
        // Nor is any other RGB matched to one.
        if !isColor, symbol == "RGBForeColor" || symbol == "RGBBackColor",
           (try? heap.memory.read(a[0], count: 6)) != nil, (try? Self.oldColor(at: a[0], heap)) == .some(nil) {
            return false
        }
        heap.memory.clearFault()
        do throws(MacError) {
            try perform(symbol, a, &heap, thePort: thePort)
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
        }
        return true
    }

    private mutating func perform(_ symbol: String, _ a: [UInt32], _ heap: inout GuestHeap,
                                  thePort: UInt32?) throws(MacError) {
        func int16(_ value: UInt32) -> Int16 { Int16(truncatingIfNeeded: value) }
        switch symbol {
        case "GetPort":
            try heap.memory.write(Self.long(current), at: a[0])
        case "SetPort":
            // SetPort(0) changed nothing.
            guard a[0] != 0 else { return }
            try select(a[0], try record(at: a[0], heap), &heap, thePort: thePort)
        case "OpenPort", "InitPort":
            var record = Self.newRecord()
            if symbol == "OpenPort" {
                record.visibleRegion = heap.newHandle(size: 10, clear: false)
                record.clipRegion = heap.newHandle(size: 10, clear: false)
                guard record.visibleRegion != 0, record.clipRegion != 0 else { throw .memoryFull }
            } else {
                let old = try self.record(at: a[0], heap)
                (record.visibleRegion, record.clipRegion) = (old.visibleRegion, old.clipRegion)
            }
            try GuestRegionManager.store(Region(rect: record.bounds), in: record.visibleRegion, &heap)
            try GuestRegionManager.store(Region(rect: Self.wide), in: record.clipRegion, &heap)
            try heap.memory.write(record.bytes, at: a[0])
            try select(a[0], record, &heap, thePort: thePort)
        case "ClosePort":
            let record = try self.record(at: a[0], heap)
            heap.disposeHandle(record.visibleRegion)
            heap.disposeHandle(record.clipRegion)
            // A closed port that was current stayed current.
            if a[0] != current { ports[a[0]] = nil }
        case "LocalToGlobal", "GlobalToLocal":
            let port = try mirror(current, record(at: current, heap), heap)
            let point = try Self.point(at: a[0], heap)
            let result = symbol == "LocalToGlobal" ? port.localToGlobal(point) : port.globalToLocal(point)
            try heap.memory.write(Self.words(result.v, result.h), at: a[0])
        case "GetClip":
            let record = try record(at: current, heap)
            try GuestRegionManager.store(try GuestRegionManager.load(record.clipRegion, &heap), in: a[0], &heap)
        case "SetClip":
            let record = try record(at: current, heap)
            let region = try GuestRegionManager.load(a[0], &heap)
            try GuestRegionManager.store(region, in: record.clipRegion, &heap)
            ports[current]?.clipRegion = region
        case "ClipRect":
            let record = try record(at: current, heap)
            let region = Region(rect: try Self.rect(at: a[0], heap))
            try GuestRegionManager.store(region, in: record.clipRegion, &heap)
            ports[current]?.clipRegion = region
        case "GetPen":
            let location = try record(at: current, heap).pen.location
            try heap.memory.write(Self.words(location.v, location.h), at: a[0])
        case "GetForeColor", "GetBackColor":
            // The RGB of the old color ForeColor or BackColor set; dispatch refuses any other.
            let record = try record(at: current, heap)
            let constant = symbol == "GetForeColor" ? record.foreColor : record.backColor
            var color = RGBColor(classic: constant) ?? .black
            // A color port holds the RGB itself.
            if try GuestPortCodec.isColor(current, heap) {
                color = try Self.rgb(at: current &+ (symbol == "GetForeColor" ? 36 : 42), heap)
            }
            try heap.memory.write([color.red, color.green, color.blue].flatMap {
                [UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0)]
            }, at: a[0])
        case "GetPenState":
            // PenState: pnLoc, pnSize, pnMode, pnPat.
            let pen = try record(at: current, heap).pen
            let bytes = Self.words(pen.location.v, pen.location.h) + Self.words(pen.size.v, pen.size.h)
                + Self.words(pen.mode.rawValue) + pen.pattern.rows
            try heap.memory.write(bytes, at: a[0])
        default:
            var record = try record(at: current, heap)
            let port = try mirror(current, record, heap)
            switch symbol {
            case "SetOrigin":
                var visible = try GuestRegionManager.load(record.visibleRegion, &heap)
                visible = visible.offsetBy(dh: int16(a[0]) &- port.portRect.left, dv: int16(a[1]) &- port.portRect.top)
                try GuestRegionManager.store(visible, in: record.visibleRegion, &heap)
                port.setOrigin(h: int16(a[0]), v: int16(a[1]))
            case "PortSize": port.resize(width: int16(a[0]), height: int16(a[1]))
            case "MovePortTo": port.move(toGlobalLeft: int16(a[0]), top: int16(a[1]))
            case "SetPortBits":
                // BitMap: baseAddr, rowBytes, bounds.
                let bytes = try heap.memory.read(a[0], count: 14)
                record.baseAddress = bytes[0 ..< 4].reduce(0) { $0 << 8 | UInt32($1) }
                record.rowBytes = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
                port.pixelBounds = try Self.rect(at: a[0] + 6, heap)
            case "MoveTo": port.move(to: Point(v: int16(a[1]), h: int16(a[0])))
            case "Move": port.move(dh: int16(a[0]), dv: int16(a[1]))
            case "HidePen": port.hidePen()
            case "ShowPen": port.showPen()
            case "PenSize": port.pen.size = Point(v: int16(a[1]), h: int16(a[0]))
            case "PenMode": port.pen.mode = TransferMode(rawValue: int16(a[0]))
            case "PenPat": port.pen.pattern = Pattern(try heap.memory.read(a[0], count: 8))
            case "PenNormal": port.pen = PenState(location: port.pen.location, visibility: port.pen.visibility)
            case "SetPenState":
                let bytes = try heap.memory.read(a[0], count: 18)
                port.pen.location = try Self.point(at: a[0], heap)
                port.pen.size = try Self.point(at: a[0] + 4, heap)
                port.pen.mode = TransferMode(rawValue: Int16(bitPattern: UInt16(bytes[8]) << 8 | UInt16(bytes[9])))
                port.pen.pattern = Pattern(bytes[10 ..< 18])
            case "TextFont": port.text.font = int16(a[0])
            case "TextFace": port.text.face = UInt8(truncatingIfNeeded: a[0])
            case "TextMode": port.text.mode = TransferMode(rawValue: int16(a[0]))
            case "TextSize": port.text.size = int16(a[0])
            case "SpaceExtra": port.text.spaceExtra = Fixed(rawValue: Int32(bitPattern: a[0]))
            case "OpColor":
                // OpColor(color): what the arithmetic modes blend with and pin to. The color is kept with
                // the port here, not in the guest's grafVars, which nothing reads. An old port has none.
                let color: RGBColor? = try Self.rgb(at: a[0], heap)
                if let color, try GuestPortCodec.isColor(current, heap) { port.opColor = color }
            case "RGBForeColor", "RGBBackColor", "ForeColor", "BackColor":
                let foreground = symbol == "RGBForeColor" || symbol == "ForeColor"
                if try GuestPortCodec.isColor(current, heap) {
                    // A color port holds the RGB, and the pixel value that is nearest to it.
                    let color = symbol.hasPrefix("RGB") ? try Self.rgb(at: a[0], heap)
                        : RGBColor(classic: Int32(bitPattern: a[0]))
                    if let color {
                        try heap.memory.write([color.red, color.green, color.blue].flatMap { Self.words(Int16(bitPattern: $0)) },
                                              at: current &+ (foreground ? 36 : 42))
                        let value = Int32(bitPattern: try Self.pixelValue(of: color, in: current, heap))
                        if foreground { record.foreColor = value } else { record.backColor = value }
                    }
                } else if symbol.hasPrefix("RGB") {
                    let old = try Self.oldColor(at: a[0], heap)
                    if foreground { record.foreColor = old ?? record.foreColor } else { record.backColor = old ?? record.backColor }
                } else if foreground {
                    record.foreColor = Int32(bitPattern: a[0])
                } else {
                    record.backColor = Int32(bitPattern: a[0])
                }
            default: port.backPattern = Pattern(try heap.memory.read(a[0], count: 8)) // BackPat
            }
            port.store(in: &record)
            port.apply(record)
            try applyColors(to: port, at: current, heap)
            if try GuestPortCodec.isColor(current, heap) {
                colorPatterns[current] = (record.pen.pattern, record.backPattern, record.fillPattern)
            }
            try GuestPortCodec.write(record, at: current, &heap)
        }
    }

    private func record(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> GrafPortRecord {
        var record = try GuestPortCodec.read(address, heap)
        if let patterns = colorPatterns[address] {
            (record.pen.pattern, record.backPattern, record.fillPattern) = patterns
        }
        return record
    }

    /// The Graphite port for the record at an address, brought up to date with it.
    private mutating func mirror(_ address: UInt32, _ record: GrafPortRecord,
                                 _ heap: GuestHeap) throws(MacError) -> Port {
        let port = ports[address] ?? Port(portRect: record.portRect)
        ports[address] = port
        port.apply(record)
        try applyColors(to: port, at: address, heap)
        return port
    }

    /// A color port's colors are its RGB, not the record's pixel values, which `apply` reads as old colors.
    private func applyColors(to port: Port, at address: UInt32, _ heap: GuestHeap) throws(MacError) {
        guard try GuestPortCodec.isColor(address, heap) else { return }
        port.foreColor = try Self.rgb(at: address &+ 36, heap)
        port.backColor = try Self.rgb(at: address &+ 42, heap)
    }

    private static func rgb(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> RGBColor {
        let bytes = try heap.memory.read(address, count: 6)
        return RGBColor(red: GuestPortCodec.word(bytes, 0), green: GuestPortCodec.word(bytes, 2),
                        blue: GuestPortCodec.word(bytes, 4))
    }

    /// The pixel value of a color in a color port's pixels: its table's nearest entry, or the RGB itself.
    private static func pixelValue(of color: RGBColor, in port: UInt32, _ heap: GuestHeap) throws(MacError) -> UInt32 {
        let depth = try GuestPortCodec.depth(of: port, heap)
        guard let format = PixelFormat(depth: Int(depth)) else { return 0 }
        let sample = PixelBuffer(bounds: Rect(top: 0, left: 0, bottom: 1, right: 1), format: format,
                                 colorTable: try GuestPortCodec.portTable(of: port, heap))
        sample.alphaByte = 0
        return sample.value(for: color)
    }

    private mutating func select(_ address: UInt32, _ record: GrafPortRecord, _ heap: inout GuestHeap,
                                 thePort: UInt32?) throws(MacError) {
        let port = try mirror(address, record, heap)
        // A port the guest made by hand may have no regions yet.
        if record.visibleRegion != 0, let visible = try? GuestRegionManager.load(record.visibleRegion, &heap) {
            port.visibleRegion = visible
        }
        if record.clipRegion != 0, let clip = try? GuestRegionManager.load(record.clipRegion, &heap) {
            port.clipRegion = clip
        }
        current = address
        if let thePort { try heap.memory.write(Self.long(address), at: thePort) }
    }

    private static func long(_ value: UInt32) -> [UInt8] {
        [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
    }

    private static func words(_ values: Int16...) -> [UInt8] {
        values.flatMap { [UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0)] }
    }

    private static func point(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> Point {
        let bytes = try heap.memory.read(address, count: 4)
        return Point(v: Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1])),
                     h: Int16(bitPattern: UInt16(bytes[2]) << 8 | UInt16(bytes[3])))
    }

    private static func rect(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> Rect {
        let topLeft = try point(at: address, heap), bottomRight = try point(at: address + 4, heap)
        return Rect(top: topLeft.v, left: topLeft.h, bottom: bottomRight.v, right: bottomRight.h)
    }
}
