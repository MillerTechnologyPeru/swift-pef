import Foundation
import PEFKit

/// What a program imports, set against what BlueBox serves, without running the program.
struct ImportReport {
    enum Status: String {
        /// A call whose name the dispatcher knows.
        case served
        /// A call that would end the run.
        case unserved
        /// Data: only InterfaceLib's `qd` is real.
        case data
        /// A weak import that resolves to zero, as one that is absent.
        case absent
    }

    struct Entry: Equatable {
        let library: String
        let symbol: String
        let symbolClass: PEFSymbolClass
        let isWeak: Bool
        let libraryIsWeak: Bool

        var status: Status {
            if libraryIsWeak, !GuestImport.providesWeakLibrary(library) { return .absent }
            if isWeak, !GuestImport.providesWeakSymbol(symbol, symbolClass, library: library) { return .absent }
            switch symbolClass {
            case .data, .toc:
                return library == "InterfaceLib" && symbol == "qd" ? .served : .data
            default:
                return ServedImports.names.contains(symbol) ? .served : .unserved
            }
        }

        /// Whether BlueBox has a handler for a call in a weak library it does not offer.
        var isServedByName: Bool { ServedImports.names.contains(symbol) }
    }

    let name: String
    let entries: [Entry]

    /// A line on standard error, for code that cannot import Foundation beside Graphite.
    static func warn(_ line: String) {
        FileHandle.standardError.write(Data("bluebox: \(line)\n".utf8))
    }

    /// Every import of a PEF container, in the loader section's order.
    static func entries(bytes: UnsafeRawBufferPointer) throws -> [Entry] {
        let container = try PEFContainer(bytes: bytes)
        guard let loader = try container.loaderSection() else { return [] }
        var entries: [Entry] = []
        for libraryIndex in 0..<Int(loader.info.importedLibraryCount) {
            let library = try loader.importedLibrary(at: libraryIndex)
            guard let libraryName = loader.name(atOffset: library.nameOffset) else {
                throw PEFError.malformedLoaderSection
            }
            let start = Int(library.firstImportedSymbol)
            for index in start..<start + Int(library.importedSymbolCount) {
                let symbol = try loader.importedSymbol(at: index)
                guard let name = loader.name(atOffset: symbol.nameOffset),
                      let symbolClass = symbol.symbolClass else { throw PEFError.malformedLoaderSection }
                entries.append(Entry(library: String(decoding: libraryName, as: UTF8.self),
                                     symbol: String(decoding: name, as: UTF8.self),
                                     symbolClass: symbolClass, isWeak: symbol.isWeak,
                                     libraryIsWeak: library.isWeak))
            }
        }
        return entries
    }

    func count(_ status: Status) -> Int { entries.count { $0.status == status } }

    /// One program's imports by library, with the names BlueBox does not serve.
    var text: String {
        var lines = ["\(name): \(entries.count) imports, \(count(.served)) served, "
            + "\(count(.unserved)) unserved, \(count(.data)) data, \(count(.absent)) weak and absent"]
        var libraries: [String] = []
        for entry in entries where !libraries.contains(entry.library) { libraries.append(entry.library) }
        for library in libraries {
            let own = entries.filter { $0.library == library }
            let weak = own.first?.libraryIsWeak == true
            let unserved = own.filter { $0.status == .unserved }.map(\.symbol).sorted()
            let data = own.filter { $0.status == .data }.map(\.symbol).sorted()
            lines.append("  \(library)\(weak ? " (weak)" : ""): \(own.count) imports, "
                + "\(own.count { $0.status == .served }) served, \(unserved.count) unserved")
            if !unserved.isEmpty { lines.append("    unserved: " + unserved.joined(separator: ", ")) }
            if !data.isEmpty { lines.append("    data: " + data.joined(separator: ", ")) }
            let absent = own.filter { $0.status == .absent }
            if !absent.isEmpty {
                let known = absent.count { $0.isServedByName }
                lines.append("    weak and absent: \(absent.count) (\(known) with a handler)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// The calls no handler serves, by how many of the programs import them.
    static func summary(_ reports: [ImportReport]) -> String {
        var programs: [String: (library: String, count: Int)] = [:]
        for report in reports {
            var seen: Set<String> = []
            for entry in report.entries where entry.status == .unserved && seen.insert(entry.symbol).inserted {
                programs[entry.symbol, default: (entry.library, 0)].count += 1
            }
        }
        let ranked = programs.sorted { ($1.value.count, $0.key) < ($0.value.count, $1.key) }
        var lines = ["Unserved calls across \(reports.count) program\(reports.count == 1 ? "" : "s"): \(ranked.count)"]
        for (symbol, use) in ranked {
            lines.append("  " + String(repeating: " ", count: max(0, 4 - String(use.count).count))
                + "\(use.count)  \(use.library):\(symbol)")
        }
        return lines.joined(separator: "\n")
    }

    /// The programs at some paths: a folder gives every PEF or MacBinary file in it, at any depth.
    static func load(paths: [String]) -> (reports: [ImportReport], skipped: [String]) {
        var reports: [ImportReport] = []
        var skipped: [String] = []
        func add(_ path: String, explicit: Bool) {
            do {
                let application = try BlueBoxApplication.load(path: path)
                let entries = try application.dataFork.withUnsafeBytes { try Self.entries(bytes: $0) }
                reports.append(ImportReport(name: path, entries: entries))
            } catch {
                if explicit { skipped.append("\(path): \(error)") }
            }
        }
        for path in paths {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
                skipped.append("\(path): no such file")
                continue
            }
            guard isDirectory.boolValue else { add(path, explicit: true); continue }
            let files = (FileManager.default.enumerator(atPath: path)?.allObjects as? [String] ?? []).sorted()
            for file in files where !URL(fileURLWithPath: file).lastPathComponent.hasPrefix("._") {
                let full = URL(fileURLWithPath: path).appendingPathComponent(file).path
                var inner: ObjCBool = false
                if FileManager.default.fileExists(atPath: full, isDirectory: &inner), !inner.boolValue {
                    add(full, explicit: false)
                }
            }
        }
        return (reports, skipped)
    }
}
