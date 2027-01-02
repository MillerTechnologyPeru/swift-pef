import Graphite

/// A file explicitly mounted in the initial read-only guest volume.
struct GuestFile {
    let name: PascalString
    let dataFork: [UInt8]
    var resourceFork: [UInt8] = []
    /// What a folder holds; nil for a file.
    var contents: [GuestFile]? = nil
}

/// The guest's File Manager: Graphite's `FileSystem` over a `SnapshotCatalog` of the mounted files,
/// which owns names, forks, marks and reference numbers. Guest names are catalog keys; they are
/// never interpreted as host filesystem paths.
struct GuestFileManager {
    static let volume: Int16 = -100
    /// The writable volume: a folder of the host's made for the run, whose root is folder 2 to the guest.
    static let scratchVolume: Int16 = -101
    let catalog: SnapshotCatalog
    let files: FileSystem
    /// The Desktop Manager: each volume has a reference number and a desktop database with nothing in it.
    let desktop: DesktopManager
    let sandbox: GuestSandbox
    /// The sandbox root's folder ID in Graphite's file system, which the guest sees as 2.
    let rootID: DirectoryID

    /// Files whose names HFS would refuse (empty, over 31 bytes, with a colon or a duplicate) aren't mounted.
    init(files: [GuestFile] = []) {
        func entry(_ file: GuestFile) -> SnapshotCatalog.Entry {
            if let contents = file.contents { return .folder(file.name, contents.map(entry)) }
            return .file(SnapshotCatalog.File(name: file.name, dataFork: file.dataFork, resourceFork: file.resourceFork))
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
        // The guest has two volumes: the catalog, mounted as -100, read-only, and the scratch volume, -101,
        // which is Graphite's POSIX volume. That one is the host's whole file system, so every call is
        // routed first (`route`): to its volume, a folder inside the sandbox and a name that stays there.
        let sandbox = GuestSandbox()!
        let files = FileSystem(defaultFolder: sandbox.root, knownFolders: [sandbox.root],
                               folders: FolderLocations { _ in nil },
                               volume: Volume(reference: Self.scratchVolume, name: "Scratch", spacePath: sandbox.root))
        try? files.mount(self.catalog)
        self.files = files
        self.desktop = DesktopManager(files: files)
        self.sandbox = sandbox
        self.rootID = files.directoryID(ofFolder: sandbox.root) ?? .root
    }

    /// The writable volume as a file dialog shows it: the sandbox's root is the volume's, with its desktop
    /// folder above, so that the dialog leads to no folder of the host's.
    var browser: FileBrowser {
        let volume = FileBrowserVolume(reference: Self.scratchVolume, name: files.volume.name, rootPath: sandbox.root)
        return FileBrowser(fileSystem: files, volumes: [volume], desktopFolder: sandbox.root + "/Desktop Folder")
    }

    // MARK: Keeping the guest in the sandbox

    /// A name the guest can give on the scratch volume: one item of a folder. A colon would make it a path,
    /// which could name the host's root or go up a folder, and "." and ".." are folders the sandbox is in.
    static func isPlainName(_ name: PascalString) -> Bool {
        !name.bytes.contains(UInt8(ascii: ":")) && name.bytes != [0x2E] && name.bytes != [0x2E, 0x2E]
            && !name.bytes.contains(0)
    }

    /// Whether a host path is the sandbox or inside it.
    private func isInside(_ path: String) -> Bool {
        path == sandbox.root || path.hasPrefix(sandbox.root + "/")
    }

    /// The volume and folder a guest's call names, as Graphite's file system takes them. Volume 0 is the
    /// catalog, as before; folder 0 and 2 on the scratch volume are the sandbox's root; any other folder
    /// has to be one inside it. Anything else is nsvErr or dirNFErr, and a name that isn't plain fnfErr
    /// (`allowingPath` leaves it to a create, which refuses a colon itself).
    func route(volume: Int16, directory: UInt32, name: PascalString? = nil,
               allowingPath: Bool = false) throws(MacError) -> (volume: Int16, directory: UInt32) {
        let volume = volume == 0 ? Self.volume : volume
        switch volume {
        case Self.volume:
            return (volume, directory == 0 ? DirectoryID.root.rawValue : directory)
        case Self.scratchVolume:
            if let name, !Self.isPlainName(name), !(allowingPath && !name.bytes.isEmpty && name.bytes != [0x2E]
                && name.bytes != [0x2E, 0x2E] && !name.bytes.contains(0)) { throw .fileNotFound }
            if directory == 0 || directory == DirectoryID.root.rawValue { return (volume, rootID.rawValue) }
            guard let path = files.path(ofDirectory: DirectoryID(directory)), isInside(path) else { throw .directoryNotFound }
            return (volume, directory)
        default:
            throw .noSuchVolume
        }
    }

    /// The folder and name a partial pathname ends at on the scratch volume, whose calls take only plain
    /// names: each folder on the way has to be there (dirNFErr). Anything else comes back as given, the
    /// catalog taking paths itself and `route` refusing what neither takes.
    func walk(volume: Int16, directory: UInt32, path: PascalString) throws(MacError)
        -> (directory: UInt32, name: PascalString) {
        let parts = path.bytes.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false)
            .map { PascalString(bytes: Array($0)) }
        // A leading colon and then plain names: no step up, and no volume's name.
        guard volume == Self.scratchVolume, parts.count > 2, parts[0].bytes.isEmpty,
              parts.dropFirst().allSatisfy(Self.isPlainName) else { return (directory, path) }
        var directory = directory
        for folder in parts[1 ..< parts.count - 1] {
            let routed = try route(volume: volume, directory: directory, name: folder)
            let (spec, exists) = try files.makeSpec(volume: routed.volume, directory: Int32(bitPattern: routed.directory),
                                                    name: folder)
            guard exists, let host = files.path(of: spec), let id = files.directoryID(ofFolder: host) else {
                throw .directoryNotFound
            }
            directory = unrouted(id.rawValue)
        }
        return (directory, parts[parts.count - 1])
    }

