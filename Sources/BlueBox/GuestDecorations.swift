import CMORA
import Graphite

/// The calls that draw a window's trimmings: the grow box, which the window draws, and icons, drawn centered in
/// their rectangle whatever the alignment, as the alignments haven't been compared with Mac OS 9.2.2.
enum GuestDecorations {
    static let symbols: Set<String> = ["DrawGrowIcon", "PlotIconID"]

    /// The icon families a program's resources hold.
    private static let iconTypes: [FourCharCode] = ["ICN#", "ics#", "icm#", "icl4", "icl8", "ics4", "ics8"]

    /// Returns false for a window this didn't make, and an icon the resources don't hold.
    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, windows: GuestWindows,
                         heap: inout GuestHeap, resources: ResourceChain, ports: inout GuestPorts,
                         screen: PixelBuffer) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(4)) }
        if symbol == "DrawGrowIcon" {
            heap.memory.clearFault()
            do throws(MacError) {
                return try windows.drawGrowIcon(a[0], heap)
            } catch {
                // A refused access is the runner's fault to report.
                heap.keepMemoryFault()
                return true
            }
        }
        // PlotIconID(theRect, align, transform, theResID).
        let id = Int16(truncatingIfNeeded: a[3])
        var members: [FourCharCode: [UInt8]] = [:]
        for type in iconTypes {
            if let bytes = (try? resources.get(type: type, id: id))?.bytes { members[type] = bytes }
        }
        guard !members.isEmpty else { return false }
        heap.memory.clearFault()
        do throws(MacError) {
            let bytes = try heap.memory.read(a[0], count: 8)
            func value(_ index: Int) -> Int16 { Int16(bitPattern: UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1])) }
            let rect = Rect(top: value(0), left: value(2), bottom: value(4), right: value(6))
            // ttDisabled is 1.
            let isDisabled = a[2] & 1 != 0
            // The large icon if the rectangle holds one, else the small.
            let size = min(rect.width, rect.height) >= 32 ? 32 : 16
            if let image = IconFamily(members: members).image(size: size) {
                _ = try ports.draw(on: screen, heap: &heap) { port in
                    Self.plot(image, centeredIn: rect, disabled: isDisabled, in: port)
                }
            }
        } catch {
            heap.keepMemoryFault()
            return true
        }
        frame.returnGPR = 0
        return true
    }

    /// Draws an icon whose alpha is its mask, centered. A disabled one is half way to white, as a dithered gray
    /// icon looks from afar: not compared with Mac OS 9.2.2's.
    static func plot(_ image: PixelBuffer, centeredIn rect: Rect, disabled: Bool, in port: Port) {
        guard let pixels = port.pixels else { return }
        let top = rect.top &+ Int16((rect.height - image.height) / 2)
        let left = rect.left &+ Int16((rect.width - image.width) / 2)
        let area = port.drawableRegion
        for row in 0 ..< image.height {
            for column in 0 ..< image.width {
                let value = image.value(column: column, row: row)
                let alpha = Int(value >> 24)
                let point = Point(v: top &+ Int16(row), h: left &+ Int16(column))
                guard alpha > 0, area.contains(point), let existing = pixels.color(at: point) else { continue }
                var color = RGBColor(red8: UInt8(value >> 16 & 0xFF), green8: UInt8(value >> 8 & 0xFF), blue8: UInt8(value & 0xFF))
                func mix(_ a: UInt16, _ b: UInt16, _ weight: Int) -> UInt16 {
                    UInt16((Int(a) * weight + Int(b) * (255 - weight)) / 255)
                }
                if disabled {
                    color = RGBColor(red: mix(color.red, 0xFFFF, 128), green: mix(color.green, 0xFFFF, 128),
                                     blue: mix(color.blue, 0xFFFF, 128))
                }
                pixels.setColor(RGBColor(red: mix(color.red, existing.red, alpha), green: mix(color.green, existing.green, alpha),
                                         blue: mix(color.blue, existing.blue, alpha)), at: point)
            }
        }
    }
}
