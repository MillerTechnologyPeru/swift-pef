import CMORA
import Graphite
import SceneRAVE

/// RAVE, QuickDraw 3D's accelerator interface, over swift-scene's software engine.
///
/// A draw context is a record whose words are a private pointer, a version and then functions, which a program
/// calls through the record itself. Each is an import of its own that the runner adds after the program's, from
/// `engineLibrary`, so a call to one comes to the dispatcher as an import does.
struct GuestRAVE {
    /// Where the runner puts the function that returns 0.
    static let nullFunctionAddress: UInt32 = 0x2800_0000

    /// Whether an import's library is "QuickDraw™ 3D Accelerator", whose trademark sign is Mac OS Roman's in the
    /// container.
    static func serves(_ library: String) -> Bool {
        library.hasPrefix("QuickDraw") && library.hasSuffix(" 3D Accelerator")
    }

    /// The imports to add after a program's own, for a program that imports RAVE.
    static func engineImports(after imports: [GuestImport]) -> [GuestImport] {
        guard imports.contains(where: { serves($0.library) }) else { return [] }
        return methods.map { GuestImport(library: engineLibrary, symbol: $0, symbolClass: .tVector) }
    }
    /// The transition vectors of `methods`, one after another: 0 when the runner added none, and then there is no
    /// engine to find.
    var methodVectors: UInt32 = 0

    static let symbols: Set<String> = [
        "QADeviceGetFirstEngine", "QADeviceGetNextEngine", "QAEngineCheckDevice", "QAEngineGestalt",
        "QADrawContextNew", "QADrawContextDelete", "QATextureNew", "QATextureDelete",
    ]

    /// TQAError.
    enum Failure: UInt32 {
        case notSupported = 1, outOfMemory, outOfVideoMemory, parameter, generic
    }

    /// The pixels a context's frames are copied to: in guest memory, a big-endian word or half word each.
    struct Target {
        var base: UInt32
        var rowBytes: Int
        /// 32, or 16 for 1, 5, 5 and 5 bits.
        var depth: Int
        /// Where the context's top left corner is, and how much of it there are pixels for.
        var left: Int, top: Int, width: Int, height: Int
        /// The columns of each row that are drawn; nil for all of them.
        var spans: [[Range<Int>]]?
    }

    struct DrawContext {
        var context: RAVEContext
        var target: Target
        var floats: [UInt32: Float] = [:]
        var words: [UInt32: UInt32] = [:]
        var pointers: [UInt32: UInt32] = [:]
        /// A notice's function and reference constant; none is called.
        var notices: [UInt32: (UInt32, UInt32)] = [:]
    }

    var contexts: [UInt32: DrawContext] = [:]
    var textures: [UInt32: RAVETexture] = [:]
    private var engine: UInt32 = 0
    private var made: (context: UInt32, engine: UInt32)?
    /// The words of a TQADrawContext after its private pointer and version, all of them functions. Those after
    /// `methods` are of later versions than the one a context says it is.
    private static let functionCount = 40
    /// kQAVersion_1_0_5's successor, kQAVersion_1_1: the first with every one of `methods`.
    private static let version: UInt32 = 3

    /// A context that draws nothing and its engine, for a program that sets its state through the context
    /// QuickDraw 3D hands out: every one of its functions returns kQANoErr.
    mutating func context(_ heap: inout GuestHeap) throws(MacError) -> (context: UInt32, engine: UInt32) {
        if let made { return made }
        let context = try record(&heap) { _ in Self.nullFunctionAddress + 8 }
        let engine = heap.newPointer(size: 4, clear: true)
        guard engine != 0 else { throw .memoryFull }
        made = (context, engine)
        return (context, engine)
    }

    /// A TQADrawContext, with the vector of each function.
    private func record(_ heap: inout GuestHeap, vector: (Int) -> UInt32) throws(MacError) -> UInt32 {
        let context = heap.newPointer(size: Int32(8 + Self.functionCount * 4), clear: true)
        guard context != 0 else { throw .memoryFull }
        for index in 0 ..< Self.functionCount {
            try heap.memory.write(GuestPortCodec.bytes(vector(index)), at: context &+ UInt32(8 + index * 4))
        }
        return context
    }

    // MARK: The library's calls

