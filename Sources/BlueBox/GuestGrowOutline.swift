import CMORA
import Graphite

/// While GrowWindow follows the mouse the content's new size is shown as a dotted outline, as the window
/// manager showed the frame it was dragging: every other pixel of a one-pixel rectangle inverted, put back by
/// inverting it again. Mac OS 9.2.2's outline wasn't captured, so this is the classic look, not a measured one.
extension ToolboxRuntime {
    /// Follows the mouse until the button is released, outlining the size GrowWindow would give.
    mutating func trackGrowOutline(frame: MORAInvocationFrame, heap: GuestHeap) {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
        let start = Point(v: Int16(truncatingIfNeeded: a[1] >> 16), h: Int16(truncatingIfNeeded: a[1]))
        guard let content = windows?.content(of: a[0]), let bytes = try? heap.memory.read(a[2], count: 8),
              let pixels = screen else {
            while input.buttonDown, let more = waitForInput() { for event in more { receive(event) } }
            return
        }
        func value(_ index: Int) -> Int16 { Int16(bitPattern: UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1])) }
        let limit = Rect(top: value(0), left: value(2), bottom: value(4), right: value(6))
        let screenBounds = GuestQuickDrawGlobals.screenBounds
        var drawn: Rect?
        func update() {
            let end = Point(v: min(input.mouse.v, screenBounds.bottom - 1), h: min(input.mouse.h, screenBounds.right - 1))
            let (width, height) = GuestWindows.grownSize(of: content, from: start, to: end, limit: limit)
            let outline = Rect(top: content.top, left: content.left,
                               bottom: content.top &+ Int16(clamping: height), right: content.left &+ Int16(clamping: width))
            guard outline != drawn else { return }
            if let drawn { Self.invertOutline(drawn, in: pixels) }
            Self.invertOutline(outline, in: pixels)
            drawn = outline
        }
        update()
        while input.buttonDown, let more = waitForInput() {
            for event in more { receive(event) }
            update()
        }
        if let drawn { Self.invertOutline(drawn, in: pixels) }
    }

    /// Inverts every other pixel of the rectangle's one-pixel border, those inside the pixels.
    static func invertOutline(_ rect: Rect, in pixels: PixelBuffer) {
        let mask: UInt32
        switch pixels.format.depth {
        case 32: mask = 0x00FF_FFFF
        case 16: mask = 0x7FFF
        case let depth: mask = (1 << UInt32(depth)) - 1
        }
        func flip(_ v: Int16, _ h: Int16) {
            guard (Int(v) + Int(h)) & 1 == 0, let value = pixels.value(at: Point(v: v, h: h)) else { return }
            pixels.setValue(value ^ mask, at: Point(v: v, h: h))
        }
        guard !rect.isEmpty else { return }
        for h in rect.left ..< rect.right { flip(rect.top, h); flip(rect.bottom - 1, h) }
        for v in (rect.top &+ 1) ..< (rect.bottom &- 1) where rect.bottom &- 1 > rect.top &+ 1 {
            flip(v, rect.left); flip(v, rect.right - 1)
        }
    }
}
