import CMORA
import Graphite
import PEFKit

/// Owns a relocated image whose guest addresses are actual Linux PPC32 pointers.
/// Preparation does not enter guest code or install Toolbox behavior.
final class NativePEFImage {
    private final class Section {
        let mapping: MappedPEFSection
        let address: UInt32
        let length: Int

        init(length: Int, kind: PEFSectionKind, alignment: Int) throws {
            self.mapping = try MappedPEFSection(byteCount: length, kind: kind,
                                                executable: kind == .code, alignment: alignment)
            guard let address = UInt32(exactly: UInt(bitPattern: mapping.baseAddress)),
                  UInt64(address) + UInt64(length) <= 1 << 32 else {
                throw BlueBoxError.guestLayoutTooLarge
            }
            self.address = address
            self.length = length
        }

        func contains(_ address: UInt32, count: Int) -> Bool {
            count >= 0 && address >= self.address
                && UInt64(address) + UInt64(count) <= UInt64(self.address) + UInt64(length)
        }
    }

    private let sections: [Section]
    private let vectors: Section
    private let importCode: Section
    let entries: PEFEntryPoints
    let imports: [GuestImport]
    /// The transition vectors of the functions of RAVE's engine, for a program that imports RAVE: 0 without.
    let raveVectors: UInt32
    /// The InterfaceLib imports at the addresses the application uses, for the Code Fragment Manager.
    let interfaceLibExports: [FragmentSymbol<UInt32>]
    /// The application fragment's own exports, at their actual addresses.
    let fragmentSymbols: GuestFragmentSymbols

    /// Data/TOC imports must be supplied by their owner. Required unsupported imports fail
    /// through PEFKit; missing weak imports resolve to zero. Raw code/glue imports use
    /// executable stubs, while TVector imports use read-only transition records.
    init(bytes: UnsafeRawBufferPointer,
         resolveData: (GuestImport) -> UInt32? = { _ in nil }) throws {
        guard UInt.bitWidth == 32, mora_import_thunk_address() != 0 else {
            throw BlueBoxError.nativeExecutionUnavailable
        }
        let container = try PEFContainer(bytes: bytes)
        guard let loader = try container.loaderSection() else {
            throw BlueBoxError.missingEntry("loader")
        }
        var sections: [Section] = []
        for index in 0..<Int(container.header.instSectionCount) {
            let section = try container.section(at: index)
            guard section.kind != .executableData else {
                throw BlueBoxError.unsupportedNativeSection(section.kind)
            }
            guard let length = Int(exactly: section.totalLength),
                  let alignment = Int(exactly: UInt64(1) << section.alignment) else {
                throw BlueBoxError.guestLayoutTooLarge
            }
            sections.append(try Section(length: length, kind: section.kind, alignment: alignment))
        }
        let count = UInt64(loader.info.totalImportedSymbolCount)
        guard let vectorLength = Int(exactly: count == 0 ? 0 : (count + UInt64(GuestRAVE.methods.count)) * 8),
              let codeLength = Int(exactly: count * UInt64(MORA_IMPORT_STUB_SIZE)) else {
            throw BlueBoxError.guestLayoutTooLarge
        }
        let vectors = try Section(length: vectorLength, kind: .constant, alignment: 8)
        let importCode = try Section(length: codeLength, kind: .code, alignment: 16)
        var addresses = [UInt32](repeating: 0, count: Int(count))
        var imports: [GuestImport] = []
        var libraryNames: [UInt32: String] = [:]
        var interfaceLibExports: [FragmentSymbol<UInt32>] = []
        func export(_ imported: GuestImport, at address: UInt32?, name: [UInt8]) {
            guard imported.library == "InterfaceLib", let address,
                  let kind = FragmentSymbol<UInt32>.Kind(rawValue: imported.symbolClass.rawValue) else { return }
            interfaceLibExports.append(FragmentSymbol(name: PascalString(bytes: name), address: address, kind: kind))
        }
        try addresses.withUnsafeMutableBufferPointer { addresses in
            try loader.resolveImports(into: addresses, resolveLibrary: { (library, name) throws(PEFError) in
                // A weak library or symbol resolves to zero, as one that isn't there: programs test for
                // that before calling it. The interpreted runner does the same.
                let libraryName = String(decoding: name, as: UTF8.self)
                if library.isWeak, !GuestImport.providesWeakLibrary(libraryName) { return nil }
                libraryNames[library.nameOffset] = libraryName
                return library.nameOffset
            }, resolveSymbol: { (library, symbol, name) throws(PEFError) in
                if symbol.isWeak, !GuestImport.providesWeakSymbol(String(decoding: name, as: UTF8.self),
                                                                       symbol.symbolClass,
                                                                       library: libraryNames[library] ?? "?") {
                    return nil
                }
                guard let symbolClass = symbol.symbolClass else { throw .malformedLoaderSection }
                let imported = GuestImport(library: libraryNames[library] ?? "?",
                                           symbol: String(decoding: name, as: UTF8.self),
                                           symbolClass: symbolClass)
                switch symbolClass {
                case .tVector:
                    let index = UInt32(imports.count)
                    let offset = Int(index) * 8
                    vectors.mapping.baseAddress.storeBytes(of: UInt32(mora_import_thunk_address()).bigEndian,
                                                           toByteOffset: offset, as: UInt32.self)
                    vectors.mapping.baseAddress.storeBytes(of: index.bigEndian,
                                                           toByteOffset: offset + 4, as: UInt32.self)
                    imports.append(imported)
                    export(imported, at: vectors.address + UInt32(offset), name: Array(name))
                    return vectors.address + UInt32(offset)
                case .data, .toc:
                    let address = resolveData(imported)
                    export(imported, at: address, name: Array(name))
                    return address
                case .code, .glue:
                    let index = UInt32(imports.count)
                    let offset = Int(index) * Int(MORA_IMPORT_STUB_SIZE)
                    guard mora_write_import_stub(importCode.mapping.baseAddress + offset,
                        Int(MORA_IMPORT_STUB_SIZE), UInt32(mora_import_thunk_address()), index) == MORA_STATUS_SUCCESS else {
                        throw .invalidSectionLayout
                    }
                    imports.append(imported)
                    export(imported, at: importCode.address + UInt32(offset), name: Array(name))
                    return importCode.address + UInt32(offset)
                }
            })
        }
        // The functions of RAVE's engine, which a program calls through a record.
        let engineImports = GuestRAVE.engineImports(after: imports)
        raveVectors = engineImports.isEmpty ? 0 : vectors.address + UInt32(imports.count * 8)
        for engineImport in engineImports {
            vectors.mapping.baseAddress.storeBytes(of: UInt32(mora_import_thunk_address()).bigEndian,
                                                   toByteOffset: imports.count * 8, as: UInt32.self)
            vectors.mapping.baseAddress.storeBytes(of: UInt32(imports.count).bigEndian,
                                                   toByteOffset: imports.count * 8 + 4, as: UInt32.self)
            imports.append(engineImport)
        }
        let allocations = sections.map { section in
            PEFSectionAllocation(guestAddress: section.address,
                                 bytes: UnsafeMutableRawBufferPointer(start: section.mapping.baseAddress,
                                                                      count: section.length))
        }
        var scratch = [UInt32](repeating: 0, count: sections.count)
        let fragmentSymbols = try allocations.withUnsafeBufferPointer { allocations in
            try addresses.withUnsafeBufferPointer { addresses in
                try GuestFragmentSymbols(loader: loader, sections: allocations, imports: addresses)
            }
        }
        let entries = try allocations.withUnsafeBufferPointer { allocations in
            try addresses.withUnsafeBufferPointer { addresses in
                try scratch.withUnsafeMutableBufferPointer { scratch in
                    try container.prepare(sections: allocations, importedAddresses: addresses,
                                          relocationScratch: scratch)
                }
            }
        }
        self.sections = sections
        self.vectors = vectors
        self.importCode = importCode
        self.entries = entries
        self.imports = imports
        self.interfaceLibExports = interfaceLibExports
        self.fragmentSymbols = fragmentSymbols
        // Validate every declared entry before making any section executable.
        for address in [entries.main, entries.initialize, entries.terminate].compactMap({ $0 }) {
            _ = try transitionVector(at: address)
        }
        for section in sections {
            switch section.mapping.kind {
            case .code: try section.mapping.sealExecutable()
            case .constant: try section.mapping.sealReadOnly()
            default: break
            }
        }
        try vectors.mapping.sealReadOnly()
        try importCode.mapping.sealExecutable()
    }

