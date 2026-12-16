import CMORA
import Graphite

/// QuickTime for the guest: the graphics importer over Graphite's, and movies that are over as soon as
/// they start, since nothing plays them yet.
struct GuestQuickTime {
    static let library = "QuickTimeLib"
    var importers: [UInt32: (importer: GraphicsImporter, port: UInt32)] = [:]
    var lastImporter: UInt32 = 0x5154_0000
}

extension ToolboxRuntime {

    /// Serves a QuickTimeLib call. Nil for one that isn't served; false when guest memory refuses an access.
    mutating func quickTimeCall(_ name: String, frame: inout MORAInvocationFrame) -> Bool? {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(4)) }
        var result: UInt32 = 0
        heap.memory.clearFault()
        do throws(MacError) {
            switch name {
            case "EnterMovies", "ExitMovies", "StartMovie", "StopMovie", "MoviesTask", "GoToBeginningOfMovie",
                 "SetMovieBox", "SetMovieGWorld", "DisposeMovie", "CloseMovieFile":
                break
            case "IsMovieDone": result = 1
            case "OpenMovieFile":
                // OpenMovieFile(fileSpec, resRefNum, permission).
                try heap.memory.write([0, 1], at: a[1])
            case "NewMovieFromFile":
                // NewMovieFromFile(movie, resRefNum, resId, resName, flags, dataRefWasChanged).
                try heap.memory.write(GuestPortCodec.bytes(UInt32(0x514D_0001)), at: a[0])
            case "GetMovieBox":
                try heap.memory.write([UInt8](repeating: 0, count: 8), at: a[1])
            case "GetGraphicsImporterForFile":
                // GetGraphicsImporterForFile(fileSpec, outImporter).
                let spec = try GuestFileManager.spec(try heap.memory.read(a[0], count: 70))
                let importer = try GraphicsImporter(file: try fileBytes(spec))
                quickTime.lastImporter += 4
                quickTime.importers[quickTime.lastImporter] = (importer, 0)
                try heap.memory.write(GuestPortCodec.bytes(quickTime.lastImporter), at: a[1])
            case "GraphicsImportGetBoundsRect", "GraphicsImportGetNaturalBounds":
                let (importer, _) = try importer(a[0])
                try heap.memory.write(GuestPortCodec.bytes(importer.boundsRect), at: a[1])
            case "GraphicsImportSetGWorld":
                _ = try importer(a[0])
                quickTime.importers[a[0]]?.port = a[1]
            case "GraphicsImportDraw":
                let (importer, port) = try importer(a[0])
                try draw(into: port == 0 ? nil : port) { target in
                    importer.port = target
                    try? importer.draw()
                    importer.port = nil
                }
            case "CloseComponent":
                quickTime.importers[a[0]] = nil
            default: return nil
            }
            frame.returnGPR = result
        } catch {
            heap.keepMemoryFault()
            if heap.memoryFault != nil { return false }
            frame.returnGPR = UInt32(bitPattern: error.code)
        }
        return true
    }

    private func importer(_ token: UInt32) throws(MacError) -> (GraphicsImporter, UInt32) {
        guard let entry = quickTime.importers[token] else { throw .parameter }
        return (entry.importer, entry.port)
    }
}
