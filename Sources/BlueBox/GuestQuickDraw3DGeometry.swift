#if QuickDraw3D
import CMORA
import CQuickDraw3D

/// Guest memory QuickDraw 3D's glue hands out for the arrays `Q3TriMesh_GetData` returns, from one block of
/// the guest's heap.
struct GuestArena {
    var base: UInt32 = 0
    var size: UInt32 = 0
    private var next: UInt32 = 0
    /// Freed blocks by their rounded size.
    private var free: [UInt32: [UInt32]] = [:]
    private var sizes: [UInt32: UInt32] = [:]

    init() {}

    init(base: UInt32, size: UInt32) {
        (self.base, self.size, next) = (base, size, base)
    }

    mutating func allocate(_ count: Int) throws(GuestQuickDraw3D.Fault) -> UInt32 {
        guard count > 0 else { return 0 }
        let rounded = UInt32(count + 15) & ~15
        if let address = free[rounded]?.popLast() { return address }
        guard rounded <= base + size - next else { throw .unsupported }
        defer { next += rounded }
        sizes[next] = rounded
        return next
    }

    mutating func release(_ address: UInt32) {
        guard let size = sizes[address], free[size]?.contains(address) != true else { return }
        free[size, default: []].append(address)
    }
}

extension GuestQuickDraw3D {

    /// A memory storage over bytes the host has, such as a file's.
    mutating func storage(_ bytes: [UInt8]) -> UInt32 {
        token(bytes.withUnsafeBufferPointer { Q3MemoryStorage_New($0.baseAddress, TQ3Uns32($0.count)) })
    }

