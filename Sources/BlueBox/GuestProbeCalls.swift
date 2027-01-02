import CMORA
import Graphite

/// The rest of the QuickDraw calls the capture probes make: the other shapes, polygons, mapping, copies,
/// the utilities and the graphics world accessors. Graphite does the arithmetic and drawing.
struct GuestProbeCalls {
    /// What QDError returns: the last error one of these calls or NewGWorld left.
    var error: Int16 = 0
    private var polygons: [UInt32: UInt32] = [:]

    private static let verbs = ["Frame", "Paint", "Erase", "Invert", "Fill"]
    private static let shapeSymbols = Set(verbs.flatMap { verb in
        ["RoundRect", "Arc", "Poly"].map { verb + $0 }
    }).union(["FillRect", "FillOval", "FillRgn"])
        .union(["Rect", "Oval", "Rgn", "RoundRect", "Arc", "Poly"].map { "FillC" + $0 })

    /// The colors of the pixel patterns GetPixPat made, by their handles.
    var pixelPatterns: [UInt32: Pattern] = [:]

    static let symbols = shapeSymbols.union([
        "DisposePixPat", "OpenPoly", "ClosePoly", "KillPoly", "OffsetPoly", "ScalePt", "MapPt", "MapRect", "MapRgn", "MapPoly",
        "BitMapToRegion", "ScrollRect", "CopyMask", "CharExtra", "QDError", "Random", "StuffHex", "PtToAngle",
        "SlopeFromAngle", "AngleFromSlope", "Fix2SmallFract", "SmallFract2Fix", "RGB2CMY", "CMY2RGB",
        "RGB2HSL", "HSL2RGB", "RGB2HSV", "HSV2RGB", "GetPixel", "GetCPixel", "SetCPixel",
        "GetPixBaseAddr", "GetPixelsState", "SetPixelsState", "AllowPurgePixels", "NoPurgePixels",
        "PixMap32Bit", "QDDone", "OffscreenVersion",
    ])

