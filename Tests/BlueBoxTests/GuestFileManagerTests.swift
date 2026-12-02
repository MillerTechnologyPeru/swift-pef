import CMORA
import Graphite
import Testing
@testable import BlueBox

@Suite struct GuestFileManagerTests {
    private var file: GuestFile {
        GuestFile(name: PascalString(bytes: Array("Read Me".utf8)), dataFork: [1, 2, 3, 4], resourceFork: [9, 8])
    }
    private var spec: FileSpec {
        FileSpec(volume: -100, parent: .root, name: PascalString(bytes: Array("read me".utf8)))
    }

    @Test func packedSpecAndIndependentForkMarks() throws {
        var manager = GuestFileManager(files: [file])
        let packed = GuestFileManager.bytes(spec)
        #expect(packed.count == 70)
        #expect(packed.prefix(7) == [0xFF, 0x9C, 0, 0, 0, 2, 7])
        #expect(try GuestFileManager.spec(packed) == spec)
        let first = try manager.open(spec, permission: 0, resource: false)
        let second = try manager.open(spec, permission: 1, resource: false)
        let resource = try manager.open(spec, permission: 1, resource: true)
        #expect(first != second)
        var bytes: [UInt8] = []
        let eof = try manager.read(first, count: 2) { bytes = $0 }
        #expect(!eof)
        #expect(bytes == [1, 2])
        #expect(try manager.position(first) == 2)
        #expect(try manager.position(second) == 0)
        #expect(try manager.size(resource) == 2)
        let partial = try manager.read(resource, count: 4) { bytes = $0 }
        #expect(partial)
        #expect(bytes == [9, 8])
        #expect(try manager.position(resource) == 2)
        try manager.close(first)
        #expect(throws: MacError.referenceNumber) { try manager.size(first) }
    }

