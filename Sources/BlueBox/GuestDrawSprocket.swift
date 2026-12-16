import CMORA
import Graphite

/// DrawSprocket for the guest, over Graphite's: contexts are tokens, and the front buffer is a color port
/// of the guest's: over the screen's pixels for a 32-bit context, and with pixels of its own for a 16-bit
/// one, which `present` puts on the 32-bit screen.
struct GuestDrawSprocket {
    static let library = "DrawSprocketLib"
    /// DSpContextAttributes.
    static let attributesByteCount = 72

    private var manager: DrawSprocket?
    private var contexts: [UInt32: DisplayContext] = [:]
    private var frontBuffers: [Int: UInt32] = [:]
    /// The front buffer's port while a 16-bit one is showing.
    var shownPort: UInt32? { shownFrontBuffer == nil ? nil : frontBuffers[16] }
    /// The main device's PixMap while a context of another depth has taken the screen over.
    private var screenPixMap: [UInt8]?
    /// The pixels of the 16-bit front buffer that is showing.
    private var shownFrontBuffer: (base: UInt32, rowBytes: Int)?

    /// Serves a call. Nil for one that isn't served; false when guest memory refuses an access, which the
    /// heap keeps for the runner.
    mutating func dispatch(_ name: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                           devices: inout GuestDevices, screen: GraphicsDevice) -> Bool? {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(4)) }
        let manager = self.manager ?? DrawSprocket(screen: screen)
        self.manager = manager
        heap.memory.clearFault()
        do throws(MacError) {
            switch name {
            case "DSpStartup": manager.startUp()
            case "DSpShutdown":
                manager.shutDown()
                contexts = [:]
                try restoreScreen(&devices, &heap)
            case "DSpCanUserSelectContext":
                // DSpCanUserSelectContext(desired, outUserCanSelect).
                let can = try manager.canUserSelectContext(try attributes(at: a[0], heap))
                try heap.memory.write([can ? 1 : 0], at: a[1])
            case "DSpFindBestContext", "DSpUserSelectContext":
                // DSpFindBestContext(desired, outContext); DSpUserSelectContext(desired, displayID, eventProc,
                // outContext).
                let found = try manager.findBestContext(try attributes(at: a[0], heap))
                let token = contexts.first { $0.value === found }?.key ?? (0x4453_0000 + UInt32(contexts.count + 1) * 4)
                contexts[token] = found
                try heap.memory.write(GuestPortCodec.bytes(token), at: a[name == "DSpFindBestContext" ? 1 : 3])
            case "DSpContext_Reserve": try context(a[0]).reserve(try attributes(at: a[1], heap))
            case "DSpContext_Release":
                try context(a[0]).release()
                try restoreScreen(&devices, &heap)
            case "DSpContext_SetState":
                guard let state = DisplayContextState(rawValue: a[1]) else { throw .parameter }
                let context = try context(a[0])
                try context.setState(state)
                if state == .active, context.depth != Int(GuestQuickDrawGlobals.screenDepth) {
                    try takeScreen(depth: context.depth, &devices, &heap)
                } else {
                    try restoreScreen(&devices, &heap)
                }
            case "DSpContext_GetAttributes": try write(try context(a[0]).attributes(), at: a[1], heap)
            case "DSpContext_GetDisplayID":
                try heap.memory.write(GuestPortCodec.bytes(try context(a[0]).displayID()), at: a[1])
            case "DSpContext_GetFrontBuffer":
                let port = try frontBuffer(depth: try context(a[0]).depth, &heap)
                try heap.memory.write(GuestPortCodec.bytes(port), at: a[1])
            case "DSpContext_FadeGamma":
                // DSpContext_FadeGamma(context, percent, zeroColor): no context is every display.
                try manager.fadeGamma(percent: Int32(bitPattern: a[1]), zeroColor: try color(at: a[2], heap))
            case "DSpContext_FadeGammaIn": try manager.fadeGammaIn(zeroColor: try color(at: a[1], heap))
            case "DSpContext_FadeGammaOut": try manager.fadeGammaOut(zeroColor: try color(at: a[1], heap))
            default: return nil
            }
            frame.returnGPR = 0
        } catch {
            heap.keepMemoryFault()
            if heap.memoryFault != nil { return false }
            frame.returnGPR = UInt32(bitPattern: error.code)
        }
        return true
    }

    /// Puts the 16-bit front buffer on the 32-bit screen, for the host to show.
    func present(_ heap: inout GuestHeap) {
        guard let shown = shownFrontBuffer else { return }
        let bounds = GuestQuickDrawGlobals.screenBounds
        let width = Int(bounds.right - bounds.left), height = Int(bounds.bottom - bounds.top)
        var out = [UInt8](repeating: 0, count: width * 4)
        heap.memory.clearFault()
        for row in 0 ..< height {
            guard let pixels = try? heap.memory.read(shown.base &+ UInt32(row * shown.rowBytes), count: width * 2)
            else { break }
            for x in 0 ..< width {
                let value = UInt16(pixels[x * 2]) << 8 | UInt16(pixels[x * 2 + 1])
                func full(_ shift: UInt16) -> UInt8 {
                    let five = UInt8(truncatingIfNeeded: value >> shift) & 31
                    return five << 3 | five >> 2
                }
                out[x * 4 + 1] = full(10)
                out[x * 4 + 2] = full(5)
                out[x * 4 + 3] = full(0)
            }
            let address = GuestQuickDrawGlobals.screenAddress &+ UInt32(row * GuestQuickDrawGlobals.screenRowBytes)
            guard (try? heap.memory.write(out, at: address)) != nil else { break }
        }
        heap.memory.clearFault()
    }

    private mutating func frontBuffer(depth: Int, _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        if let port = frontBuffers[depth] { return port }
        let port = try GuestGWorlds.screenWorld(depth: Int16(depth), &heap)
        frontBuffers[depth] = port
        return port
    }

    private mutating func takeScreen(depth: Int, _ devices: inout GuestDevices,
                                     _ heap: inout GuestHeap) throws(MacError) {
        let port = try frontBuffer(depth: depth, &heap)
        let handle = try GuestPortCodec.pixMapHandle(of: port, heap)
        let record = try heap.memory.read(try heap.memory.load32(handle), count: GuestPortCodec.pixMapByteCount)
        if screenPixMap == nil { screenPixMap = try devices.screenPixMap(&heap) }
        try devices.setScreenPixMap(record, &heap)
        shownFrontBuffer = (GuestPortCodec.long(record, 0), Int(GuestPortCodec.word(record, 4) & 0x3FFF))
    }

    private mutating func restoreScreen(_ devices: inout GuestDevices, _ heap: inout GuestHeap) throws(MacError) {
        shownFrontBuffer = nil
        guard let record = screenPixMap else { return }
        try devices.setScreenPixMap(record, &heap)
        screenPixMap = nil
    }

    private func context(_ token: UInt32) throws(MacError) -> DisplayContext {
        guard let context = contexts[token] else { throw .drawSprocketInvalidContext }
        return context
    }

    private func color(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> RGBColor {
        guard address != 0 else { return .black }
        let bytes = try heap.memory.read(address, count: 6)
        return RGBColor(red: GuestPortCodec.word(bytes, 0), green: GuestPortCodec.word(bytes, 2),
                        blue: GuestPortCodec.word(bytes, 4))
    }

    private func attributes(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> DisplayAttributes {
        let bytes = try heap.memory.read(address, count: Self.attributesByteCount)
        func long(_ offset: Int) -> UInt32 { GuestPortCodec.long(bytes, offset) }
        return DisplayAttributes(displayWidth: long(4), displayHeight: long(8), displayBestDepth: long(44),
                                 displayDepthMask: DisplayDepthMask(rawValue: long(36)),
                                 backBufferBestDepth: long(40),
                                 backBufferDepthMask: DisplayDepthMask(rawValue: long(32)), pageCount: long(48))
    }

    private func write(_ attributes: DisplayAttributes, at address: UInt32, _ heap: GuestHeap) throws(MacError) {
        let longs: [UInt32] = [UInt32(bitPattern: attributes.frequency.rawValue), attributes.displayWidth,
                               attributes.displayHeight, 0, 0, attributes.colorNeeds.rawValue, 0,
                               attributes.contextOptions, attributes.backBufferDepthMask.rawValue,
                               attributes.displayDepthMask.rawValue, attributes.backBufferBestDepth,
                               attributes.displayBestDepth, attributes.pageCount, 0, 0, 0, 0, 0]
        try heap.memory.write(longs.flatMap { GuestPortCodec.bytes($0) }, at: address)
    }
}
