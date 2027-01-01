import CMORA
import Graphite

/// The rectangle, shape and text drawing calls. Graphite does the arithmetic and the drawing; this reads
/// the guest's arguments and draws with its current port.
enum GuestDrawing {
    private static let rectangleCalls: Set<String> = ["SetRect", "OffsetRect", "InsetRect"]

    /// Rectangle and point calls that answer rather than change a rectangle given.
    private static let questions: Set<String> = ["EqualRect", "EmptyRect", "PtInRect", "SectRect", "UnionRect", "SetPt", "EqualPt",
                                                 "AddPt", "SubPt", "PinRect"]

    private static let shapes: [String: (operation: ShapeOperation, isOval: Bool)] = [
        "FrameRect": (.frame, false), "PaintRect": (.paint, false), "EraseRect": (.erase, false),
        "InvertRect": (.invert, false), "FrameOval": (.frame, true), "PaintOval": (.paint, true),
        "EraseOval": (.erase, true), "InvertOval": (.invert, true),
    ]

    private static let regionShapes: [String: ShapeOperation] = [
        "FrameRgn": .frame, "PaintRgn": .paint, "EraseRgn": .erase, "InvertRgn": .invert,
    ]

    static let symbols = rectangleCalls.union(questions).union(shapes.keys).union(regionShapes.keys)
        .union(["LineTo", "Line", "DrawChar", "DrawString", "DrawText"]).union(measurements)

    private static let measurements: Set<String> = ["CharWidth", "StringWidth", "TextWidth", "GetFontInfo", "MeasureText", "TruncString",
                                                    "StyledLineBreak"]