    /// The calls on files, groups, transforms, attributes, geometry and the math.
    mutating func dispatchGeometry(_ name: String, frame: inout MORAInvocationFrame,
                                   memory: Memory) throws(Fault) -> Bool {
        var a = Arguments(frame, memory: memory)
        func bits<T: BitwiseCopyable>(_ word: UInt32) -> T {
            withUnsafeBytes(of: word) { $0.loadUnaligned(as: T.self) }
        }
        func next() throws(Fault) -> OpaquePointer { try object(try a.next()) }
        /// A structure the call reads through the next argument.
        func input<T: BitwiseCopyable>(_ type: T.Type) throws(Fault) -> T {
            try memory.value(try a.next(), as: type)
        }
        func status(_ value: TQ3Status) { frame.returnGPR = value.rawValue }

        switch name {
        // Files.
        case "Q3File_New": frame.returnGPR = token(Q3File_New())
        case "Q3File_SetStorage": status(Q3File_SetStorage(try next(), try next()))
        case "Q3File_OpenRead":
            let file = try next(), result = try a.next()
            var mode: TQ3FileMode = Self.zeroed()
            let opened = Q3File_OpenRead(file, &mode)
            status(opened)
            if result != 0 { try memory.put(result, value: mode) }
        case "Q3File_ReadObject": frame.returnGPR = token(Q3File_ReadObject(try next()))
        case "Q3File_IsEndOfFile": frame.returnGPR = UInt32(Q3File_IsEndOfFile(try next()).rawValue)
        case "Q3File_Close": status(Q3File_Close(try next()))

        // Objects and groups.
        case "Q3Object_IsDrawable": frame.returnGPR = UInt32(Q3Object_IsDrawable(try next()).rawValue)
        case "Q3Object_IsType":
            let target = try next()
            frame.returnGPR = UInt32(Q3Object_IsType(target, bits(try a.next())).rawValue)
        case "Q3Geometry_GetType": frame.returnGPR = UInt32(bitPattern: Q3Geometry_GetType(try next()))
        case "Q3Group_GetType": frame.returnGPR = UInt32(bitPattern: Q3Group_GetType(try next()))
        case "Q3Shader_GetType": frame.returnGPR = UInt32(bitPattern: Q3Shader_GetType(try next()))
        case "Q3DisplayGroup_New": frame.returnGPR = token(Q3DisplayGroup_New())
        case "Q3Group_CountObjects":
            let group = try next(), result = try a.next()
            var count: TQ3Uns32 = 0
            status(Q3Group_CountObjects(group, &count))
            try memory.put(result, words: [count])
        case "Q3Group_GetFirstPosition", "Q3Group_GetFirstPositionOfType":
            let group = try next()
            let type = name.hasSuffix("OfType") ? try a.next() : 0
            let result = try a.next()
            var position: TQ3GroupPosition?
            if name.hasSuffix("OfType") {
                status(Q3Group_GetFirstPositionOfType(group, bits(type), &position))
            } else {
                status(Q3Group_GetFirstPosition(group, &position))
            }
            try memory.put(result, words: [token(position)])
        case "Q3Group_GetNextPosition":
            let group = try next(), result = try a.next()
            var position: TQ3GroupPosition? = objects(try memory.word(result))
            status(Q3Group_GetNextPosition(group, &position))
            try memory.put(result, words: [token(position)])
        case "Q3Group_GetPositionObject":
            let group = try next(), position = try next(), result = try a.next()
            var found: OpaquePointer?
            status(Q3Group_GetPositionObject(group, position, &found))
            try memory.put(result, words: [token(found)])
        case "Q3Group_AddObjectBefore":
            frame.returnGPR = token(Q3Group_AddObjectBefore(try next(), try next(), try next()))
        case "Q3Group_RemovePosition": frame.returnGPR = token(Q3Group_RemovePosition(try next(), try next()))

        // Submitting.
        case "Q3Object_Submit": status(Q3Object_Submit(try next(), try next()))
        case "Q3Style_Submit": status(Q3Style_Submit(try next(), try next()))
        case "Q3Shader_Submit": status(Q3Shader_Submit(try next(), try next()))
        case "Q3Push_Submit": status(Q3Push_Submit(try next()))
        case "Q3ResetTransform_Submit": status(Q3ResetTransform_Submit(try next()))
        case "Q3MatrixTransform_Submit":
            var matrix = try input(TQ3Matrix4x4.self)
            status(Q3MatrixTransform_Submit(&matrix, try next()))
        case "Q3FogStyle_Submit":
            var data = try input(TQ3FogStyleData.self)
            status(Q3FogStyle_Submit(&data, try next()))
        case "Q3MemoryStorage_NewBuffer":
            // (buffer, validSize, bufferSize). The storage has a copy, not the guest's buffer.
            let buffer = try a.next(), size = try a.next()
            let bytes = buffer == 0 ? [] : try memory.bytes(buffer, Int(size))
            let made = bytes.withUnsafeBufferPointer { Q3MemoryStorage_New(buffer == 0 ? nil : $0.baseAddress, size) }
            frame.returnGPR = token(made)
        case "Q3MemoryStorage_SetBuffer":
            let storage = try next(), buffer = try a.next(), size = try a.next()
            let bytes = buffer == 0 ? [] : try memory.bytes(buffer, Int(size))
            frame.returnGPR = bytes.withUnsafeBufferPointer {
                Q3MemoryStorage_Set(storage, buffer == 0 ? nil : $0.baseAddress, size)
            }.rawValue
        case "Q3MemoryStorage_GetBuffer":
            // (storage, buffer, validSize, bufferSize): a copy in the guest's memory, which changes to it
            // don't reach.
            let storage = try next(), result = try a.next(), valid = try a.next(), capacity = try a.next()
            var size: TQ3Uns32 = 0, read: TQ3Uns32 = 0
            var found = Q3Storage_GetSize(storage, &size)
            var bytes = [UInt8](repeating: 0, count: Int(size))
            if found == kQ3Success, size > 0 {
                found = bytes.withUnsafeMutableBufferPointer { Q3Storage_GetData(storage, 0, size, $0.baseAddress!, &read) }
            }
            if found == kQ3Success {
                let block = try arena.allocate(max(1, bytes.count))
                guard block != 0 else { throw Fault.unsupported }
                try memory.put(block, bytes)
                if result != 0 { try memory.put(result, words: [block]) }
                if valid != 0 { try memory.put(valid, words: [size]) }
                if capacity != 0 { try memory.put(capacity, words: [size]) }
            }
            status(found)
        case "Q3TriMesh_Submit":
            let address = try a.next(), view = try next()
            status(try withTriMesh(at: address, memory: memory) { Q3TriMesh_Submit($0, view) })
        case "Q3Shader_SetUVTransform":
            let shader = try next()
            var matrix = try input(TQ3Matrix3x3.self)
            status(Q3Shader_SetUVTransform(shader, &matrix))
        case "Q3PhongIllumination_New": frame.returnGPR = token(Q3PhongIllumination_New())
        case "Q3View_StartBoundingBox":
            let view = try next()
            status(Q3View_StartBoundingBox(view, bits(try a.next())))
        case "Q3View_EndBoundingBox":
            let view = try next(), result = try a.next()
            var box: TQ3BoundingBox = Self.zeroed()
            frame.returnGPR = UInt32(truncatingIfNeeded: Q3View_EndBoundingBox(view, &box).rawValue)
            try memory.put(result, value: box)

        // Transforms and matrices. Each of the matrix calls returns the matrix it wrote.
        case "Q3MatrixTransform_New":
            var matrix = try input(TQ3Matrix4x4.self)
            frame.returnGPR = token(Q3MatrixTransform_New(&matrix))
        case "Q3MatrixTransform_Set":
            let transform = try next()
            var matrix = try input(TQ3Matrix4x4.self)
            status(Q3MatrixTransform_Set(transform, &matrix))
        case "Q3Transform_GetMatrix":
            let transform = try next(), result = try a.next()
            var matrix: TQ3Matrix4x4 = Self.zeroed()
            Q3Transform_GetMatrix(transform, &matrix)
            try memory.put(result, value: matrix)
            frame.returnGPR = result
        case "Q3Matrix4x4_SetIdentity", "Q3Matrix4x4_SetScale", "Q3Matrix4x4_SetTranslate",
             "Q3Matrix4x4_SetRotate_X", "Q3Matrix4x4_SetRotate_Y", "Q3Matrix4x4_SetRotate_Z",
             "Q3Matrix4x4_SetRotate_XYZ":
            let result = try a.next()
            var matrix: TQ3Matrix4x4 = Self.zeroed()
            switch name {
            case "Q3Matrix4x4_SetIdentity": Q3Matrix4x4_SetIdentity(&matrix)
            case "Q3Matrix4x4_SetRotate_X": Q3Matrix4x4_SetRotate_X(&matrix, a.nextFloat())
            case "Q3Matrix4x4_SetRotate_Y": Q3Matrix4x4_SetRotate_Y(&matrix, a.nextFloat())
            case "Q3Matrix4x4_SetRotate_Z": Q3Matrix4x4_SetRotate_Z(&matrix, a.nextFloat())
            default:
                let x = a.nextFloat(), y = a.nextFloat(), z = a.nextFloat()
                if name == "Q3Matrix4x4_SetScale" {
                    Q3Matrix4x4_SetScale(&matrix, x, y, z)
                } else if name == "Q3Matrix4x4_SetTranslate" {
                    Q3Matrix4x4_SetTranslate(&matrix, x, y, z)
                } else {
                    Q3Matrix4x4_SetRotate_XYZ(&matrix, x, y, z)
                }
            }
            try memory.put(result, value: matrix)
            frame.returnGPR = result
        case "Q3Matrix3x3_SetTranslate":
            let result = try a.next()
            var matrix: TQ3Matrix3x3 = Self.zeroed()
            let x = a.nextFloat(), y = a.nextFloat()
            Q3Matrix3x3_SetTranslate(&matrix, x, y)
            try memory.put(result, value: matrix)
            frame.returnGPR = result
        case "Q3Matrix4x4_Multiply":
            var first = try input(TQ3Matrix4x4.self), second = try input(TQ3Matrix4x4.self)
            let result = try a.next()
            var product: TQ3Matrix4x4 = Self.zeroed()
            Q3Matrix4x4_Multiply(&first, &second, &product)
            try memory.put(result, value: product)
            frame.returnGPR = result
        case "Q3Matrix4x4_Transpose":
            var matrix = try input(TQ3Matrix4x4.self)
            let result = try a.next()
            var transposed: TQ3Matrix4x4 = Self.zeroed()
            Q3Matrix4x4_Transpose(&matrix, &transposed)
            try memory.put(result, value: transposed)
            frame.returnGPR = result

        // Points and vectors.
        case "Q3Point3D_Transform":
            var point = try input(TQ3Point3D.self), matrix = try input(TQ3Matrix4x4.self)
            let result = try a.next()
            var moved: TQ3Point3D = Self.zeroed()
            Q3Point3D_Transform(&point, &matrix, &moved)
            try memory.put(result, value: moved)
            frame.returnGPR = result
        case "Q3Vector3D_Transform":
            var vector = try input(TQ3Vector3D.self), matrix = try input(TQ3Matrix4x4.self)
            let result = try a.next()
            var moved: TQ3Vector3D = Self.zeroed()
            Q3Vector3D_Transform(&vector, &matrix, &moved)
            try memory.put(result, value: moved)
            frame.returnGPR = result
        case "Q3Vector3D_Cross":
            var first = try input(TQ3Vector3D.self), second = try input(TQ3Vector3D.self)
            let result = try a.next()
            var cross: TQ3Vector3D = Self.zeroed()
            Q3Vector3D_Cross(&first, &second, &cross)
            try memory.put(result, value: cross)
            frame.returnGPR = result
        case "Q3Vector2D_Normalize":
            var vector = try input(TQ3Vector2D.self)
            let result = try a.next()
            var normalized: TQ3Vector2D = Self.zeroed()
            Q3Vector2D_Normalize(&vector, &normalized)
            try memory.put(result, value: normalized)
            frame.returnGPR = result
        case "Q3Point3D_CrossProductTri":
            var first = try input(TQ3Point3D.self), second = try input(TQ3Point3D.self)
            var third = try input(TQ3Point3D.self)
            let result = try a.next()
            var cross: TQ3Vector3D = Self.zeroed()
            Q3Point3D_CrossProductTri(&first, &second, &third, &cross)
            try memory.put(result, value: cross)
            frame.returnGPR = result
        case "Q3Point3D_Distance":
            var first = try input(TQ3Point3D.self), second = try input(TQ3Point3D.self)
            frame.returnFPR = Double(Q3Point3D_Distance(&first, &second))
        case "Q3Point2D_Distance":
            var first = try input(TQ3Point2D.self), second = try input(TQ3Point2D.self)
            frame.returnFPR = Double(Q3Point2D_Distance(&first, &second))
        case "Q3Point3D_To3DTransformArray", "Q3Point3D_To4DTransformArray":
            // (in, matrix, out, count, inStride, outStride)
            let source = try a.next()
            var matrix = try input(TQ3Matrix4x4.self)
            let result = try a.next(), count = try a.next(), inStride = try a.next(), outStride = try a.next()
            guard count <= 1 << 20 else { throw .unsupported }
            let fourth = name == "Q3Point3D_To4DTransformArray"
            for index in 0 ..< count {
                var point = try memory.value(source &+ index &* inStride, as: TQ3Point3D.self)
                let destination = result &+ index &* outStride
                if fourth {
                    var moved: TQ3RationalPoint4D = Self.zeroed()
                    Q3Point3D_To4DTransformArray(&point, &matrix, &moved, 1, 12, 16)
                    try memory.put(destination, value: moved)
                } else {
                    var moved: TQ3Point3D = Self.zeroed()
                    Q3Point3D_Transform(&point, &matrix, &moved)
                    try memory.put(destination, value: moved)
                }
            }
            status(kQ3Success)

        // Attributes.
        case "Q3AttributeSet_Contains":
            let set = try next()
            frame.returnGPR = UInt32(Q3AttributeSet_Contains(set, bits(try a.next())).rawValue)
        case "Q3AttributeSet_Clear":
            let set = try next()
            status(Q3AttributeSet_Clear(set, bits(try a.next())))
        case "Q3AttributeSet_GetNextAttributeType":
            let set = try next(), result = try a.next()
            var type: TQ3AttributeType = bits(try memory.word(result))
            status(Q3AttributeSet_GetNextAttributeType(set, &type))
            try memory.put(result, words: [UInt32(bitPattern: type)])
        case "Q3AttributeSet_Get":
            let set = try next()
            let type = Int32(bitPattern: try a.next()), result = try a.next()
            if type == kQ3AttributeTypeSurfaceShader.rawValue {
                var shader: OpaquePointer?
                status(Q3AttributeSet_Get(set, type, &shader))
                try memory.put(result, words: [token(shader)])
            } else {
                var words = [UInt32](repeating: 0, count: try Self.wordCount(ofAttribute: type))
                let found = words.withUnsafeMutableBytes { Q3AttributeSet_Get(set, type, $0.baseAddress!) }
                status(found)
                if found == kQ3Success, result != 0 { try memory.put(result, words: words) }
            }

        // Geometry.
        case "Q3TriMesh_SetData":
            let mesh = try next(), address = try a.next()
            status(try withTriMesh(at: address, memory: memory) { Q3TriMesh_SetData(mesh, $0) })
        case "Q3TriMesh_GetData":
            let mesh = try next(), result = try a.next()
            var data: TQ3TriMeshData = Self.zeroed()
            let found = Q3TriMesh_GetData(mesh, &data)
            status(found)
            if found == kQ3Success {
                try give(data, at: result, memory: memory)
                // The reference to the attribute set is the guest's until it empties the data: it may go on
                // using the handle after the mesh is disposed of.
                handedOutSets[result] = data.triMeshAttributeSet
                data.triMeshAttributeSet = nil
                Q3TriMesh_EmptyData(&data)
            }
        case "Q3TriMesh_EmptyData":
            let address = try a.next()
            for block in handedOut.removeValue(forKey: address) ?? [] { arena.release(block) }
            if let set = handedOutSets.removeValue(forKey: address) { Q3Object_Dispose(set) }
        default:
            return false
        }
        return true
    }

