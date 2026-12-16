#if QuickDraw3D
import CMORA
import CQuickDraw3D

/// The pixels a Macintosh draw context draws into: a host copy of the guest port's, which QuickDraw 3D is
/// given through `Q3Host_SetPortMethods`. The copy is filled as a frame starts and put back as it ends.
final class GuestDrawSurface {
    nonisolated(unsafe) static var current: GuestDrawSurface?

    let base: UInt32
    let width: Int, height: Int, rowBytes: Int, depth: Int
    let pixels: UnsafeMutableRawPointer
    var drawn = false

    var byteCount: Int { rowBytes * height }

    /// The surface of a guest color port: its PixMap's pixels.
    init(port: UInt32, memory: GuestQuickDraw3D.Memory) throws(GuestQuickDraw3D.Fault) {
        let map = try memory.word(try memory.word(try memory.word(port &+ 2)))
        let record = try memory.bytes(try memory.word(try memory.word(port &+ 2)), 34)
        func word(_ offset: Int) -> Int { Int(record[offset]) << 8 | Int(record[offset + 1]) }
        base = map
        rowBytes = word(4) & 0x3FFF
        height = word(10) - word(6)
        width = word(12) - word(8)
        depth = word(32)
        guard width > 0, height > 0, rowBytes > 0, width <= 4096, height <= 4096 else { throw .unsupported }
        pixels = UnsafeMutableRawPointer.allocate(byteCount: rowBytes * height, alignment: 16)
    }

    deinit { pixels.deallocate() }

    func load(_ memory: GuestQuickDraw3D.Memory) throws(GuestQuickDraw3D.Fault) {
        let bytes = try memory.bytes(base, byteCount)
        bytes.withUnsafeBytes { pixels.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    }

    func store(_ memory: GuestQuickDraw3D.Memory) throws(GuestQuickDraw3D.Fault) {
        guard drawn else { return }
        try memory.put(base, Array(UnsafeRawBufferPointer(start: pixels, count: byteCount)))
        drawn = false
    }

    static func register() {
        var methods = TQ3HostPortMethods(pixmap: { _, _, pixmap, _ in
            guard let surface = GuestDrawSurface.current else { return kQ3Failure }
            pixmap.pointee.image = surface.pixels
            pixmap.pointee.width = TQ3Uns32(surface.width)
            pixmap.pointee.height = TQ3Uns32(surface.height)
            pixmap.pointee.rowBytes = TQ3Uns32(surface.rowBytes)
            pixmap.pointee.pixelSize = TQ3Uns32(surface.depth)
            pixmap.pointee.pixelType = surface.depth == 16 ? kQ3PixelTypeRGB16 : kQ3PixelTypeRGB32
            pixmap.pointee.bitOrder = kQ3EndianBig
            pixmap.pointee.byteOrder = kQ3EndianBig
            return kQ3Success
        }, drawn: { _, _, _, _ in
            GuestDrawSurface.current?.drawn = true
        }, refCon: nil)
        _ = Q3Host_SetPortMethods(&methods)
    }
}

extension GuestQuickDraw3D {