    func transitionVector(for entry: BlueBoxEntry) throws -> MORATVector {
        let address: UInt32?
        switch entry {
        case .main: address = entries.main
        case .initialize: address = entries.initialize
        case .terminate: address = entries.terminate
        }
        guard let address else { throw BlueBoxError.missingEntry(entry.rawValue) }
        return try transitionVector(at: address)
    }

    /// Additional regions (such as owner-supplied data imports) remain borrowed from their owner.
    func memoryAccess(additionalRegions: [NativeMemoryRegion] = []) throws -> NativeGuestMemory {
        let mapped = (sections + [vectors, importCode]).filter { $0.length > 0 }.map { section in
            NativeMemoryRegion(address: section.address,
                               bytes: UnsafeMutableRawBufferPointer(start: section.mapping.baseAddress,
                                                                    count: section.length),
                               writable: section.mapping.kind != .code && section.mapping.kind != .constant,
                               executable: section.mapping.kind == .code)
        }
        return try NativeGuestMemory(regions: mapped + additionalRegions, retaining: self)
    }

    private func transitionVector(at address: UInt32) throws -> MORATVector {
        guard address & 3 == 0,
              let section = sections.first(where: { $0.contains(address, count: 8) }) else {
            throw BlueBoxError.invalidEntryVector(address)
        }
        let pointer = section.mapping.baseAddress + Int(address - section.address)
        let code = UInt32(bigEndian: pointer.loadUnaligned(as: UInt32.self))
        let toc = UInt32(bigEndian: pointer.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        guard code & 3 == 0,
              sections.contains(where: { $0.mapping.kind == .code && $0.contains(code, count: 4) }) else {
            throw BlueBoxError.invalidEntryVector(address)
        }
        return MORATVector(codeAddress: code, tocAddress: toc)
    }
}