    /// A spec from the guest, as Graphite takes it.
    func route(_ spec: FileSpec, allowingPath: Bool = false) throws(MacError) -> FileSpec {
        let routed = try route(volume: spec.volume, directory: spec.parent.rawValue, name: spec.name, allowingPath: allowingPath)
        return FileSpec(volume: routed.volume, parent: DirectoryID(routed.directory), name: spec.name)
    }

    /// A folder ID for the guest: the sandbox's root is 2.
    func unrouted(_ id: UInt32) -> UInt32 {
        id == rootID.rawValue ? DirectoryID.root.rawValue : id
    }

    /// A spec for the guest.
    func unrouted(_ spec: FileSpec) -> FileSpec {
        guard spec.volume == Self.scratchVolume else { return spec }
        return FileSpec(volume: spec.volume, parent: DirectoryID(unrouted(spec.parent.rawValue)), name: spec.name)
    }

    /// FindFolder: the folder of a type on the scratch volume, whose volume and ID go to the guest.
    func folder(type: UInt32) -> (volume: Int16, directory: UInt32)? {
        guard let path = GuestSandbox.folders.first(where: { $0.type == type })?.path,
              let id = files.directoryID(ofFolder: sandbox.root + "/" + path) else { return nil }
        return (Self.scratchVolume, unrouted(id.rawValue))
    }