    @Test func seeksAndFailedOutputPreservePosition() throws {
        var manager = GuestFileManager(files: [file])
        let reference = try manager.open(spec, permission: 1, resource: false)
        try manager.seek(reference, mode: 2, offset: -1)
        #expect(try manager.position(reference) == 3)
        #expect(throws: ToolboxMemoryFault(address: 0, write: true)) {
            try manager.read(reference, count: 1) { _ in throw ToolboxMemoryFault(address: 0, write: true) }
        }
        #expect(try manager.position(reference) == 3)
        try manager.seek(reference, mode: 3, offset: -2)
        try manager.seek(reference, mode: 0, offset: Int32.max)
        #expect(try manager.position(reference) == 1)
        #expect(throws: MacError.position) { try manager.seek(reference, mode: 1, offset: -1) }
        // Mac OS 9.2.2: a mark past the end stops at the end, and the call reports eofErr.
        #expect(throws: MacError.endOfFile) { try manager.seek(reference, mode: 1, offset: 5) }
        #expect(try manager.position(reference) == 4)
        #expect(throws: MacError.parameter) { try manager.read(reference, count: -1) { _ in } }
        #expect(try manager.position(reference) == 4)
    }

    @Test func catalogAndPermissionsReturnSpecificErrors() throws {
        var manager = GuestFileManager(files: [file])
        for permission: Int8 in [2, 3, 4] {
            #expect(throws: MacError.permission) { try manager.open(spec, permission: permission, resource: false) }
        }
        var invalid = spec
        invalid.volume = -1
        #expect(throws: MacError.noSuchVolume) { try manager.validate(invalid) }
        invalid = spec
        invalid.parent = DirectoryID(99)
        #expect(throws: MacError.directoryNotFound) { try manager.validate(invalid) }
        invalid = spec
        invalid.name = PascalString(bytes: Array("Missing".utf8))
        #expect(throws: MacError.fileNotFound) { try manager.validate(invalid) }
        invalid.name = PascalString(bytes: Array("::secret".utf8))
        #expect(throws: MacError.fileNotFound) { try manager.validate(invalid) }
        var references: [Int16] = []
        for _ in 2..<FileSystem.maximumOpenForks { references.append(try manager.open(spec, permission: 1, resource: false)) }
        #expect(throws: MacError.tooManyFilesOpen) { try manager.open(spec, permission: 1, resource: false) }
        try manager.close(references[0])
        #expect(try manager.open(spec, permission: 1, resource: false) == references[0])
    }

    @Test func runtimeWritesReferenceCountAndPartialEOFInGuestByteOrder() {
        var runtime = ToolboxRuntime(files: [file])
        var memory: [UInt32: UInt8] = [:]
        func put(_ address: UInt32, _ bytes: [UInt8]) {
            for (index, byte) in bytes.enumerated() { memory[address + UInt32(index)] = byte }
        }
        func get(_ address: UInt32, _ count: Int) -> [UInt8]? {
            let bytes = (0..<count).compactMap { memory[address + UInt32($0)] }
            return bytes.count == count ? bytes : nil
        }
        func call(_ name: String, _ arguments: [UInt32]) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector), frame: &frame,
                readGuest: get, writeGuest: { address, bytes in put(address, bytes); return true }))
            return frame.returnGPR
        }
        put(0x100, GuestFileManager.bytes(spec))
        #expect(call("FSpOpenDF", [0x100, 1, 0x200]) == 0)
        #expect(get(0x200, 2) == [0, 2])
        put(0x204, [0, 0, 0, 6])
        #expect(Int32(bitPattern: call("FSRead", [2, 0x204, 0x300])) == -39)
        #expect(get(0x204, 4) == [0, 0, 0, 4])
        #expect(get(0x300, 4) == [1, 2, 3, 4])
        #expect(call("GetFPos", [2, 0x208]) == 0)
        #expect(get(0x208, 4) == [0, 0, 0, 4])
        #expect(call("FSClose", [2]) == 0)
        #expect(Int32(bitPattern: call("FSClose", [2])) == -51)
    }

    @Test func catalogInformationAndWriteProtectedCreates() {
        var runtime = ToolboxRuntime(files: [file])
        var memory: [UInt32: UInt8] = [:]
        func put(_ address: UInt32, _ bytes: [UInt8]) {
            for (index, byte) in bytes.enumerated() { memory[address + UInt32(index)] = byte }
        }
        func get(_ address: UInt32, _ count: Int) -> [UInt8]? {
            let bytes = (0..<count).compactMap { memory[address + UInt32($0)] ?? 0 }
            return bytes.count == count ? bytes : nil
        }
        func call(_ name: String, _ arguments: [UInt32]) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector), frame: &frame,
                readGuest: get, writeGuest: { address, bytes in put(address, bytes); return true }))
            return frame.returnGPR
        }
        // The first item of the volume's root folder, by position: ioFDirIndex 1, ioNamePtr to hold its name.
        put(0x400, [UInt8](repeating: 0, count: CatalogInfoParam.byteCount))
        put(0x400 + 18, [0, 0, 0x05, 0x00])
        put(0x400 + 28, [0, 1])
        #expect(call("PBGetCatInfoSync", [0x400]) == 0)
        #expect(get(0x500, 1) == [UInt8(file.name.bytes.count)])
        #expect(get(0x400 + 16, 2) == [0, 0])
        // A name that isn't there is fnfErr, in ioResult too.
        put(0x400 + 28, [0, 0])
        put(0x400 + 48, [0, 0, 0, 0])   // the call left the file's own ID in ioDirID
        put(0x600, [4, 0x6e, 0x6f, 0x70, 0x65])
        put(0x400 + 18, [0, 0, 0x06, 0x00])
        #expect(Int32(bitPattern: call("PBGetCatInfoSync", [0x400])) == -43)
        // The volume is read-only: creates are refused as on a write-protected disk.
        #expect(Int32(bitPattern: call("PBDirCreateSync", [0x400])) == -44)
        #expect(get(0x400 + 16, 2) == [0xff, 0xd4])
    }

    // MARK: The scratch volume

    private func pascal(_ text: String) -> PascalString { PascalString(bytes: Array(text.utf8)) }

    @Test func theScratchVolumeKeepsTheGuestInTheSandbox() throws {
        let manager = GuestFileManager(files: [file])
        let root = manager.rootID.rawValue
        // Volume 0 is the catalog; folders 0 and 2 of the scratch volume are the sandbox's root.
        #expect(try manager.route(volume: 0, directory: 0).volume == -100)
        #expect(try manager.route(volume: -101, directory: 0).directory == root)
        #expect(try manager.route(volume: -101, directory: 2).directory == root)
        // Another volume's number is no way to the host's file system, which Graphite's POSIX volume is.
        #expect(throws: MacError.noSuchVolume) { try manager.route(volume: -5, directory: 2) }
        #expect(throws: MacError.noSuchVolume) { try manager.route(volume: 1, directory: 0) }
        // A folder outside the sandbox, its parent's included, is no folder of it.
        let outside = try #require(manager.files.directoryID(ofFolder: String(manager.sandbox.root[..<manager.sandbox.root.lastIndex(of: "/")!])))
        #expect(throws: MacError.directoryNotFound) { try manager.route(volume: -101, directory: outside.rawValue) }
        #expect(throws: MacError.directoryNotFound) { try manager.route(volume: -101, directory: 1) }
        // A name is one item: no path, from the volume's root or up a folder, and no "." or "..".
        for bad in ["..", ".", "::x", "Scratch:x", ":x:y", "a:b"] {
            #expect(throws: MacError.fileNotFound, "\(bad)") { try manager.route(volume: -101, directory: 2, name: pascal(bad)) }
        }
        #expect(try manager.route(volume: -101, directory: 2, name: pascal("Plain name")).directory == root)
        // Folders of the System Folder are there, and only types that have one.
        let preferences = try #require(manager.folder(type: 0x7072_6566))
        #expect(preferences.volume == -101 && preferences.directory > 2)
        #expect(manager.folder(type: 0x7a7a_7a7a) == nil)
    }

    @Test func guestsMakeFilesAndFoldersOnlyOnTheScratchVolume() throws {
        let manager = GuestFileManager(files: [file])
        let preferences = try #require(manager.folder(type: 0x7072_6566)).directory
        // The catalog is a write-protected disk.
        #expect(throws: MacError.writeProtected) { try manager.change(.createDirectory, volume: 0, directory: 0, name: pascal("X")) }
        #expect(throws: MacError.writeProtected) { try manager.change(.createFile, volume: -100, directory: 2, name: pascal("X")) }
        // A folder made in Preferences gives its ID, and Graphite's File Manager gives what Mac OS 9.2.2 did.
        let made = try #require(try manager.change(.createDirectory, volume: -101, directory: preferences, name: pascal("BBEdit")))
        #expect(made > 2)
        #expect(throws: MacError.duplicateFileName) { try manager.change(.createDirectory, volume: -101, directory: preferences, name: pascal("bbedit")) }
        try manager.change(.createFile, volume: -101, directory: made, name: pascal("Prefs"))
        #expect(throws: MacError.fileBusy) { try manager.change(.delete, volume: -101, directory: preferences, name: pascal("BBEdit")) }
        try manager.change(.delete, volume: -101, directory: made, name: pascal("Prefs"))
        try manager.change(.delete, volume: -101, directory: preferences, name: pascal("BBEdit"))
        #expect(throws: MacError.fileNotFound) { try manager.change(.delete, volume: -101, directory: preferences, name: pascal("BBEdit")) }
        // Nothing reaches outside: a path is a path and not a name to make.
        #expect(throws: MacError.fileNotFound) { try manager.change(.createFile, volume: -101, directory: 2, name: pascal("..")) }
        #expect(throws: MacError.noSuchVolume) { try manager.change(.createFile, volume: -101, directory: 2, name: pascal("a:b")) }
    }

    @Test func runtimeCreatesInTheScratchVolumeAndReadsItBack() {
        var runtime = ToolboxRuntime(files: [file])
        var memory: [UInt32: UInt8] = [:]
        func put(_ address: UInt32, _ bytes: [UInt8]) {
            for (index, byte) in bytes.enumerated() { memory[address + UInt32(index)] = byte }
        }
        func get(_ address: UInt32, _ count: Int) -> [UInt8]? {
            (0..<count).map { memory[address + UInt32($0)] ?? 0 }
        }
        func call(_ name: String, _ arguments: [UInt32]) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector), frame: &frame,
                readGuest: get, writeGuest: { address, bytes in put(address, bytes); return true }))
            return frame.returnGPR
        }
        func word(_ address: UInt32) -> UInt32 { get(address, 4)!.reduce(0) { $0 << 8 | UInt32($1) } }
        // FindFolder gives the Preferences folder's volume and ID.
        #expect(call("FindFolder", [0xffff, 0x7072_6566, 1, 0x100, 0x104]) == 0)
        #expect(get(0x100, 2) == [0xff, 0x9b])
        let preferences = word(0x104)
        // PBDirCreateSync(ioNamePtr 18, ioVRefNum 22, ioDirID 48): a folder, whose ID the call gives.
        put(0x600, [6] + Array("Folder".utf8))
        put(0x400, [UInt8](repeating: 0, count: 80))
        put(0x400 + 18, [0, 0, 0x06, 0x00])
        put(0x400 + 22, [0xff, 0x9b])
        put(0x400 + 48, [UInt8(preferences >> 24), UInt8(truncatingIfNeeded: preferences >> 16),
                         UInt8(truncatingIfNeeded: preferences >> 8), UInt8(truncatingIfNeeded: preferences)])
        #expect(call("PBDirCreateSync", [0x400]) == 0)
        #expect(get(0x400 + 16, 2) == [0, 0])
        let folder = word(0x400 + 48)
        #expect(folder != preferences && folder > 2)
        // Again: dupFNErr, in ioResult too.
        put(0x400 + 48, Array(get(0x104, 4)!))
        #expect(Int32(bitPattern: call("PBDirCreateSync", [0x400])) == -48)
        #expect(get(0x400 + 16, 2) == [0xff, 0xd0])
        // PBGetCatInfoSync finds it by name, as a folder whose parent is Preferences.
        put(0x700, [UInt8](repeating: 0, count: CatalogInfoParam.byteCount))
        put(0x700 + 18, [0, 0, 0x06, 0x00])
        put(0x700 + 22, [0xff, 0x9b])
        put(0x700 + 48, Array(get(0x104, 4)!))
        #expect(call("PBGetCatInfoSync", [0x700]) == 0)
        #expect(word(0x700 + 48) == folder && word(0x700 + 100) == preferences)
        // PBHDeleteSync removes it; the catalog volume (0) is write-protected.
        put(0x700 + 48, Array(get(0x104, 4)!))   // the call left the folder's own ID in ioDirID
        #expect(call("PBHDeleteSync", [0x700]) == 0)
        #expect(Int32(bitPattern: call("PBGetCatInfoSync", [0x700])) == -43)
        put(0x400 + 22, [0, 0])
        #expect(Int32(bitPattern: call("PBDirCreateSync", [0x400])) == -44)
        // A volume that is no guest's is nsvErr, and ".." is no name.
        put(0x700 + 22, [0x00, 0x05])
        #expect(Int32(bitPattern: call("PBGetCatInfoSync", [0x700])) == -35)
        put(0x700 + 22, [0xff, 0x9b])
        put(0x600, [2, 0x2e, 0x2e])
        #expect(Int32(bitPattern: call("PBGetCatInfoSync", [0x700])) == -43)
    }

    @Test func runtimeCreatesAndOpensAResourceFileInPreferences() {
        var runtime = ToolboxRuntime(files: [file])
        var memory: [UInt32: UInt8] = [:]
        func put(_ address: UInt32, _ bytes: [UInt8]) {
            for (index, byte) in bytes.enumerated() { memory[address + UInt32(index)] = byte }
        }
        func get(_ address: UInt32, _ count: Int) -> [UInt8]? {
            (0..<count).map { memory[address + UInt32($0)] ?? 0 }
        }
        func call(_ name: String, _ arguments: [UInt32]) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector), frame: &frame,
                readGuest: get, writeGuest: { address, bytes in put(address, bytes); return true }))
            return frame.returnGPR
        }
        #expect(call("FindFolder", [0xffff, 0x7072_6566, 1, 0x100, 0x104]) == 0)
        let preferences = get(0x104, 4)!.reduce(0) { $0 << 8 | UInt32($1) }
        put(0x200, GuestFileManager.bytes(FileSpec(volume: -101, parent: DirectoryID(preferences), name: pascal("BBEdit Prefs"))))
        // Not there: -1 and fnfErr.
        #expect(call("FSpOpenResFile", [0x200, 3]) == 0xFFFF)
        #expect(Int32(bitPattern: call("ResError", [])) == -43)
        // FSpCreateResFile makes it, with an empty resource fork, and it opens.
        _ = call("FSpCreateResFile", [0x200, 0x4242_4564, 0x5445_5854, 0])
        #expect(call("ResError", []) == 0)
        let reference = call("FSpOpenResFile", [0x200, 3])
        #expect(reference != 0xFFFF && reference != 0)
        #expect(call("ResError", []) == 0)
        #expect(call("CurResFile", []) == reference)
        // Making it again is dupFNErr; the catalog volume is write-protected.
        _ = call("FSpCreateResFile", [0x200, 0x4242_4564, 0x5445_5854, 0])
        #expect(Int32(bitPattern: call("ResError", [])) == -48)
        put(0x300, GuestFileManager.bytes(FileSpec(volume: -100, parent: .root, name: pascal("New"))))
        _ = call("FSpCreateResFile", [0x300, 0x4242_4564, 0x5445_5854, 0])
        #expect(Int32(bitPattern: call("ResError", [])) == -44)
    }

    @Test func runtimeDescribesTheMountedVolumes() {
        var runtime = ToolboxRuntime(files: [file])
        var memory: [UInt32: UInt8] = [:]
        func put(_ address: UInt32, _ bytes: [UInt8]) {
            for (index, byte) in bytes.enumerated() { memory[address + UInt32(index)] = byte }
        }
        func get(_ address: UInt32, _ count: Int) -> [UInt8]? {
            (0..<count).map { memory[address + UInt32($0)] ?? 0 }
        }
        func call(_ name: String, _ arguments: [UInt32]) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector), frame: &frame,
                readGuest: get, writeGuest: { address, bytes in put(address, bytes); return true }))
            return frame.returnGPR
        }
        // Volumes by index, with their names through ioNamePtr (18) and ioVolIndex (28).
        var names: [String] = []
        for index in 1 ... 2 {
            put(0x700, [UInt8](repeating: 0, count: 122))
            put(0x700 + 18, [0, 0, 0x08, 0x00])
            put(0x700 + 28, [0, UInt8(index)])
            #expect(call("PBHGetVInfoSync", [0x700]) == 0)
            #expect(get(0x700 + 64, 2) == [0x42, 0x44])
            let length = Int(get(0x800, 1)![0])
            names.append(String(decoding: get(0x801, length)!, as: UTF8.self))
        }
        #expect(Set(names) == ["Scratch", "BlueBox"])
        // No third volume: nsvErr, and only ioResult is written.
        put(0x700 + 28, [0, 3])
        #expect(Int32(bitPattern: call("PBHGetVInfoSync", [0x700])) == -35)
    }

    @Test func runtimeAnswersGetVolParms() {
        var runtime = ToolboxRuntime(files: [file])
        var memory: [UInt32: UInt8] = [:]
        func put(_ address: UInt32, _ bytes: [UInt8]) {
            for (index, byte) in bytes.enumerated() { memory[address + UInt32(index)] = byte }
        }
        func get(_ address: UInt32, _ count: Int) -> [UInt8]? {
            (0..<count).map { memory[address + UInt32($0)] ?? 0 }
        }
        func call(_ name: String, _ arguments: [UInt32]) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector), frame: &frame,
                readGuest: get, writeGuest: { address, bytes in put(address, bytes); return true }))
            return frame.returnGPR
        }
        // ioVRefNum (22), ioBuffer (32), ioReqCount (36) and ioActCount (40).
        put(0x700, [UInt8](repeating: 0, count: 44))
        put(0x700 + 32, [0, 0, 0x09, 0x00])
        put(0x700 + 36, [0, 0, 0, 64])
        #expect(call("PBHGetVolParmsSync", [0x700]) == 0)
        #expect(get(0x700 + 40, 4) == [0, 0, 0, 24])
        #expect(get(0x900, 6) == [0, 3, 0x91, 0xE4, 0x9F, 0xFC])
        // A volume that isn't there: nsvErr, and the count is left alone.
        put(0x700 + 22, [0xFB, 0x2E])
        put(0x700 + 40, [0, 0, 0, 9])
        #expect(Int32(bitPattern: call("PBHGetVolParmsSync", [0x700])) == -35)
        #expect(get(0x700 + 40, 4) == [0, 0, 0, 9])
    }

    @Test func runtimeGivesVolumesDesktopDatabasesWithNothingInThem() {
        var runtime = ToolboxRuntime(files: [file])
        var memory: [UInt32: UInt8] = [:]
        func put(_ address: UInt32, _ bytes: [UInt8]) {
            for (index, byte) in bytes.enumerated() { memory[address + UInt32(index)] = byte }
        }
        func get(_ address: UInt32, _ count: Int) -> [UInt8]? {
            (0..<count).map { memory[address + UInt32($0)] ?? 0 }
        }
        func call(_ name: String, _ arguments: [UInt32]) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector), frame: &frame,
                readGuest: get, writeGuest: { address, bytes in put(address, bytes); return true }))
            return frame.returnGPR
        }
        // PBDTGetPath of the default volume: a positive ioDTRefNum (24), the same the second time.
        put(0x700, [UInt8](repeating: 0, count: 100))
        #expect(call("PBDTGetPath", [0x700]) == 0)
        let reference = get(0x700 + 24, 2)!
        #expect(reference != [0, 0] && reference[0] < 0x80)
        put(0x700 + 24, [0, 0])
        #expect(call("PBDTGetPath", [0x700]) == 0)
        #expect(get(0x700 + 24, 2) == reference)
        // A lookup through it finds nothing; through another number, rfNumErr.
        put(0x800, [UInt8](repeating: 0, count: 100))
        put(0x800 + 24, reference)
        #expect(Int32(bitPattern: call("PBDTGetAPPLSync", [0x800])) == -5012)
        #expect(get(0x800 + 16, 2) == [0xEC, 0x6C])
        put(0x800 + 24, [0x03, 0xE7])
        #expect(Int32(bitPattern: call("PBDTGetIconSync", [0x800])) == -51)
        // A volume that isn't there: nsvErr, and ioDTRefNum is left alone.
        put(0x900, [UInt8](repeating: 0, count: 100))
        put(0x900 + 22, [0xFB, 0x2E])
        put(0x900 + 24, [0x12, 0x34])
        #expect(Int32(bitPattern: call("PBDTGetPath", [0x900])) == -35)
        #expect(get(0x900 + 24, 2) == [0x12, 0x34])
    }
}
