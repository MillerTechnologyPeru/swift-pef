#if QuickDraw3D
import CMORA
import CQuickDraw3D

/// QuickDraw 3D for the guest, over swift-scene's C interface. A guest's structures are read a big-endian
/// word at a time into the host's, and its objects are tokens for the host's pointers.
struct GuestQuickDraw3D {
    /// Whether an import is from "QuickDraw™ 3D", whose trademark sign is MacRoman's in the container.
    static func serves(_ library: String) -> Bool {
        library.hasPrefix("QuickDraw") && library.hasSuffix(" 3D")
    }

    private var objects: [UInt32: OpaquePointer] = [:]
    private var tokens: [OpaquePointer: UInt32] = [:]
    private var nextToken: UInt32 = 0x5133_0000
    var arena = GuestArena()
    /// The arrays `Q3TriMesh_GetData` handed out, by the data's address.
    var handedOut: [UInt32: [UInt32]] = [:]
    /// The attribute set whose reference went with each of those, by the data's address too.
    var handedOutSets: [UInt32: OpaquePointer] = [:]

    func objects(_ token: UInt32) -> OpaquePointer? { objects[token] }

    // MARK: Objects

    /// The guest's name for an object, the same each time it is given; 0 for none.
    mutating func token(_ object: OpaquePointer?) -> UInt32 {
        guard let object else { return 0 }
        if let token = tokens[object] { return token }
        nextToken &+= 4
        tokens[object] = nextToken
        objects[nextToken] = object
        return nextToken
    }

    func object(_ token: UInt32) throws(Fault) -> OpaquePointer {
        guard let object = objects[token] else { throw Fault.unknownObject }
        return object
    }

    enum Fault: Error {
        case memory(address: UInt32, write: Bool)
        case unknownObject
        case unsupported
    }

    /// The call's arguments as the PowerPC runtime passes them: words in r3 to r10 and then on the stack, a
    /// float in the next floating-point register, taking a word's place too.
    struct Arguments {
        let registers: [UInt32]
        let floats: [Double]
        let stack: UInt32
        let memory: Memory
        private var word = 0
        private var float = 0

