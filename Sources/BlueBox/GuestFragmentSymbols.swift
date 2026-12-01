import Graphite
import PEFKit

/// PEFKit's resolved exports for the prepared application fragment, which
/// ToolboxRuntime registers with Graphite's Code Fragment Manager. Lookup,
/// connection and result-code rules are Graphite's.
struct GuestFragmentSymbols {
    struct Symbol {
        let name: [UInt8]
        let address: UInt32
        let kind: FragmentSymbol<UInt32>.Kind
    }
    let symbols: [Symbol]

    /// The library name the application's connection is registered under.
    var name: PascalString

    static let defaultName = PascalString(bytes: Array("BlueBox Application".utf8))

    init(symbols: [Symbol], name: PascalString = Self.defaultName) {
        self.symbols = symbols
        self.name = name
    }

    var exports: [FragmentSymbol<UInt32>] {
        symbols.map { FragmentSymbol(name: PascalString(bytes: $0.name), address: $0.address, kind: $0.kind) }
    }

    init(loader: borrowing PEFLoaderSection, sections: UnsafeBufferPointer<PEFSectionAllocation>,
         imports: UnsafeBufferPointer<UInt32>, name: PascalString = Self.defaultName) throws(PEFError) {
        let addresses = sections.map(\.guestAddress)
        var symbols: [Symbol] = []
        for index in 0..<Int(loader.info.exportedSymbolCount) {
            let symbol = try loader.exportedSymbol(at: index)
            guard let name = loader.name(of: symbol), let symbolClass = symbol.symbolClass else {
                throw .malformedLoaderSection
            }
            if symbol.sectionIndex >= 0 {
                let index = Int(symbol.sectionIndex)
                guard index < sections.count, UInt64(symbol.symbolOffset) <= UInt64(sections[index].bytes.count),
                      UInt64(sections[index].guestAddress) + UInt64(symbol.symbolOffset) <= UInt32.max else {
                    throw .malformedLoaderSection
                }
            }
            let address = try addresses.withUnsafeBufferPointer { (addresses) throws(PEFError) in
                try loader.address(of: symbol, sectionAddresses: addresses, importedAddresses: imports)
            }
            guard let kind = FragmentSymbol<UInt32>.Kind(rawValue: symbolClass.rawValue) else {
                throw .malformedLoaderSection
            }
            symbols.append(Symbol(name: Array(name), address: address, kind: kind))
        }
        self.symbols = symbols
        self.name = name
    }
}