    /// The Catalog Manager's reads: PBGetCatInfo, with Graphite deciding what it reports.
    func catalogInfo(_ guest: CatalogInfoParam, name: PascalString?) -> (param: CatalogInfoParam, name: PascalString?, result: MacError) {
        var param = guest
        do {
            let routed = try route(volume: guest.volume, directory: guest.directoryID,
                                   name: guest.directoryIndex == 0 ? name : nil)
            param.volume = routed.volume
            param.directoryID = routed.directory
        } catch {
            var failed = guest
            failed.result = Int16(truncatingIfNeeded: error.code)
            return (failed, nil, error)
        }
        let found = files.getCatalogInfo(param, name: name)
        var result = found.param
        if param.volume == Self.scratchVolume, found.result == .success {
            // The sandbox's root is folder 2 and its parent 1; the guest's own volume and ID stay as given.
            let isRoot = result.directoryID == rootID.rawValue
            result.directoryID = unrouted(result.directoryID)
            result.parentID = isRoot ? DirectoryID.rootParent.rawValue : unrouted(result.parentID)
        }
        return (result, found.name, found.result)
    }

    /// A call that makes or removes an item. The catalog volume is write-protected; on the scratch volume
    /// Graphite's File Manager decides the result. A folder made gives its ID.
    enum Change { case createFile, createDirectory, delete }

    @discardableResult
    func change(_ change: Change, volume: Int16, directory: UInt32, name: PascalString) throws(MacError) -> UInt32? {
        if (volume == 0 ? Self.volume : volume) == Self.volume { throw .writeProtected }
        let routed = try route(volume: volume, directory: directory, name: name, allowingPath: change != .delete)
        let spec = FileSpec(volume: routed.volume, parent: DirectoryID(routed.directory), name: name)
        switch change {
        case .createFile: try files.createFile(spec, creator: FourCharCode(0), type: FourCharCode(0))
        case .createDirectory: return unrouted(try files.createDirectory(spec).rawValue)
        case .delete: try files.delete(spec)
        }
        return nil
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
        if spec.volume == Self.scratchVolume {
            return try files.open(route(spec), fork: resource ? .resource : .data,
                                  permission: ForkPermission(permission)).reference
        }
        return try files.open(resolved(spec), in: catalog, fork: resource ? .resource : .data,
                              permission: ForkPermission(permission)).reference
    }

    /// FSpOpenResFile: a file's resource fork, made the current resource file. A scratch file's is opened
    /// in place, so what the guest changes is kept; a catalog file's is its snapshot.
    func openResourceFile(_ spec: FileSpec, permission: Int8, in chain: ResourceChain) throws(MacError) -> Int16 {
        guard (0...4).contains(permission) else { throw .parameter }
        if spec.volume == Self.scratchVolume {
            let routed = try route(spec)
            guard let path = files.path(of: routed) else { throw .directoryNotFound }
            return try chain.open(path, fork: .resource, permission: ForkPermission(permission))
        }
        return try chain.open(bytes: try catalog.file(resolved(spec)).resourceFork)
    }

    /// FSpCreateResFile: a file with an empty resource fork, made if it isn't there. The catalog refuses.
    func createResourceFile(_ spec: FileSpec, creator: FourCharCode, type: FourCharCode,
                            in chain: ResourceChain) throws(MacError) {
        guard spec.volume == Self.scratchVolume else { throw .writeProtected }
        let routed = try route(spec)
        guard let path = files.path(of: routed) else { throw .directoryNotFound }
        try chain.create(path, finderInfo: FinderInfo(type: type, creator: creator))
    }

    /// A file's type, creator, flags and the rest of its FInfo, 16 bytes. FSpGetFInfo is a file's only:
    /// a folder is fnfErr.
    func finderInfo(_ spec: FileSpec) throws(MacError) -> [UInt8] {
        let info: CatalogInfo
        if spec.volume == Self.scratchVolume {
            guard let path = files.path(of: try route(spec)) else { throw .directoryNotFound }
            info = try files.catalogInfo(at: path)
        } else {
            info = try catalog.catalogInfo(resolved(spec))
        }
        guard !info.isDirectory else { throw .fileNotFound }
        return Array(info.finderInfo.bytes.prefix(16))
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