        init(_ frame: MORAInvocationFrame, memory: Memory) {
            registers = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self)) }
            floats = withUnsafeBytes(of: frame.fpr) { Array($0.bindMemory(to: Double.self)) }
            stack = frame.callerSP
            self.memory = memory
        }

        mutating func next() throws(Fault) -> UInt32 {
            defer { word += 1 }
            if word < registers.count { return registers[word] }
            return try memory.word(stack &+ 24 &+ UInt32(word) * 4)
        }

        mutating func nextFloat() -> Float {
            defer { float += 1; word += 1 }
            return Float(floats[min(float, floats.count - 1)])
        }
    }

    struct Memory {
        let read: (UInt32, Int) -> [UInt8]?
        let write: (UInt32, [UInt8]) -> Bool

        func bytes(_ address: UInt32, _ count: Int) throws(Fault) -> [UInt8] {
            if count == 0 { return [] }
            guard count > 0, let bytes = read(address, count), bytes.count == count else {
                throw .memory(address: address, write: false)
            }
            return bytes
        }

        func words(_ address: UInt32, _ count: Int) throws(Fault) -> [UInt32] {
            let bytes = try bytes(address, count * 4)
            return (0 ..< count).map { index in
                bytes[index * 4 ..< index * 4 + 4].reduce(0) { $0 << 8 | UInt32($1) }
            }
        }

        func word(_ address: UInt32) throws(Fault) -> UInt32 { try words(address, 1)[0] }

        func put(_ address: UInt32, _ bytes: [UInt8]) throws(Fault) {
            guard bytes.isEmpty || write(address, bytes) else { throw .memory(address: address, write: true) }
        }

        func put(_ address: UInt32, words: [UInt32]) throws(Fault) {
            try put(address, words.flatMap { word in [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: word >> $0) } })
        }

        /// A structure made only of 32-bit values, the same size in the guest and the host.
        func value<T: BitwiseCopyable>(_ address: UInt32, as type: T.Type) throws(Fault) -> T {
            let words = try words(address, MemoryLayout<T>.size / 4)
            return words.withUnsafeBytes { $0.loadUnaligned(as: T.self) }
        }

        func put<T: BitwiseCopyable>(_ address: UInt32, value: T) throws(Fault) {
            try put(address, words: withUnsafeBytes(of: value) { bytes in
                (0 ..< bytes.count / 4).map { bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) }
            })
        }
    }

    // MARK: Calls

    /// Serves a call, leaving its result in the frame. False for one that isn't served; a fault is thrown.
    mutating func dispatch(_ name: String, frame: inout MORAInvocationFrame, memory: Memory) throws(Fault) -> Bool {
        var a = Arguments(frame, memory: memory)
        switch name {
        case "Q3Initialize": frame.returnGPR = Q3Initialize().rawValue
        case "Q3Exit": frame.returnGPR = Q3Exit().rawValue
        case "Q3Error_Get":
            let first = try a.next()
            var error = kQ3ErrorNone
            let last = Q3Error_Get(&error)
            if first != 0 { try memory.put(first, words: [UInt32(truncatingIfNeeded: error.rawValue)]) }
            frame.returnGPR = UInt32(truncatingIfNeeded: last.rawValue)
        case "Q3Object_Dispose":
            frame.returnGPR = Q3Object_Dispose(try object(try a.next())).rawValue
        case "Q3MemoryStorage_New":
            let buffer = try a.next(), size = try a.next()
            let bytes = buffer == 0 ? [] : try memory.bytes(buffer, Int(size))
            let made = bytes.withUnsafeBufferPointer { Q3MemoryStorage_New(buffer == 0 ? nil : $0.baseAddress, size) }
            frame.returnGPR = token(made)
        case "Q3Storage_GetSize":
            let storage = try object(try a.next()), result = try a.next()
            var size: TQ3Uns32 = 0
            frame.returnGPR = Q3Storage_GetSize(storage, &size).rawValue
            try memory.put(result, words: [size])
        case "Q3Storage_GetData":
            let storage = try object(try a.next()), offset = try a.next(), size = try a.next()
            let data = try a.next(), result = try a.next()
            var bytes = [UInt8](repeating: 0, count: Int(size))
            var got: TQ3Uns32 = 0
            frame.returnGPR = bytes.withUnsafeMutableBufferPointer {
                Q3Storage_GetData(storage, offset, size, $0.baseAddress!, &got).rawValue
            }
            try memory.put(data, Array(bytes.prefix(Int(got))))
            try memory.put(result, words: [got])
        case "Q3Storage_SetData":
            let storage = try object(try a.next()), offset = try a.next(), size = try a.next()
            let data = try a.next(), result = try a.next()
            let bytes = try memory.bytes(data, Int(size))
            var put: TQ3Uns32 = 0
            frame.returnGPR = bytes.withUnsafeBufferPointer {
                Q3Storage_SetData(storage, offset, size, $0.baseAddress!, &put).rawValue
            }
            try memory.put(result, words: [put])
        case "Q3MipmapTexture_New":
            var mipmap = try mipmap(at: try a.next(), memory: memory)
            frame.returnGPR = token(Q3MipmapTexture_New(&mipmap))
        case "Q3MipmapTexture_GetMipmap":
            let texture = try object(try a.next()), result = try a.next()
            var mipmap: TQ3Mipmap = Self.zeroed()
            let status = Q3MipmapTexture_GetMipmap(texture, &mipmap)
            frame.returnGPR = status.rawValue
            if status == kQ3Success {
                var words = withUnsafeBytes(of: mipmap) { bytes in
                    // The host's pointer to the storage comes first, and is the only part that isn't words.
                    let start = MemoryLayout<OpaquePointer>.size
                    return stride(from: start, to: start + 4 * (5 + 32 * 4), by: 4).map {
                        bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self)
                    }
                }
                words.insert(token(mipmap.image), at: 0)
                try memory.put(result, words: words)
            }
        case "Q3TextureShader_New":
            frame.returnGPR = token(Q3TextureShader_New(try object(try a.next())))
        case "Q3TextureShader_GetTexture":
            let shader = try object(try a.next()), result = try a.next()
            var texture: OpaquePointer?
            frame.returnGPR = Q3TextureShader_GetTexture(shader, &texture).rawValue
            try memory.put(result, words: [token(texture)])
        case "Q3Vector3D_Normalize":
            var vector: TQ3Vector3D = try memory.value(try a.next(), as: TQ3Vector3D.self)
            let result = try a.next()
            var normalized = TQ3Vector3D()
            Q3Vector3D_Normalize(&vector, &normalized)
            try memory.put(result, value: normalized)
            frame.returnGPR = result
        case "Q3AttributeSet_New": frame.returnGPR = token(Q3AttributeSet_New())
        case "Q3AttributeSet_Add":
            let set = try object(try a.next())
            let type = Int32(bitPattern: try a.next()), data = try a.next()
            if type == kQ3AttributeTypeSurfaceShader.rawValue {
                var shader: OpaquePointer? = try object(try memory.word(data))
                frame.returnGPR = Q3AttributeSet_Add(set, type, &shader).rawValue
            } else {
                let words = try memory.words(data, try Self.wordCount(ofAttribute: type))
                frame.returnGPR = words.withUnsafeBytes { Q3AttributeSet_Add(set, type, $0.baseAddress!).rawValue }
            }
        case "Q3BackfacingStyle_New":
            frame.returnGPR = token(Q3BackfacingStyle_New(TQ3BackfacingStyle(rawValue: try a.next())))
        case "Q3TriMesh_New":
            let address = try a.next()
            frame.returnGPR = try withTriMesh(at: address, memory: memory) { token(Q3TriMesh_New($0)) }
        default:
            return try dispatchView(name, frame: &frame, memory: memory)
        }
        return true
    }

    /// A C structure with every byte zero, as QuickDraw 3D's are before they're filled in.
    static func zeroed<T>() -> T {
        withUnsafeTemporaryAllocation(of: T.self, capacity: 1) { buffer in
            UnsafeMutableRawBufferPointer(buffer).initializeMemory(as: UInt8.self, repeating: 0)
            return buffer[0]
        }
    }

    /// The words in an element of one of QuickDraw 3D's own attributes.
    static func wordCount(ofAttribute type: Int32) throws(Fault) -> Int {
        switch type {
        case 1, 2: 2 // surface and shading parameters
        case 3, 5, 6, 8: 3 // normal, diffuse, specular and transparency colors
        case 4, 7, 10: 1 // ambient coefficient, specular control, highlight state
        case 9: 6 // surface tangent
        default: throw .unsupported
        }
    }

    private func mipmap(at address: UInt32, memory: Memory) throws(Fault) -> TQ3Mipmap {
        let words = try memory.words(address, 6 + 32 * 4)
        var mipmap: TQ3Mipmap = Self.zeroed()
        mipmap.image = try object(words[0])
        withUnsafeMutableBytes(of: &mipmap) { bytes in
            let start = MemoryLayout<OpaquePointer>.size
            for (index, word) in words.dropFirst().enumerated() {
                bytes.storeBytes(of: word, toByteOffset: start + index * 4, as: UInt32.self)
            }
        }
        return mipmap
    }

    /// The host's copy of a guest's TQ3TriMeshData and the arrays it points to, for as long as `body` runs.
    func withTriMesh<R>(at address: UInt32, memory: Memory,
                                _ body: (UnsafeMutablePointer<TQ3TriMeshData>) -> R) throws(Fault) -> R {
        // Thirteen words, then the bounding box's two points and its flag.
        let words = try memory.words(address, 13 + 7)
        var allocations: [UnsafeMutableRawPointer] = []
        defer { allocations.forEach { $0.deallocate() } }
        func copy(_ words: [UInt32]) -> UnsafeMutableRawPointer? {
            guard !words.isEmpty else { return nil }
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: words.count * 4, alignment: 8)
            words.withUnsafeBytes { buffer.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            allocations.append(buffer)
            return buffer
        }
        func count(_ word: UInt32) throws(Fault) -> Int {
            guard word <= 1 << 20 else { throw .unsupported }
            return Int(word)
        }
        let triangles = try count(words[1]), edges = try count(words[5]), points = try count(words[9])
        func attributes(_ types: UInt32, at list: UInt32, elements: Int) throws(Fault) -> UnsafeMutablePointer<TQ3TriMeshAttributeData>? {
            let types = try count(types)
            guard types > 0 else { return nil }
            let entries = UnsafeMutablePointer<TQ3TriMeshAttributeData>.allocate(capacity: types)
            allocations.append(UnsafeMutableRawPointer(entries))
            for index in 0 ..< types {
                let entry = try memory.words(list &+ UInt32(index * 12), 3)
                let type = Int32(bitPattern: entry[0])
                var data: UnsafeMutableRawPointer?
                if type == kQ3AttributeTypeSurfaceShader.rawValue {
                    let shaders = UnsafeMutablePointer<OpaquePointer?>.allocate(capacity: max(elements, 1))
                    allocations.append(UnsafeMutableRawPointer(shaders))
                    for element in 0 ..< elements {
                        let token = try memory.word(entry[1] &+ UInt32(element * 4))
                        shaders[element] = token == 0 ? nil : try object(token)
                    }
                    data = UnsafeMutableRawPointer(shaders)
                } else if entry[1] != 0 {
                    data = copy(try memory.words(entry[1], elements * (try Self.wordCount(ofAttribute: type))))
                }
                var used: UnsafeMutablePointer<CChar>?
                if entry[2] != 0, elements > 0 {
                    let flags = try memory.bytes(entry[2], elements)
                    let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: elements)
                    for (element, flag) in flags.enumerated() { buffer[element] = CChar(bitPattern: flag) }
                    allocations.append(UnsafeMutableRawPointer(buffer))
                    used = buffer
                }
                entries[index] = TQ3TriMeshAttributeData(attributeType: type, data: data, attributeUseArray: used)
            }
            return entries
        }
        var mesh: TQ3TriMeshData = Self.zeroed()
        mesh.triMeshAttributeSet = words[0] == 0 ? nil : try object(words[0])
        mesh.numTriangles = words[1]
        mesh.triangles = copy(try memory.words(words[2], triangles * 3))?
            .bindMemory(to: TQ3TriMeshTriangleData.self, capacity: triangles)
            ?? UnsafeMutablePointer(bitPattern: MemoryLayout<TQ3TriMeshTriangleData>.alignment)!
        mesh.numTriangleAttributeTypes = words[3]
        mesh.triangleAttributeTypes = try attributes(words[3], at: words[4], elements: triangles)
        mesh.numEdges = words[5]
        mesh.edges = copy(try memory.words(words[6], edges * 4))?.bindMemory(to: TQ3TriMeshEdgeData.self, capacity: edges)
        mesh.numEdgeAttributeTypes = words[7]
        mesh.edgeAttributeTypes = try attributes(words[7], at: words[8], elements: edges)
        mesh.numPoints = words[9]
        mesh.points = copy(try memory.words(words[10], points * 3))?.bindMemory(to: TQ3Point3D.self, capacity: points)
        mesh.numVertexAttributeTypes = words[11]
        mesh.vertexAttributeTypes = try attributes(words[11], at: words[12], elements: points)
        mesh.bBox = words[13...].withUnsafeBytes { $0.loadUnaligned(as: TQ3BoundingBox.self) }
        return withUnsafeMutablePointer(to: &mesh) { body($0) }
    }
}
#endif
