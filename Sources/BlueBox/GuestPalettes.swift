import CMORA
import Graphite

/// The Palette Manager calls a program reads its window's colors with. A window made from a 'WIND' resource
/// by GetNewCWindow has the palette of the 'pltt' resource with the same ID, if there is one. The palette is
/// a record in guest memory, laid out as the resource is; Graphite's `Palette` reads it.
///
/// Palettes aren't activated: the screen's pixels hold any color.
struct GuestPalettes {
    static let symbols: Set<String> = ["GetPalette", "GetNewPalette", "GetEntryColor"]

    /// The palette made from each 'pltt' resource.
    private var handles: [Int16: UInt32] = [:]

    /// Returns false for a palette that can't be read.
    mutating func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                           windows: GuestWindows?, resources: ResourceChain) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
        heap.memory.clearFault()
        do throws(MacError) {
            switch symbol {
            case "GetPalette":
                // GetPalette(window): NIL for a window with no palette. -1 asks for the application's own,
                // 'pltt' 0.
                frame.returnGPR = 0
                guard let id = a[0] == .max ? 0 : windows?.paletteIDs[a[0]] else { return true }
                frame.returnGPR = try palette(id, resources, &heap) ?? 0
            case "GetNewPalette":
                // GetNewPalette(paletteID): NIL if there is no such resource. Each call's palette is the
                // program's own to change and dispose of, so it isn't shared with a window's.
                frame.returnGPR = 0
                guard let bytes = try? resources.get(type: "pltt", id: Int16(truncatingIfNeeded: a[0])).bytes else { return true }
                frame.returnGPR = try store(try Palette(pltt: bytes), &heap)
            default:
                // GetEntryColor(palette, entry, rgb *). An entry the palette doesn't have leaves the color.
                let pointer = try heap.memory.load32(a[0])
                let count = Int(Int16(bitPattern: GuestPortCodec.word(try heap.memory.read(pointer, count: 2), 0)))
                guard count >= 0 else { return false }
                let length = Palette.resourceHeaderLength + count * Palette.resourceEntryLength
                let palette = try Palette(pltt: try heap.memory.read(pointer, count: length))
                guard let color = try? palette.color(at: Int(Int16(truncatingIfNeeded: a[1]))) else { return true }
                try heap.memory.write([color.red, color.green, color.blue].flatMap { GuestPortCodec.bytes($0) }, at: a[2])
            }
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
        }
        return true
    }

    /// The palette of a 'pltt' resource, made once; nil if there is no such resource or it can't be read.
    private mutating func palette(_ id: Int16, _ resources: ResourceChain,
                                  _ heap: inout GuestHeap) throws(MacError) -> UInt32? {
        if let handle = handles[id] { return handle }
        guard let bytes = try? resources.get(type: "pltt", id: id).bytes,
              let palette = try? Palette(pltt: bytes) else { return nil }
        let handle = try store(palette, &heap)
        handles[id] = handle
        return handle
    }

    private func store(_ palette: Palette, _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        let bytes = palette.pltt
        let handle = heap.newHandle(size: Int32(bytes.count), clear: false)
        guard handle != 0 else { throw .memoryFull }
        try heap.memory.write(bytes, at: try heap.memory.load32(handle))
        return handle
    }
}
