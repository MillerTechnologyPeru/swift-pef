import CMORA
import Graphite

/// The rectangle, shape and text drawing calls. Graphite does the arithmetic and the drawing; this reads
/// the guest's arguments and draws with its current port.
enum GuestDrawing {
    private static let rectangleCalls: Set<String> = ["SetRect", "OffsetRect", "InsetRect"]

    private static let shapes: [String: (operation: ShapeOperation, isOval: Bool)] = [
        "FrameRect": (.frame, false), "PaintRect": (.paint, false), "EraseRect": (.erase, false),
        "InvertRect": (.invert, false), "FrameOval": (.frame, true), "PaintOval": (.paint, true),
        "EraseOval": (.erase, true), "InvertOval": (.invert, true),
    ]

    static let symbols = rectangleCalls.union(shapes.keys)
        .union(["LineTo", "Line", "DrawChar", "DrawString", "CharWidth", "StringWidth"])

    /// Returns false for a drawing call with no port it can draw with.
    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                         ports: inout GuestPorts, screen: PixelBuffer, fonts: FontRegistry) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(5)) }
        heap.memory.clearFault()
        do throws(MacError) {
            if rectangleCalls.contains(symbol) {
                try change(symbol, a, &heap)
                return true
            }
            if symbol == "CharWidth" || symbol == "StringWidth" {
                let bytes = symbol == "CharWidth" ? [UInt8(truncatingIfNeeded: a[0])] : try string(at: a[0], heap)
                var width = 0
                guard try ports.draw(on: screen, heap: &heap, { port in
                    width = port.textWidth(macRoman: bytes, fonts: fonts)
                }) else { return false }
                frame.returnGPR = UInt32(UInt16(bitPattern: Int16(clamping: width)))
                return true
            }
            // Arguments are read before the port is borrowed, since both go through the heap.
            let shape = shapes[symbol]
            let rect = shape == nil ? .zero : try self.rect(at: a[0], heap)
            let text = symbol == "DrawString" ? try string(at: a[0], heap) : [UInt8(truncatingIfNeeded: a[0])]
            let h = Int16(truncatingIfNeeded: a[0]), v = Int16(truncatingIfNeeded: a[1])
            return try ports.draw(on: screen, heap: &heap) { port in
                switch symbol {
                case "LineTo": port.line(to: Point(v: v, h: h))
                case "Line": port.line(dh: h, dv: v)
                case "DrawChar", "DrawString": port.drawText(macRoman: text, fonts: fonts)
                default:
                    guard let shape else { return }
                    if shape.isOval {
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

    /// SetRect, OffsetRect and InsetRect, which need no port.
    private static func change(_ symbol: String, _ a: [UInt32], _ heap: inout GuestHeap) throws(MacError) {
        func int16(_ value: UInt32) -> Int16 { Int16(truncatingIfNeeded: value) }
        let result: Rect
        switch symbol {
        case "SetRect": result = Rect(top: int16(a[2]), left: int16(a[1]), bottom: int16(a[4]), right: int16(a[3]))
        case "OffsetRect": result = try rect(at: a[0], heap).offsetBy(dh: int16(a[1]), dv: int16(a[2]))
        default: result = try rect(at: a[0], heap).insetBy(dh: int16(a[1]), dv: int16(a[2]))
        }
        let words = [result.top, result.left, result.bottom, result.right]
        try heap.memory.write(words.flatMap { [UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0)] },
                              at: a[0])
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