    /// Returns false for a call that needs a port when none can be drawn into.
    mutating func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                           ports: inout GuestPorts, screen: PixelBuffer, globals: UInt32?,
                           highlight: RGBColor? = nil) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(6)) }
        heap.memory.clearFault()
        do throws(MacError) {
            if Self.shapeSymbols.contains(symbol) { return try shape(symbol, a, &heap, &ports, screen, highlight) }
            return try perform(symbol, a, &frame, &heap, &ports, screen, globals)
        } catch {
            heap.keepMemoryFault()
            return true
        }
    }

    private mutating func perform(_ symbol: String, _ a: [UInt32], _ frame: inout MORAInvocationFrame,
                                  _ heap: inout GuestHeap, _ ports: inout GuestPorts, _ screen: PixelBuffer,
                                  _ globals: UInt32?) throws(MacError) -> Bool {
        func int16(_ index: Int) -> Int16 { Int16(truncatingIfNeeded: a[index]) }
        if Self.shapeSymbols.contains(symbol) { return try shape(symbol, a, &heap, &ports, screen, nil) }
        switch symbol {
        case "QDError": frame.returnGPR = UInt32(bitPattern: Int32(error))
        case "DisposePixPat":
            guard pixelPatterns.removeValue(forKey: a[0]) != nil else { return false }
            heap.disposeHandle(a[0])
        case "OpenPoly":
            let handle = heap.newHandle(size: 10, clear: true)
            guard handle != 0 else { throw .memoryFull }
            try store(Polygon(points: []), in: handle, &heap)
            polygons[ports.current] = handle
            guard try ports.draw(on: screen, heap: &heap, { $0.beginPolygon() }) else { return false }
            // polySave, at offset 100 of either kind of port.
            try heap.memory.write(GuestPortCodec.bytes(handle), at: ports.current &+ 100)
            frame.returnGPR = handle
        case "ClosePoly":
            var polygon: Polygon?
            guard try ports.draw(on: screen, heap: &heap, { polygon = $0.endPolygon() }) else { return false }
            try heap.memory.write(GuestPortCodec.bytes(UInt32(0)), at: ports.current &+ 100)
            if let polygon, let handle = polygons.removeValue(forKey: ports.current) {
                try store(polygon, in: handle, &heap)
            }
        case "KillPoly": heap.disposeHandle(a[0])
        case "OffsetPoly":
            let offset = Point(v: int16(2), h: int16(1))
            try store(Polygon(points: try polygon(a[0], &heap).points.map { $0 + offset }), in: a[0], &heap)
        case "ScalePt", "MapPt":
            let (from, to) = (try rect(a[1], heap), try rect(a[2], heap))
            let point = GuestPortCodec.point(try heap.memory.read(a[0], count: 4), 0)
            let result = symbol == "MapPt" ? point.mapped(from: from, to: to) : point.scaled(from: from, to: to)
            try heap.memory.write(GuestPortCodec.bytes(result), at: a[0])
        case "MapRect":
            let result = try rect(a[0], heap).mapped(from: rect(a[1], heap), to: rect(a[2], heap))
            try heap.memory.write(GuestPortCodec.bytes(result), at: a[0])
        case "MapRgn":
            let region = try GuestRegionManager.load(a[0], &heap)
            try GuestRegionManager.store(region.mapped(from: rect(a[1], heap), to: rect(a[2], heap)), in: a[0], &heap)
        case "MapPoly":
            let mapped = try polygon(a[0], &heap).mapped(from: rect(a[1], heap), to: rect(a[2], heap))
            try store(mapped, in: a[0], &heap)
        case "ScrollRect":
            // ScrollRect(rect, dh, dv, updateRgn)
            let area = try rect(a[0], heap)
            var update = Region()
            guard try ports.draw(on: screen, heap: &heap, { update = $0.scroll(area, dh: int16(1), dv: int16(2)) })
            else { return false }
            try GuestRegionManager.store(update, in: a[3], &heap)
        case "CharExtra":
            // A color port's chExtra isn't kept in its record here.
            guard try ports.draw(on: screen, heap: &heap, { $0.text.characterExtra = Fixed(rawValue: Int32(bitPattern: a[0])) })
            else { return false }
        case "Random":
            guard let globals else { return false }
            var random = QuickDrawRandom(seed: try heap.memory.load32(globals))
            frame.returnGPR = UInt32(bitPattern: Int32(random.next()))
            try heap.memory.write(GuestPortCodec.bytes(random.seed), at: globals)
        case "StuffHex":
            let count = Int(try heap.memory.read(a[1], count: 1)[0])
            let bytes = stuffHex(count == 0 ? [] : try heap.memory.read(a[1] &+ 1, count: count))
            if !bytes.isEmpty { try heap.memory.write(bytes, at: a[0]) }
        case "PtToAngle":
            // PtToAngle(rect, point by value, angle)
            let point = Point(v: Int16(truncatingIfNeeded: a[1] >> 16), h: int16(1))
            let angle = try rect(a[0], heap).angle(to: point)
            try heap.memory.write(GuestPortCodec.bytes(UInt16(bitPattern: angle)), at: a[2])
        case "SlopeFromAngle":
            frame.returnGPR = UInt32(bitPattern: slope(fromAngle: Int16(truncatingIfNeeded: a[0])))
        case "AngleFromSlope":
            frame.returnGPR = UInt32(UInt16(bitPattern: angle(fromSlope: Int32(bitPattern: a[0]))))
        case "Fix2SmallFract": frame.returnGPR = UInt32(smallFract(fixed: Int32(bitPattern: a[0])))
        case "SmallFract2Fix": frame.returnGPR = a[0] & 0xFFFF
        case "RGB2CMY", "CMY2RGB", "RGB2HSL", "HSL2RGB", "RGB2HSV", "HSV2RGB":
            let bytes = try heap.memory.read(a[0], count: 6)
            let (x, y, z) = (GuestPortCodec.word(bytes, 0), GuestPortCodec.word(bytes, 2), GuestPortCodec.word(bytes, 4))
            let rgb = RGBColor(red: x, green: y, blue: z)
            let out: [UInt16]
            switch symbol {
            case "RGB2CMY": let c = rgb.cmy; out = [c.cyan, c.magenta, c.yellow]
            case "RGB2HSL": let c = rgb.hsl; out = [c.hue, c.saturation, c.lightness]
            case "RGB2HSV": let c = rgb.hsv; out = [c.hue, c.saturation, c.value]
            default:
                let c = switch symbol {
                case "CMY2RGB": RGBColor(CMYColor(cyan: x, magenta: y, yellow: z))
                case "HSL2RGB": RGBColor(HSLColor(hue: x, saturation: y, lightness: z))
                default: RGBColor(HSVColor(hue: x, saturation: y, value: z))
                }
                out = [c.red, c.green, c.blue]
            }
            try heap.memory.write(out.flatMap { GuestPortCodec.bytes($0) }, at: a[1])
        case "GetPixel":
            // GetPixel(h, v)
            let point = Point(v: int16(1), h: int16(0))
            var isBlack = false
            guard try ports.draw(on: screen, heap: &heap, { port in
                guard let pixels = port.pixels, let value = pixels.value(at: point) else { return }
                isBlack = pixels.format.isIndexed ? value != 0 : value & 0x00FF_FFFF == 0
            }) else { return false }
            frame.returnGPR = isBlack ? 1 : 0
        case "GetCPixel":
            let point = Point(v: int16(1), h: int16(0))
            var color: RGBColor?
            guard try ports.draw(on: screen, heap: &heap, { color = $0.pixels?.color(at: point) }), let color
            else { return false }
            try heap.memory.write([color.red, color.green, color.blue].flatMap { GuestPortCodec.bytes($0) }, at: a[2])
        case "SetCPixel":
            let bytes = try heap.memory.read(a[2], count: 6)
            let color = RGBColor(red: GuestPortCodec.word(bytes, 0), green: GuestPortCodec.word(bytes, 2),
                                 blue: GuestPortCodec.word(bytes, 4))
            let area = Rect(top: int16(1), left: int16(0), bottom: int16(1) &+ 1, right: int16(0) &+ 1)
            guard try ports.draw(on: screen, heap: &heap, { port in
                let old = port.foreColor
                port.foreColor = color
                port.perform(.fill(.black), rect: area)
                port.foreColor = old
            }) else { return false }
        case "CopyMask":
            return try copyMask(a, &frame, &heap, &ports, screen)
        case "BitMapToRegion":
            // BitMapToRegion(region, bitMap): the set pixels of a 1-bit map.
            let record = try heap.memory.read(a[1], count: 14)
            guard let bitmap = try GuestBitmap(base: GuestPortCodec.long(record, 0),
                                               rowBytes: GuestPortCodec.word(record, 4) & 0x3FFF,
                                               bounds: GuestPortCodec.rect(record, 6), depth: 1,
                                               screen: screen, heap) else { return false }
            let bounds = bitmap.pixels.bounds
            var set: [Rect] = []
            for v in bounds.top ..< bounds.bottom {
                for h in bounds.left ..< bounds.right where bitmap.pixels.value(at: Point(v: v, h: h)) == 1 {
                    set.append(Rect(top: v, left: h, bottom: v &+ 1, right: h &+ 1))
                }
            }
            try GuestRegionManager.store(Region(unionOf: set), in: a[0], &heap)
            frame.returnGPR = 0
        case "GetPixBaseAddr": frame.returnGPR = try heap.memory.load32(try heap.memory.load32(a[0]))
        case "GetPixelsState": frame.returnGPR = ports.pixelStates[a[0]] ?? 0
        // SetPixelsState(pm, state): the locked and purgeable bits GetPixelsState gave.
        case "SetPixelsState": ports.pixelStates[a[0]] = a[1] & 0xC0
        case "AllowPurgePixels": ports.pixelStates[a[0], default: 0] |= 1 << 6
        case "NoPurgePixels": ports.pixelStates[a[0], default: 0] &= ~(1 << 6)
        case "PixMap32Bit": frame.returnGPR = 0
        case "QDDone": frame.returnGPR = 1
        default: frame.returnGPR = 336 // OffscreenVersion, as Mac OS 9.2.2 answered.
        }
        return true
    }

    /// Frame, Paint, Erase, Invert and Fill of round rectangles, arcs and polygons, and the other Fills.
    private func shape(_ symbol: String, _ a: [UInt32], _ heap: inout GuestHeap, _ ports: inout GuestPorts,
                       _ screen: PixelBuffer, _ highlight: RGBColor?) throws(MacError) -> Bool {
        func int16(_ index: Int) -> Int16 { Int16(truncatingIfNeeded: a[index]) }
        guard let verb = Self.verbs.first(where: { symbol.hasPrefix($0) }) else { return false }
        // FillCRect and the others take a PixPatHandle where FillRect takes a pattern.
        let takesPixelPattern = symbol.hasPrefix("FillC")
        let kind = String(symbol.dropFirst(verb.count + (takesPixelPattern ? 1 : 0)))
        let extras = kind == "RoundRect" || kind == "Arc" ? 2 : 0
        let operation: ShapeOperation = switch verb {
        case "Frame": .frame
        case "Paint": .paint
        case "Erase": .erase
        case "Invert": .invert
        // A pixel pattern is one GetPixPat made, or another's record, of which only the rows of bits are read.
        default: .fill(try pattern(a[1 + extras], isPixelPattern: takesPixelPattern, heap))
        }
        let box = kind == "Poly" || kind == "Rgn" ? .zero : try rect(a[0], heap)
        let outline = kind == "Poly" ? try polygon(a[0], &heap) : Polygon(points: [])
        let region = kind == "Rgn" ? try GuestRegionManager.load(a[0], &heap) : Region()
        return try ports.draw(on: screen, heap: &heap) { port in
            // With the highlight bit of HiliteMode clear, inverting swaps the background and the highlight.
            if operation == .invert, let highlight, kind == "RoundRect" || kind == "Arc" {
                GuestDrawing.highlight(within: box, as: highlight, in: port) {
                    if kind == "RoundRect" {
                        port.perform(operation, roundRect: box, ovalWidth: int16(1), ovalHeight: int16(2))
                    } else {
                        port.perform(operation, arc: box, startAngle: int16(1), arcAngle: int16(2))
                    }
                }
                return
            }
            switch kind {
            case "Rect": port.perform(operation, rect: box)
            case "Oval": port.perform(operation, oval: box)
            case "Rgn": port.perform(operation, region: region)
            case "Poly": port.perform(operation, polygon: outline)
            case "RoundRect": port.perform(operation, roundRect: box, ovalWidth: int16(1), ovalHeight: int16(2))
            default: port.perform(operation, arc: box, startAngle: int16(1), arcAngle: int16(2))
            }
        }
    }

    private func pattern(_ argument: UInt32, isPixelPattern: Bool, _ heap: GuestHeap) throws(MacError) -> Pattern {
        guard isPixelPattern else { return Pattern(try heap.memory.read(argument, count: 8)) }
        if let pattern = pixelPatterns[argument] { return pattern }
        return Pattern(try heap.memory.read(try heap.memory.load32(argument) &+ 20, count: 8))
    }

    /// CopyMask(srcBits, maskBits, dstBits, srcRect, maskRect, dstRect).
    private func copyMask(_ a: [UInt32], _ frame: inout MORAInvocationFrame, _ heap: inout GuestHeap,
                          _ ports: inout GuestPorts, _ screen: PixelBuffer) throws(MacError) -> Bool {
        func bits(_ address: UInt32, _ heap: GuestHeap) throws(MacError) -> GuestBitmap? {
            let record = try heap.memory.read(address, count: 14)
            return try GuestBitmap(base: GuestPortCodec.long(record, 0), rowBytes: GuestPortCodec.word(record, 4) & 0x3FFF,
                                   bounds: GuestPortCodec.rect(record, 6), depth: 1, screen: screen, heap)
        }
        guard let source = try bits(a[0], heap), let mask = try bits(a[1], heap),
              let target = try bits(a[2], heap) else { return false }
        let (from, through, to) = (try rect(a[3], heap), try rect(a[4], heap), try rect(a[5], heap))
        let record = try heap.memory.read(a[2], count: 14)
        if ports.current != 0,
           try GuestPortCodec.read(ports.current, heap).baseAddress == GuestPortCodec.long(record, 0) {
            return try ports.draw(on: screen, heap: &heap) { port in
                // With the pen hidden nothing is copied into the port.
                guard port.isPenVisible else { return }
                port.copyMask(from: source.pixels, mask: mask.pixels, sourceRect: from, maskRect: through,
                              destinationRect: to)
            }
        }
        Port(pixels: target.pixels).copyMask(from: source.pixels, mask: mask.pixels, sourceRect: from,
                                            maskRect: through, destinationRect: to)
        try target.store(&heap)
        return true
    }

    private func rect(_ address: UInt32, _ heap: GuestHeap) throws(MacError) -> Rect {
        GuestPortCodec.rect(try heap.memory.read(address, count: 8), 0)
    }

    private func polygon(_ handle: UInt32, _ heap: inout GuestHeap) throws(MacError) -> Polygon {
        let size = heap.handleSize(handle)
        guard heap.lastError == 0, size >= 10 else { throw .parameter }
        return try Polygon(record: try heap.memory.read(try heap.memory.load32(handle), count: Int(size)))
    }

    private func store(_ polygon: Polygon, in handle: UInt32, _ heap: inout GuestHeap) throws(MacError) {
        let record = polygon.record
        heap.setHandleSize(handle, Int32(record.count))
        guard heap.lastError == 0 else { throw .memoryFull }
        try heap.memory.write(record, at: try heap.memory.load32(handle))
    }
}