    /// Returns false for a drawing call with no port it can draw with.
    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                         ports: inout GuestPorts, screen: PixelBuffer, fonts: FontRegistry,
                         highlight: RGBColor? = nil) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(7)) }
        heap.memory.clearFault()
        do throws(MacError) {
            if rectangleCalls.contains(symbol) {
                try change(symbol, a, &heap)
                return true
            }
            if questions.contains(symbol) {
                try answer(symbol, &frame, a, &heap)
                return true
            }
            if measurements.contains(symbol) {
                return try measure(symbol, &frame, a, &heap, &ports, screen: screen, fonts: fonts)
            }
            // Arguments are read before the port is borrowed, since both go through the heap.
            let shape = shapes[symbol]
            let rect = shape == nil ? .zero : try self.rect(at: a[0], heap)
            let text = symbol == "DrawString" ? try string(at: a[0], heap)
                : symbol == "DrawText" ? try run(a, heap) : [UInt8(truncatingIfNeeded: a[0])]
            let h = Int16(truncatingIfNeeded: a[0]), v = Int16(truncatingIfNeeded: a[1])
            let regionShape = regionShapes[symbol]
            let region = regionShape == nil ? Region() : try GuestRegionManager.load(a[0], &heap)
            return try ports.draw(on: screen, heap: &heap) { port in
                switch symbol {
                case "LineTo": port.line(to: Point(v: v, h: h))
                case "Line": port.line(dh: h, dv: v)
                case "DrawChar", "DrawString", "DrawText": port.drawText(macRoman: text, fonts: fonts)
                default:
                    if let regionShape {
                        if regionShape == .invert, let highlight { Self.highlight(region, as: highlight, in: port) }
                        else { port.perform(regionShape, region: region) }
                    }
                    guard let shape else { return }
                    if shape.operation == .invert, !shape.isOval, let highlight {
                        Self.highlight(Region(rect: rect), as: highlight, in: port)
                    } else if shape.isOval {
                        port.perform(shape.operation, oval: rect)
                    } else {
                        port.perform(shape.operation, rect: rect)
                    }
                }
            }
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
            return true
        }
    }

    /// CharWidth, StringWidth, TextWidth, MeasureText and GetFontInfo, which ask about the port's text.
    private static func measure(_ symbol: String, _ frame: inout MORAInvocationFrame, _ a: [UInt32],
                                _ heap: inout GuestHeap, _ ports: inout GuestPorts, screen: PixelBuffer,
                                fonts: FontRegistry) throws(MacError) -> Bool {
        let bytes: [UInt8]
        switch symbol {
        case "CharWidth": bytes = [UInt8(truncatingIfNeeded: a[0])]
        case "StringWidth": bytes = try string(at: a[0], heap)
        // TruncString(width, theString, truncWhere).
        case "TruncString": bytes = try string(at: a[1], heap)
        case "TextWidth": bytes = try run(a, heap)
        // MeasureText(count, textAddr, charLocs).
        case "MeasureText": bytes = try run([a[1], 0, a[0]], heap)
        case "StyledLineBreak": return try lineBreak(&frame, a, &heap, &ports, screen: screen, fonts: fonts)
        default: bytes = []
        }
        var answer: [Int16] = []
        guard try ports.draw(on: screen, heap: &heap, { port in
            switch symbol {
            case "GetFontInfo":
                let info = port.fontInfo(fonts: fonts)
                answer = [info.ascent, info.descent, info.widMax, info.leading]
            case "MeasureText":
                answer = port.measureText(MacRoman.decode(bytes).unicodeScalars, fonts: fonts).map { Int16(clamping: $0) }
            default: answer = [Int16(clamping: port.textWidth(macRoman: bytes, fonts: fonts))]
            }
        }) else { return false }
        switch symbol {
        // notTruncated for a string that fits; one that doesn't isn't served.
        case "TruncString":
            guard answer[0] <= Int16(truncatingIfNeeded: a[0]) else { return false }
            frame.returnGPR = 0
        case "GetFontInfo": try heap.memory.write(words(answer), at: a[0])
        case "MeasureText": try heap.memory.write(words(answer), at: a[2])
        default: frame.returnGPR = UInt32(UInt16(bitPattern: answer[0]))
        }
        return true
    }

    /// StyledLineBreak(textPtr, textLen, textStart, textEnd, flags, textWidth, textOffset): where a line
    /// breaks in a run of the text. The width, a Fixed, is the line's on the way in and what the run leaves
    /// of it on the way out; the offset is nonzero for a line's first run, and the break's on the way out.
    private static func lineBreak(_ frame: inout MORAInvocationFrame, _ a: [UInt32], _ heap: inout GuestHeap,
                                  _ ports: inout GuestPorts, screen: PixelBuffer,
                                  fonts: FontRegistry) throws(MacError) -> Bool {
        let length = Int(Int32(bitPattern: a[1]))
        let start = Int(Int32(bitPattern: a[2])), end = Int(Int32(bitPattern: a[3]))
        guard length >= 0, start >= 0, start <= end, end <= length else { return false }
        let text = length == 0 ? [] : try heap.memory.read(a[0], count: length)
        let width = Fixed(rawValue: Int32(bitPattern: try heap.memory.load32(a[5])))
        let isFirstRun = try heap.memory.load32(a[6]) != 0
        var answer: (kind: LineBreakKind, offset: Int, remaining: Double?)?
        guard try ports.draw(on: screen, heap: &heap, { port in
            answer = port.lineBreak(text, from: start, to: end, width: width.doubleValue, isFirstRun: isFirstRun,
                                    fonts: fonts)
        }), let answer else { return false }
        try heap.memory.write(GuestPortCodec.bytes(UInt32(bitPattern: Fixed(answer.remaining ?? 0).rawValue)), at: a[5])
        try heap.memory.write(GuestPortCodec.bytes(UInt32(truncatingIfNeeded: answer.offset)), at: a[6])
        frame.returnGPR = UInt32(UInt8(bitPattern: answer.kind.rawValue))
        return true
    }

    /// The characters of DrawText's and TextWidth's buffer, first byte and count.
    private static func run(_ a: [UInt32], _ heap: GuestHeap) throws(MacError) -> [UInt8] {
        let first = Int16(truncatingIfNeeded: a[1]), count = Int16(truncatingIfNeeded: a[2])
        guard first >= 0, count > 0 else { return [] }
        return try heap.memory.read(a[0] &+ UInt32(first), count: Int(count))
    }

    /// SetRect, OffsetRect and InsetRect, which need no port.
    /// InvertRect and InvertRgn with the highlight bit of HiliteMode clear: the pixels of the port's background
    /// color become the highlight color, and the highlight color becomes the background; the rest stay.
    /// Only where drawing lands, as inverting does.
    static func highlight(_ shape: Region, as color: RGBColor, in port: Port) {
        guard let pixels = port.pixels, port.pen.visibility >= 0 else { return }
        // Colors are compared, not stored values: a pixel's high byte is whatever the host put there.
        let back = port.backColor
        for rect in shape.intersection(port.drawableRegion).rectangles {
            for v in rect.top ..< rect.bottom {
                for h in rect.left ..< rect.right {
                    let point = Point(v: v, h: h)
                    guard let existing = pixels.color(at: point) else { continue }
                    if existing == back { pixels.setColor(color, at: point) }
                    else if existing == color { pixels.setColor(back, at: point) }
                }
            }
        }
    }

    /// The same for a shape that is drawn, not made a region of, here: a round rectangle or an arc. The
    /// pixels that inverting the shape changes are the shape's.
    static func highlight(within bounds: Rect, as color: RGBColor, in port: Port, inverting invert: () -> Void) {
        guard let pixels = port.pixels, port.pen.visibility >= 0 else { return }
        let rectangles = Region(rect: bounds).intersection(port.drawableRegion).rectangles
        func points() -> [Point] {
            rectangles.flatMap { rect in
                (rect.top ..< rect.bottom).flatMap { v in (rect.left ..< rect.right).map { Point(v: v, h: $0) } }
            }
        }
        let before = points().map { pixels.color(at: $0) }
        invert()
        let back = port.backColor
        for (point, existing) in zip(points(), before) {
            guard let existing, pixels.color(at: point) != existing else { continue }
            pixels.setColor(existing == back ? color : existing == color ? back : existing, at: point)
        }
    }

    private static func change(_ symbol: String, _ a: [UInt32], _ heap: inout GuestHeap) throws(MacError) {
        func int16(_ value: UInt32) -> Int16 { Int16(truncatingIfNeeded: value) }
        let result: Rect
        switch symbol {
        case "SetRect": result = Rect(top: int16(a[2]), left: int16(a[1]), bottom: int16(a[4]), right: int16(a[3]))
        case "OffsetRect": result = try rect(at: a[0], heap).offsetBy(dh: int16(a[1]), dv: int16(a[2]))
        default: result = try rect(at: a[0], heap).insetBy(dh: int16(a[1]), dv: int16(a[2]))
        }
        try store(result, at: a[0], &heap)
    }

    /// A point passed by value has v in its high half.
    private static func answer(_ symbol: String, _ frame: inout MORAInvocationFrame, _ a: [UInt32],
                               _ heap: inout GuestHeap) throws(MacError) {
        switch symbol {
        case "EqualRect": frame.returnGPR = try rect(at: a[0], heap) == rect(at: a[1], heap) ? 1 : 0
        case "EmptyRect": frame.returnGPR = try rect(at: a[0], heap).isEmpty ? 1 : 0
        case "PtInRect":
            let point = Point(v: Int16(truncatingIfNeeded: a[0] >> 16), h: Int16(truncatingIfNeeded: a[0]))
            frame.returnGPR = try rect(at: a[1], heap).contains(point) ? 1 : 0
        case "SectRect":
            let result = try rect(at: a[0], heap).intersection(rect(at: a[1], heap))
            try store(result, at: a[2], &heap)
            frame.returnGPR = result.isEmpty ? 0 : 1
        case "PinRect":
            // PinRect(theRect, thePt): the nearest point inside, as a long with v high.
            let pinned = try rect(at: a[0], heap).pin(Point(v: Int16(truncatingIfNeeded: a[1] >> 16), h: Int16(truncatingIfNeeded: a[1])))
            frame.returnGPR = UInt32(UInt16(bitPattern: pinned.v)) << 16 | UInt32(UInt16(bitPattern: pinned.h))
        case "UnionRect":
            // UnionRect(src1, src2, dstRect): the smallest rectangle that holds both.
            try store(try rect(at: a[0], heap).union(rect(at: a[1], heap)), at: a[2], &heap)
        case "AddPt", "SubPt":
            // AddPt(srcPt, dstPt *) and SubPt: the first point, passed by value with v high, is added to
            // or taken from the second. The sums wrap.
            let bytes = try heap.memory.read(a[1], count: 4)
            let (v, h) = (Int16(truncatingIfNeeded: a[0] >> 16), Int16(truncatingIfNeeded: a[0]))
            let (oldV, oldH) = (Int16(bitPattern: GuestPortCodec.word(bytes, 0)), Int16(bitPattern: GuestPortCodec.word(bytes, 2)))
            try heap.memory.write(symbol == "AddPt" ? words([oldV &+ v, oldH &+ h]) : words([oldV &- v, oldH &- h]), at: a[1])
        case "SetPt":
            try heap.memory.write(words([Int16(truncatingIfNeeded: a[2]), Int16(truncatingIfNeeded: a[1])]), at: a[0])
        default: frame.returnGPR = a[0] == a[1] ? 1 : 0
        }
    }

    private static func words(_ values: [Int16]) -> [UInt8] {
        values.flatMap { [UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0)] }
    }

    private static func store(_ rect: Rect, at address: UInt32, _ heap: inout GuestHeap) throws(MacError) {
        try heap.memory.write(words([rect.top, rect.left, rect.bottom, rect.right]), at: address)
    }

    private static func rect(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> Rect {
        let bytes = try heap.memory.read(address, count: 8)
        let words = stride(from: 0, to: 8, by: 2).map { Int16(bitPattern: UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1])) }
        return Rect(top: words[0], left: words[1], bottom: words[2], right: words[3])
    }

    /// The bytes of a Pascal string.
    private static func string(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> [UInt8] {
        let count = Int(try heap.memory.read(address, count: 1)[0])
        return count == 0 ? [] : try heap.memory.read(address &+ 1, count: count)
    }
}