    /// Writes a mesh's data as the guest has it, its arrays in guest memory that `Q3TriMesh_EmptyData` frees.
    private mutating func give(_ data: TQ3TriMeshData, at address: UInt32, memory: Memory) throws(Fault) {
        var blocks: [UInt32] = []
        func block(_ words: [UInt32]) throws(Fault) -> UInt32 {
            let made = try arena.allocate(words.count * 4)
            if made != 0 {
                try memory.put(made, words: words)
                blocks.append(made)
            }
            return made
        }
        func words(_ pointer: UnsafeRawPointer?, _ count: Int) -> [UInt32] {
            guard let pointer, count > 0 else { return [] }
            return (0 ..< count).map { pointer.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) }
        }
        func attributes(_ types: TQ3Uns32, _ list: UnsafeMutablePointer<TQ3TriMeshAttributeData>?,
                        elements: Int) throws(Fault) -> UInt32 {
            guard let list, types > 0 else { return 0 }
            var entries: [UInt32] = []
            for index in 0 ..< Int(types) {
                let entry = list[index]
                let type = Int32(entry.attributeType)
                var values: UInt32 = 0
                if type == kQ3AttributeTypeSurfaceShader.rawValue, let pointer = entry.data {
                    let shaders = pointer.assumingMemoryBound(to: OpaquePointer?.self)
                    var tokens: [UInt32] = []
                    for element in 0 ..< elements { tokens.append(token(shaders[element])) }
                    values = try block(tokens)
                } else if let pointer = entry.data {
                    values = try block(words(pointer, elements * (try Self.wordCount(ofAttribute: type))))
                }
                var used: UInt32 = 0
                if let flags = entry.attributeUseArray, elements > 0 {
                    used = try arena.allocate(elements)
                    try memory.put(used, (0 ..< elements).map { UInt8(bitPattern: flags[$0]) })
                    blocks.append(used)
                }
                entries += [UInt32(bitPattern: type), values, used]
            }
            return try block(entries)
        }
        let triangles = Int(data.numTriangles), edges = Int(data.numEdges), points = Int(data.numPoints)
        var out: [UInt32] = [token(data.triMeshAttributeSet), data.numTriangles]
        out.append(try block(words(data.triangles, triangles * 3)))
        out.append(data.numTriangleAttributeTypes)
        out.append(try attributes(data.numTriangleAttributeTypes, data.triangleAttributeTypes, elements: triangles))
        out.append(data.numEdges)
        out.append(try block(words(data.edges, edges * 4)))
        out.append(data.numEdgeAttributeTypes)
        out.append(try attributes(data.numEdgeAttributeTypes, data.edgeAttributeTypes, elements: edges))
        out.append(data.numPoints)
        out.append(try block(words(data.points, points * 3)))
        out.append(data.numVertexAttributeTypes)
        out.append(try attributes(data.numVertexAttributeTypes, data.vertexAttributeTypes, elements: points))
        withUnsafeBytes(of: data.bBox) { bytes in
            out += (0 ..< 7).map { bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) }
        }
        try memory.put(address, words: out)
        handedOut[address] = blocks
    }
}
#endif