    /// False when guest memory refuses an access, which the heap keeps for the runner.
    mutating func call(_ name: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(8)) }
        heap.memory.clearFault()
        do throws(MacError) {
            switch name {
            case "QADeviceGetFirstEngine":
                // QADeviceGetFirstEngine(device): any device's, when it's nil.
                let draws = a[0] == 0 ? true : try target(device: a[0], heap) != nil
                frame.returnGPR = methodVectors != 0 && draws ? try engineToken(&heap) : 0
            case "QADeviceGetNextEngine":
                frame.returnGPR = 0
            case "QAEngineCheckDevice":
                // QAEngineCheckDevice(engine, device).
                let draws = a[0] == engine && engine != 0 ? try target(device: a[1], heap) != nil : false
                frame.returnGPR = draws ? 0 : Failure.notSupported.rawValue
            case "QAEngineGestalt":
                frame.returnGPR = try gestalt(engine: a[0], selector: a[1], answer: a[2], heap)
            case "QADrawContextNew":
                frame.returnGPR = try newContext(a, &heap)
            case "QADrawContextDelete":
                if contexts.removeValue(forKey: a[0]) != nil { heap.disposePointer(a[0]) }
                frame.returnGPR = 0
            case "QATextureNew":
                frame.returnGPR = try newTexture(a, &heap)
            case "QATextureDelete":
                // QATextureDelete(engine, texture).
                if textures.removeValue(forKey: a[1]) != nil { heap.disposePointer(a[1]) }
                frame.returnGPR = 0
            default:
                return false
            }
        } catch {
            heap.keepMemoryFault()
            if heap.memoryFault != nil { return false }
            frame.returnGPR = Failure.outOfMemory.rawValue
        }
        return true
    }

    private mutating func engineToken(_ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        if engine == 0 { engine = heap.newPointer(size: 4, clear: true) }
        guard engine != 0 else { throw .memoryFull }
        return engine
    }

    private func gestalt(engine: UInt32, selector: UInt32, answer: UInt32, _ heap: GuestHeap) throws(MacError) -> UInt32 {
        guard engine != 0, engine == self.engine || engine == made?.engine, answer != 0 else {
            return Failure.notSupported.rawValue
        }
        let name = Self.engineName
        let value: UInt32
        switch selector {
        // kQAGestalt_OptionalFeatures: texture, its color, blending by alpha, and depth by the inverse distance.
        case 0: value = 0x2 | 0x8 | 0x10 | 0x20 | 0x100
        // kQAGestalt_FastFeatures: lines, and triangles with and without a texture.
        case 1: value = 0x1 | 0x2 | 0x4
        // The vendor, the engine, and its revision.
        case 2, 3, 4: value = 0
        case 5: value = UInt32(name.count)
        case 6:
            try heap.memory.write(name + [0], at: answer)
            return 0
        // kQAGestalt_TextureMemory and FastTextureMemory.
        case 7, 8: value = 16 << 20
        default: return Failure.notSupported.rawValue
        }
        try heap.memory.write(GuestPortCodec.bytes(value), at: answer)
        return 0
    }

    /// A TQADevice's pixels, as a context over all of them would have: nil for a kind or a depth that isn't drawn to.
    private func target(device: UInt32, _ heap: GuestHeap) throws(MacError) -> Target? {
        switch try heap.memory.load32(device) {
        case 0:
            // kQADeviceMemory: rowBytes, pixelType, width, height and baseAddr.
            let bytes = try heap.memory.read(device &+ 4, count: 20)
            func word(_ index: Int) -> UInt32 { GuestPortCodec.long(bytes, index * 4) }
            guard let depth = Self.depth(pixelType: word(1)), word(2) <= 0x7FFF, word(3) <= 0x7FFF else { return nil }
            return Target(base: word(4), rowBytes: Int(Int32(bitPattern: word(0))), depth: depth,
                          left: 0, top: 0, width: Int(word(2)), height: Int(word(3)))
        case 1:
            // kQADeviceGDevice: a handle whose gdPMap, at 22, is the handle of a pixel map.
            let handle = try heap.memory.load32(device &+ 4)
            guard handle != 0 else { return nil }
            let map = try heap.memory.load32(try heap.memory.load32(try heap.memory.load32(handle) &+ 22))
            let bytes = try heap.memory.read(map, count: 34)
            let depth = Int(GuestPortCodec.word(bytes, 32)), bounds = GuestPortCodec.rect(bytes, 6)
            guard depth == 16 || depth == 32 else { return nil }
            return Target(base: GuestPortCodec.long(bytes, 0), rowBytes: Int(GuestPortCodec.word(bytes, 4) & 0x3FFF),
                          depth: depth, left: Int(bounds.left), top: Int(bounds.top),
                          width: Int(bounds.width), height: Int(bounds.height))
        default:
            return nil
        }
    }

    /// The bits of a TQAImagePixelType's pixel: RGB16, ARGB16, RGB32 and ARGB32.
    private static func depth(pixelType: UInt32) -> Int? {
        switch pixelType {
        case 1, 2: 16
        case 3, 4: 32
        default: nil
        }
    }

    /// QADrawContextNew(device, rect, clip, engine, flags, newDrawContext).
    private mutating func newContext(_ a: [UInt32], _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        guard a[3] == engine, engine != 0, a[5] != 0 else { return Failure.parameter.rawValue }
        guard var target = try target(device: a[0], heap) else { return Failure.notSupported.rawValue }
        // TQARect: left, right, top and bottom, in the device's coordinates.
        let rect = try heap.memory.read(a[1], count: 16)
        let sides = (0 ..< 4).map { Int(Int32(bitPattern: GuestPortCodec.long(rect, $0 * 4))) }
        let limit = -0x8000 ... 0x7FFF
        guard sides.allSatisfy(limit.contains) else { return Failure.parameter.rawValue }
        // kQAContext_NoZBuffer is 1, and kQAContext_DoubleBuffer 4.
        guard let context = RAVEContext(width: sides[1] - sides[0], height: sides[3] - sides[2],
                                        hasDepth: a[4] & 1 == 0, isDoubleBuffered: a[4] & 4 != 0) else {
            return Failure.parameter.rawValue
        }
        let device = (width: target.width, height: target.height)
        target.left = sides[0] - target.left
        target.top = sides[2] - target.top
        target.width = context.width
        target.height = context.height
        // What is off the device isn't copied, and with a clip (kQAClipRgn, a region's handle) what is outside it.
        var clip: Region?
        if a[2] != 0, try heap.memory.load32(a[2]) == 0 {
            clip = try GuestRegionManager.load(try heap.memory.load32(a[2] &+ 4), &heap)
        }
        target.spans = (0 ..< target.height).map { row in
            guard (0 ..< device.height).contains(target.top + row) else { return [] }
            let columns = max(0, -target.left) ..< max(max(0, -target.left), min(target.width, device.width - target.left))
            guard let clip else { return columns.isEmpty ? [] : [columns] }
            var spans: [Range<Int>] = [], start: Int?
            for column in columns {
                if clip.contains(Point(v: Int16(truncatingIfNeeded: sides[2] + row), h: Int16(truncatingIfNeeded: sides[0] + column))) {
                    if start == nil { start = column }
                } else if let first = start {
                    spans.append(first ..< column)
                    start = nil
                }
            }
            if let start { spans.append(start ..< columns.upperBound) }
            return spans
        }
        let vectors = methodVectors
        let record = try self.record(&heap) { index in
            index < Self.methods.count ? vectors &+ UInt32(index * 8) : Self.nullFunctionAddress + 8
        }
        try heap.memory.write(GuestPortCodec.bytes(Self.version), at: record &+ 4)
        try heap.memory.write(GuestPortCodec.bytes(record), at: a[5])
        contexts[record] = DrawContext(context: context, target: target)
        return 0
    }

    /// QATextureNew(engine, flags, pixelType, images, newTexture): the first image alone, not the smaller ones.
    private mutating func newTexture(_ a: [UInt32], _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        guard a[3] != 0, a[4] != 0 else { return Failure.parameter.rawValue }
        guard let depth = Self.depth(pixelType: a[2]) else { return Failure.notSupported.rawValue }
        // TQAImage: width, height, rowBytes and pixmap.
        let image = try heap.memory.read(a[3], count: 16)
        let width = Int(GuestPortCodec.long(image, 0)), height = Int(GuestPortCodec.long(image, 4))
        let rowBytes = GuestPortCodec.long(image, 8), base = GuestPortCodec.long(image, 12)
        guard (1 ... 2048).contains(width), (1 ... 2048).contains(height) else { return Failure.parameter.rawValue }
        let hasAlpha = a[2] == 2 || a[2] == 4
        var pixels: [UInt32] = []
        pixels.reserveCapacity(width * height)
        for row in 0 ..< height {
            let bytes = try heap.memory.read(base &+ UInt32(row) &* rowBytes, count: width * depth / 8)
            for column in 0 ..< width {
                let pixel = depth == 32 ? GuestPortCodec.long(bytes, column * 4) : Self.wide(GuestPortCodec.word(bytes, column * 2))
                pixels.append(hasAlpha ? pixel : pixel | 0xFF00_0000)
            }
        }
        guard let texture = RAVETexture(width: width, height: height, pixels: pixels) else { return Failure.parameter.rawValue }
        let token = heap.newPointer(size: 4, clear: true)
        guard token != 0 else { throw .memoryFull }
        textures[token] = texture
        try heap.memory.write(GuestPortCodec.bytes(token), at: a[4])
        return 0
    }

    /// 1, 5, 5 and 5 bits as 8 each.
    private static func wide(_ pixel: UInt16) -> UInt32 {
        func byte(_ shift: UInt16) -> UInt32 {
            let value = UInt32(pixel >> shift & 31)
            return value << 3 | value >> 2
        }
        return (pixel & 0x8000 != 0 ? 0xFF00_0000 : 0) | byte(10) << 16 | byte(5) << 8 | byte(0)
    }
}
