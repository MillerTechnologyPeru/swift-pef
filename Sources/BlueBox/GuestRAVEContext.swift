import CMORA
import Graphite
import SceneRAVE

/// The functions of a RAVE draw context, which a program calls through the context and not by name.
extension GuestRAVE {
    /// The library the draw context's functions are imports of.
    static let engineLibrary = "RAVE engine"
    /// The draw context's functions, in their order in the record.
    static let methods = [
        "setFloat", "setInt", "setPtr", "getFloat", "getInt", "getPtr",
        "drawPoint", "drawLine", "drawTriGouraud", "drawTriTexture", "drawVGouraud", "drawVTexture", "drawBitmap",
        "renderStart", "renderEnd", "renderAbort", "flush", "sync",
        "submitVerticesGouraud", "submitVerticesTexture", "drawTriMeshGouraud", "drawTriMeshTexture",
        "setNoticeMethod", "getNoticeMethod",
    ]
    /// kQAGestalt_ASCIIName's answer.
    static let engineName = Array("Software".utf8)

    /// A call of one of a draw context's functions, whose first argument is the context. False when guest memory
    /// refuses an access, which the heap keeps for the runner.
    mutating func method(_ name: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(8)) }
        frame.returnGPR = 0
        // Taken out while it's drawn to, so that its image isn't copied.
        guard var drawing = contexts.removeValue(forKey: a[0]) else {
            frame.returnGPR = Failure.parameter.rawValue
            return true
        }
        defer { contexts[a[0]] = drawing }
        heap.memory.clearFault()
        do throws(MacError) {
            switch name {
            case "setFloat":
                // The value is the first floating-point argument.
                let value = withUnsafeBytes(of: frame.fpr) { Float($0.load(as: Double.self)) }
                drawing.floats[a[1]] = value
                setFloat(a[1], value, &drawing.context.state)
            case "setInt":
                drawing.words[a[1]] = a[2]
                setInt(a[1], a[2], &drawing.context.state)
            case "setPtr":
                drawing.pointers[a[1]] = a[2]
                // kQATag_Texture.
                if a[1] == 13 { drawing.context.state.texture = textures[a[2]] }
            case "getFloat": frame.returnFPR = Double(drawing.floats[a[1]] ?? 0)
            case "getInt": frame.returnGPR = drawing.words[a[1]] ?? 0
            case "getPtr": frame.returnGPR = drawing.pointers[a[1]] ?? 0
            case "drawPoint": drawing.context.point(try vertex(a[1], false, heap))
            case "drawLine": drawing.context.line(try vertex(a[1], false, heap), try vertex(a[2], false, heap))
            case "drawTriGouraud", "drawTriTexture":
                let textured = name == "drawTriTexture"
                drawing.context.triangle(try vertex(a[1], textured, heap), try vertex(a[2], textured, heap),
                                         try vertex(a[3], textured, heap), textured: textured)
            case "drawVGouraud", "drawVTexture":
                // (context, nVertices, vertexMode, vertices, flags).
                let textured = name == "drawVTexture"
                guard let mode = RAVEVertexMode(rawValue: a[2]) else { break }
                drawing.context.draw(try vertices(a[3], a[1], textured, heap), as: mode, textured: textured)
            case "submitVerticesGouraud", "submitVerticesTexture":
                // (context, nVertices, vertices).
                drawing.context.submit(try vertices(a[2], a[1], name == "submitVerticesTexture", heap))
            case "drawTriMeshGouraud", "drawTriMeshTexture":
                // (context, nTriangles, triangles): each is its flags and three indices.
                guard a[1] <= 1 << 20 else { throw .parameter }
                let words = try heap.memory.read(a[2], count: Int(a[1]) * 16)
                var indices: [Int] = []
                indices.reserveCapacity(Int(a[1]) * 3)
                for triangle in 0 ..< Int(a[1]) {
                    for corner in 1 ... 3 { indices.append(Int(GuestPortCodec.long(words, triangle * 16 + corner * 4))) }
                }
                drawing.context.drawMesh(indices: indices, textured: name == "drawTriMeshTexture")
            case "renderStart":
                // (context, dirtyRect, initialContext).
                drawing.context.start(from: a[2] == 0 ? nil : contexts[a[2]]?.context)
            case "renderEnd":
                drawing.context.end()
                try show(drawing, heap)
            case "sync", "flush":
                // A context with one buffer shows what is drawn as it goes.
                if !drawing.context.isDoubleBuffered { try show(drawing, heap) }
            case "renderAbort": break
            case "setNoticeMethod": drawing.notices[a[1]] = (a[2], a[3])
            case "getNoticeMethod":
                // (context, method, completionCallBack, refCon).
                let notice = drawing.notices[a[1]] ?? (0, 0)
                if a[2] != 0 { try heap.memory.write(GuestPortCodec.bytes(notice.0), at: a[2]) }
                if a[3] != 0 { try heap.memory.write(GuestPortCodec.bytes(notice.1), at: a[3]) }
            case "drawBitmap": break // No bitmap is drawn.
            default: return false
            }
        } catch {
            heap.keepMemoryFault()
            if heap.memoryFault != nil { return false }
            frame.returnGPR = Failure.parameter.rawValue
        }
        return true
    }

    private func setFloat(_ tag: UInt32, _ value: Float, _ state: inout RAVEState) {
        // kQATag_ColorBG_a, _r, _g and _b, and kQATag_Width.
        switch tag {
        case 1: state.background.alpha = value
        case 2: state.background.red = value
        case 3: state.background.green = value
        case 4: state.background.blue = value
        case 5: state.width = value
        default: break
        }
    }

    private func setInt(_ tag: UInt32, _ value: UInt32, _ state: inout RAVEState) {
        switch tag {
        // kQATag_ZFunction.
        case 0: if let function = RAVEDepthFunction(rawValue: value) { state.depthFunction = function }
        // kQATag_Blend; blending by OpenGL's functions, 2, is as by interpolation.
        case 9: state.blend = value == 0 ? .premultiplied : .interpolated
        // kQATag_PerspectiveZ.
        case 10: state.comparesInverseW = value != 0
        // kQATag_TextureOp.
        case 12: state.textureOperation = RAVETextureOperation(rawValue: value)
        default: break
        }
    }

    /// The bytes of a TQAVGouraud and a TQAVTexture.
    private static func vertexSize(_ textured: Bool) -> Int { textured ? 64 : 32 }

    private func vertex(_ address: UInt32, _ textured: Bool, _ heap: GuestHeap) throws(MacError) -> RAVEVertex {
        Self.vertex(try heap.memory.read(address, count: Self.vertexSize(textured)), 0, textured)
    }

    private func vertices(_ address: UInt32, _ count: UInt32, _ textured: Bool, _ heap: GuestHeap) throws(MacError) -> [RAVEVertex] {
        guard count <= 1 << 20 else { throw .parameter }
        let size = Self.vertexSize(textured)
        let bytes = try heap.memory.read(address, count: Int(count) * size)
        return (0 ..< Int(count)).map { Self.vertex(bytes, $0 * size, textured) }
    }

    private static func vertex(_ bytes: [UInt8], _ offset: Int, _ textured: Bool) -> RAVEVertex {
        func float(_ index: Int) -> Float { Float(bitPattern: GuestPortCodec.long(bytes, offset + index * 4)) }
        var vertex = RAVEVertex(x: float(0), y: float(1), z: float(2), inverseW: float(3),
                                red: float(4), green: float(5), blue: float(6), alpha: float(7))
        if textured {
            vertex.uOverW = float(8)
            vertex.vOverW = float(9)
            vertex.diffuse = (float(10), float(11), float(12))
            vertex.specular = (float(13), float(14), float(15))
        }
        return vertex
    }

    /// Copies a context's image to its device.
    private func show(_ drawing: DrawContext, _ heap: GuestHeap) throws(MacError) {
        let target = drawing.target, pixels = drawing.context.pixels
        for row in 0 ..< target.height {
            for span in target.spans?[row] ?? [0 ..< target.width] {
                var bytes: [UInt8] = []
                bytes.reserveCapacity(span.count * target.depth / 8)
                for column in span {
                    let pixel = pixels[row * target.width + column]
                    if target.depth == 32 {
                        bytes += [0, UInt8(truncatingIfNeeded: pixel >> 16), UInt8(truncatingIfNeeded: pixel >> 8),
                                  UInt8(truncatingIfNeeded: pixel)]
                    } else {
                        let short = UInt16(pixel >> 9 & 0x7C00) | UInt16(pixel >> 6 & 0x3E0) | UInt16(pixel >> 3 & 0x1F)
                        bytes += GuestPortCodec.bytes(short)
                    }
                }
                let offset = (target.top + row) * target.rowBytes + (target.left + span.lowerBound) * target.depth / 8
                try heap.memory.write(bytes, at: target.base &+ UInt32(truncatingIfNeeded: offset))
            }
        }
    }
}
