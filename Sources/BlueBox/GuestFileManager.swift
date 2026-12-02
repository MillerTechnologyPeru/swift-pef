import Graphite

/// A file explicitly mounted in the initial read-only guest volume.
struct GuestFile {
    let name: PascalString
    let dataFork: [UInt8]
    var resourceFork: [UInt8] = []
}

/// The guest's File Manager: Graphite's `FileSystem` over a `SnapshotCatalog` of the mounted files,
/// which owns names, forks, marks and reference numbers. Guest names are catalog keys; they are
/// never interpreted as host filesystem paths.
struct GuestFileManager {
    static let volume: Int16 = -100
    /// The POSIX volume of Graphite's file system, which BlueBox keeps from the guest.
    static let hostVolume: Int16 = -101
    let catalog: SnapshotCatalog
    let files: FileSystem

    /// Files whose names HFS would refuse (empty, over 31 bytes, with a colon or a duplicate) aren't mounted.
    init(files: [GuestFile] = []) {
        func entry(_ file: GuestFile) -> SnapshotCatalog.Entry {
            .file(SnapshotCatalog.File(name: file.name, dataFork: file.dataFork, resourceFork: file.resourceFork))
        }
        var mounted: [SnapshotCatalog.Entry] = []
        var catalog: SnapshotCatalog?
        for file in files {
            if let next = try? SnapshotCatalog(volume: Self.volume, name: PascalString(bytes: Array("BlueBox".utf8)),
                                               contents: mounted + [entry(file)]) {
                mounted.append(entry(file))
                catalog = next
            }
        }
        self.catalog = catalog ?? (try! SnapshotCatalog(volume: Self.volume, name: PascalString(bytes: Array("BlueBox".utf8)),
                                                        contents: []))
        // The guest's only volume is the catalog, mounted as volume -100. The file system's own POSIX volume
        // has another number and is never given to the guest, so no call can reach the host's files.
        let files = FileSystem(volume: Volume(reference: Self.hostVolume, name: "Host"))
        try? files.mount(self.catalog)
        self.files = files
    }

    static func spec(_ bytes: [UInt8]) throws(MacError) -> FileSpec {
        try FileSpecGuestCodec.decode(bytes)
    }

    static func bytes(_ spec: FileSpec) -> [UInt8] {
        (try? FileSpecGuestCodec.encode(spec)) ?? [UInt8](repeating: 0, count: FileSpecGuestCodec.byteCount)
    }

    /// Volume 0 and folder 0 are the default volume and the root, which the caller resolves.
    private func resolved(_ spec: FileSpec) -> FileSpec {
        FileSpec(volume: spec.volume == 0 ? Self.volume : spec.volume,
                 parent: spec.parent.rawValue == 0 ? .root : spec.parent, name: spec.name)
    }

    func validate(_ spec: FileSpec) throws(MacError) { _ = try catalog.file(resolved(spec)) }

    func open(_ spec: FileSpec, permission: Int8, resource: Bool) throws(MacError) -> Int16 {
        guard (0...4).contains(permission) else { throw .parameter }
        return try files.open(resolved(spec), in: catalog, fork: resource ? .resource : .data,
                              permission: ForkPermission(permission)).reference
    }

    func close(_ reference: Int16) throws(MacError) { try files.close(reference) }

    func size(_ reference: Int16) throws(MacError) -> UInt32 {
        let outcome = FileManagerIO.getEndOfFile(IOParam(reference: reference), in: files)
        guard outcome.result == .success else { throw outcome.result }
        return outcome.param.miscellaneous
    }

    func position(_ reference: Int16) throws(MacError) -> UInt32 {
        let outcome = FileManagerIO.getPosition(IOParam(reference: reference), in: files)
        guard outcome.result == .success else { throw outcome.result }
        return UInt32(bitPattern: outcome.param.positionOffset)
    }

    /// SetFPos. A mark past the end stops at the end, and the call reports eofErr.
    func seek(_ reference: Int16, mode: UInt16, offset: Int32) throws(MacError) {
        guard mode <= 3 else { throw .parameter }
        let outcome = FileManagerIO.setPosition(IOParam(reference: reference, positionMode: mode, positionOffset: offset),
                                                in: files)
        guard outcome.result == .success else { throw outcome.result }
    }

    /// PBRead: reads through `copy`, which puts the bytes in guest memory. If it throws, nothing was
    /// read and the mark stays. Returns the finished call, whose result may be eofErr.
    func read(_ param: IOParam, copy: ([UInt8]) throws -> Void) throws -> FileManagerIO.Outcome {
        switch FileManagerIO.read(param, in: files) {
        case .finished(let outcome):
            return outcome
        case .copy(let pending):
            do { try copy(pending.bytes) } catch {
                _ = FileManagerIO.abandon(pending, error: .memoryAddress)
                throw error
            }
            return FileManagerIO.commit(pending)
        }
    }

    /// Puts a fork's mark back, for a call whose results the guest's memory refused after the read.
    func restoreMark(_ reference: Int16, to mark: UInt32) {
        try? files.fork(reference)?.seek(.start(Int64(mark)))
    }

    /// FSRead: a read at the mark; the Boolean is whether the end came first.
    func read(_ reference: Int16, count: Int32, output: ([UInt8]) throws -> Void) throws -> Bool {
        let outcome = try read(IOParam(reference: reference, requestCount: count), copy: output)
        guard outcome.result == .success || outcome.result == .endOfFile else { throw outcome.result }
        return outcome.result == .endOfFile
    }
}