    /// The calls on views, draw contexts, renderers, cameras, lights and styles.
    mutating func dispatchView(_ name: String, frame: inout MORAInvocationFrame,
                               memory: Memory) throws(Fault) -> Bool {
        var a = Arguments(frame, memory: memory)
        /// A 32-bit enumeration, as the host has it.
        func bits<T: BitwiseCopyable>(_ word: UInt32) -> T {
            withUnsafeBytes(of: word) { $0.loadUnaligned(as: T.self) }
        }
        func next() throws(Fault) -> OpaquePointer { try object(try a.next()) }
        switch name {
        case "Q3View_New": frame.returnGPR = token(Q3View_New())
        case "Q3MacDrawContext_New":
            // TQ3MacDrawContextData: the draw context's 68 bytes, then window, library, view port and port.
            let words = try memory.words(try a.next(), 21)
            var data: TQ3MacDrawContextData = Self.zeroed()
            data.drawContextData.clearImageMethod = bits(words[0])
            data.drawContextData.clearImageColor = words[1 ..< 5].withUnsafeBytes { $0.loadUnaligned(as: TQ3ColorARGB.self) }
            data.drawContextData.pane = words[5 ..< 9].withUnsafeBytes { $0.loadUnaligned(as: TQ3Area.self) }
            data.drawContextData.paneState = bits(words[9])
            data.drawContextData.doubleBufferState = bits(words[16])
            let port = words[17] != 0 ? words[17] : words[20]
            GuestDrawSurface.current = try GuestDrawSurface(port: port, memory: memory)
            GuestDrawSurface.register()
            data.window = .init(bitPattern: UInt(port))
            data.library = bits(words[18])
            frame.returnGPR = token(Q3MacDrawContext_New(&data))
        case "Q3DrawContext_GetPane":
            let context = try next(), result = try a.next()
            var pane: TQ3Area = Self.zeroed()
            frame.returnGPR = Q3DrawContext_GetPane(context, &pane).rawValue
            try memory.put(result, value: pane)
        case "Q3View_SetDrawContext": frame.returnGPR = Q3View_SetDrawContext(try next(), try next()).rawValue
        case "Q3Renderer_NewFromType":
            frame.returnGPR = token(Q3Renderer_NewFromType(bits(try a.next())))
        case "Q3View_SetRenderer": frame.returnGPR = Q3View_SetRenderer(try next(), try next()).rawValue
        case "Q3View_GetRenderer":
            let view = try next(), result = try a.next()
            var renderer: OpaquePointer?
            frame.returnGPR = Q3View_GetRenderer(view, &renderer).rawValue
            try memory.put(result, words: [token(renderer)])
        case "Q3InteractiveRenderer_SetPreferences":
            let renderer = try next()
            frame.returnGPR = Q3InteractiveRenderer_SetPreferences(renderer, bits(try a.next()), bits(try a.next())).rawValue
        case "Q3InteractiveRenderer_GetRAVEContextHints":
            let renderer = try next(), result = try a.next()
            var hints: TQ3Uns32 = 0
            frame.returnGPR = Q3InteractiveRenderer_GetRAVEContextHints(renderer, &hints).rawValue
            try memory.put(result, words: [hints])
        case "Q3InteractiveRenderer_SetRAVEContextHints":
            frame.returnGPR = Q3InteractiveRenderer_SetRAVEContextHints(try next(), try a.next()).rawValue
        case "Q3InteractiveRenderer_SetRAVETextureFilter":
            let renderer = try next()
            frame.returnGPR = Q3InteractiveRenderer_SetRAVETextureFilter(renderer, bits(try a.next())).rawValue
        case "Q3InteractiveRenderer_SetDoubleBufferBypass":
            let renderer = try next()
            frame.returnGPR = Q3InteractiveRenderer_SetDoubleBufferBypass(renderer, bits(try a.next())).rawValue
        case "Q3InteractiveRenderer_GetRAVEDrawContexts":
            // RAVE has nothing here to hand out.
            _ = try a.next()
            let contexts = try a.next(), engines = try a.next(), count = try a.next()
            for address in [contexts, engines, count] where address != 0 { try memory.put(address, words: [0]) }
            frame.returnGPR = kQ3Failure.rawValue
        case "Q3ViewAngleAspectCamera_New":
            var data = try memory.value(try a.next(), as: TQ3ViewAngleAspectCameraData.self)
            frame.returnGPR = token(Q3ViewAngleAspectCamera_New(&data))
        case "Q3View_SetCamera": frame.returnGPR = Q3View_SetCamera(try next(), try next()).rawValue
        case "Q3Camera_GetPlacement":
            let camera = try next(), result = try a.next()
            var placement: TQ3CameraPlacement = Self.zeroed()
            frame.returnGPR = Q3Camera_GetPlacement(camera, &placement).rawValue
            try memory.put(result, value: placement)
        case "Q3Camera_SetPlacement":
            let camera = try next()
            var placement = try memory.value(try a.next(), as: TQ3CameraPlacement.self)
            frame.returnGPR = Q3Camera_SetPlacement(camera, &placement).rawValue
        case "Q3Camera_GetWorldToView", "Q3Camera_GetViewToFrustum":
            let camera = try next(), result = try a.next()
            var matrix: TQ3Matrix4x4 = Self.zeroed()
            if name == "Q3Camera_GetWorldToView" {
                frame.returnGPR = Q3Camera_GetWorldToView(camera, &matrix).rawValue
            } else {
                frame.returnGPR = Q3Camera_GetViewToFrustum(camera, &matrix).rawValue
            }
            try memory.put(result, value: matrix)
        case "Q3Matrix4x4_Invert":
            var matrix = try memory.value(try a.next(), as: TQ3Matrix4x4.self)
            let result = try a.next()
            var inverse: TQ3Matrix4x4 = Self.zeroed()
            Q3Matrix4x4_Invert(&matrix, &inverse)
            try memory.put(result, value: inverse)
            frame.returnGPR = result
        case "Q3LightGroup_New": frame.returnGPR = token(Q3LightGroup_New())
        case "Q3AmbientLight_New":
            var data = try memory.value(try a.next(), as: TQ3LightData.self)
            frame.returnGPR = token(Q3AmbientLight_New(&data))
        case "Q3DirectionalLight_New":
            var data = try memory.value(try a.next(), as: TQ3DirectionalLightData.self)
            frame.returnGPR = token(Q3DirectionalLight_New(&data))
        case "Q3Group_AddObject": frame.returnGPR = token(Q3Group_AddObject(try next(), try next()))
        case "Q3View_SetLightGroup": frame.returnGPR = Q3View_SetLightGroup(try next(), try next()).rawValue
        case "Q3InterpolationStyle_New": frame.returnGPR = token(Q3InterpolationStyle_New(bits(try a.next())))
        case "Q3FillStyle_New": frame.returnGPR = token(Q3FillStyle_New(bits(try a.next())))
        case "Q3LambertIllumination_New": frame.returnGPR = token(Q3LambertIllumination_New())
        case "Q3NULLIllumination_New": frame.returnGPR = token(Q3NULLIllumination_New())
        case "Q3View_StartRendering":
            let view = try next()
            try GuestDrawSurface.current?.load(memory)
            frame.returnGPR = Q3View_StartRendering(view).rawValue
        case "Q3View_Cancel": frame.returnGPR = Q3View_Cancel(try next()).rawValue
        case "Q3View_EndRendering":
            frame.returnGPR = UInt32(truncatingIfNeeded: Q3View_EndRendering(try next()).rawValue)
            try GuestDrawSurface.current?.store(memory)
        default:
            return try dispatchGeometry(name, frame: &frame, memory: memory)
        }
        return true
    }
}
#endif
