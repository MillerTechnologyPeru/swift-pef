import CMORA
import Foundation
import PEFKit
import Testing
@testable import BlueBox

private func word(_ value: UInt32) -> [UInt8] {
    [UInt8(value >> 24), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]
}

/// A container whose loader imports one symbol, `foo`, from one library, `Lib`.
private func oneImportFixture(rawClass: UInt8 = 2, libraryOptions: UInt8 = 0) -> [UInt8] {
    var loader = [UInt32.max, 0, .max, 0, .max, 0, 1, 1, 0, 84, 84, 92, 0, 0].flatMap(word)
    loader += [UInt32(0), 0, 0, 1, 0].flatMap(word) + [libraryOptions, 0, 0, 0]
    loader += word(UInt32(rawClass) << 24 | 4)
    loader += Array("Lib\0foo\0".utf8) + word(0)
    var bytes = [UInt32(0x4a6f7921), 0x70656666, 0x70777063, 1, 0, 0, 0, 0].flatMap(word)
    bytes += [0, 1, 0, 0] + word(0)
    bytes += [UInt32.max, 0, UInt32(loader.count), UInt32(loader.count), UInt32(loader.count), 68].flatMap(word)
    bytes += [4, 1, 2, 0]
    return bytes + loader
}

@Suite struct ImportReportTests {
    private func entry(_ library: String, _ symbol: String, _ symbolClass: PEFSymbolClass = .tVector,
                       weak: Bool = false, weakLibrary: Bool = false) -> ImportReport.Entry {
        .init(library: library, symbol: symbol, symbolClass: symbolClass, isWeak: weak, libraryIsWeak: weakLibrary)
    }

    @Test func aContainersImportsAreRead() throws {
        let entries = try oneImportFixture().withUnsafeBytes { try ImportReport.entries(bytes: $0) }
        #expect(entries == [entry("Lib", "foo")])
        #expect(entries[0].status == .unserved)
        let weak = try oneImportFixture(rawClass: 0x82, libraryOptions: 0x40)
            .withUnsafeBytes { try ImportReport.entries(bytes: $0) }
        #expect(weak == [entry("Lib", "foo", weak: true, weakLibrary: true)])
    }

    @Test func importsAreJudgedByWhatTheDispatcherServes() {
        #expect(entry("InterfaceLib", "NewHandle").status == .served)
        #expect(entry("InterfaceLib", "NoSuchToolboxCall").status == .unserved)
        #expect(entry("InterfaceLib", "qd", .data).status == .served)
        #expect(entry("InterfaceLib", "SomeGlobal", .data).status == .data)
        #expect(entry("InterfaceLib", "NewHandle", weak: true).status == .served)
        #expect(entry("InterfaceLib", "NoSuchToolboxCall", weak: true).status == .unserved)
        #expect(entry("DragLib", "NoSuchDragCall", weak: true).status == .absent)
        #expect(entry("InterfaceLib", "NewHandle", .data, weak: true).status == .absent)
        #expect(entry("URLAccessLib", "URLDownload", weakLibrary: true).status == .absent)
        #expect(entry("ThreadsLib", "NoSuchThreadCall", weakLibrary: true).status == .unserved)
    }

    @Test func theSummaryRanksCallsByTheProgramsThatNeedThem() {
        let first = ImportReport(name: "One", entries: [
            entry("InterfaceLib", "NewHandle"), entry("InterfaceLib", "ZZMissing"),
            entry("InterfaceLib", "AAMissing"), entry("InterfaceLib", "AAMissing"),
        ])
        let second = ImportReport(name: "Two", entries: [entry("OtherLib", "ZZMissing")])
        #expect(first.text.contains("One: 4 imports, 1 served, 3 unserved"))
        #expect(first.text.contains("    unserved: AAMissing, AAMissing, ZZMissing"))
        #expect(ImportReport.summary([first, second]) == """
            Unserved calls across 2 programs: 2
                 2  InterfaceLib:ZZMissing
                 1  InterfaceLib:AAMissing
            """)
    }
}

@Suite struct KeepGoingTests {
    private let missing = GuestImport(library: "InterfaceLib", symbol: "NoSuchToolboxCall", symbolClass: .tVector)

    @Test func anUnservedCallEndsTheRunUnlessItKeepsGoing() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        frame.returnGPR = 7
        #expect(!runtime.dispatch(missing, frame: &frame))
        runtime.keepsGoing = true
        #expect(runtime.dispatch(missing, frame: &frame))
        #expect(frame.returnGPR == 0)
        #expect(runtime.dispatch(missing, frame: &frame))
        #expect(runtime.unservedCalls == ["InterfaceLib:NoSuchToolboxCall"])
    }

    @Test func theProgramsExitStillEndsTheRun() {
        var runtime = ToolboxRuntime()
        runtime.keepsGoing = true
        var frame = MORAInvocationFrame()
        let exit = GuestImport(library: "InterfaceLib", symbol: "ExitToShell", symbolClass: .tVector)
        #expect(!runtime.dispatch(exit, frame: &frame))
        #expect(runtime.hasExited)
        #expect(!runtime.dispatch(missing, frame: &frame))
        #expect(runtime.unservedCalls.isEmpty)
    }

    @Test func theHeapMovesOnlyToAUsableAddress() {
        #expect(GuestHeap.address(from: nil) == 0x4000_0000)
        #expect(GuestHeap.address(from: "0x50000000") == 0x5000_0000)
        #expect(GuestHeap.address(from: "50000000") == 0x5000_0000)
        #expect(GuestHeap.address(from: "0x50000100") == 0x4000_0000)
        #expect(GuestHeap.address(from: "0x10000000") == 0x4000_0000)
        #expect(GuestHeap.address(from: "0x7f000000") == 0x4000_0000)
        #expect(GuestHeap.address(from: "heap") == 0x4000_0000)
    }

    @Test func aWeakImportOfAServedCallIsOffered() {
        #expect(GuestImport.providesWeakSymbol("NewHandle", .tVector, library: "InterfaceLib"))
        #expect(GuestImport.providesWeakSymbol("AEObjectInit", .tVector, library: "ObjectSupportLib"))
        #expect(!GuestImport.providesWeakSymbol("NewHandle", .data, library: "InterfaceLib"))
        #expect(GuestImport.providesWeakSymbol("qd", .data, library: "InterfaceLib"))
        #expect(!GuestImport.providesWeakSymbol("NoSuchCall", .tVector, library: "NavigationLib"))
    }

    /// Mac OS 9.2.2 has every call of these two, so a weak import of one BlueBox lacks is still a call
    /// that stops the run by name, and the report counts it as missing.
    @Test func aWeakImportFromALibraryMacOSHasWholeIsNeverAbsent() {
        #expect(GuestImport.providesWeakSymbol("NoSuchToolboxCall", .tVector, library: "InterfaceLib"))
        #expect(GuestImport.providesWeakSymbol("NoSuchMathCall", .tVector, library: "MathLib"))
        #expect(!GuestImport.providesWeakSymbol("NoSuchToolboxCall", .tVector, library: "DragLib"))
        func status(_ library: String, libraryIsWeak: Bool) -> ImportReport.Status {
            ImportReport.Entry(library: library, symbol: "NoSuchToolboxCall", symbolClass: .tVector,
                               isWeak: true, libraryIsWeak: libraryIsWeak).status
        }
        #expect(status("InterfaceLib", libraryIsWeak: true) == .unserved)
        #expect(status("InterfaceLib", libraryIsWeak: false) == .unserved)
        #expect(status("DragLib", libraryIsWeak: true) == .absent)
        #expect(status("NavigationLib", libraryIsWeak: true) == .absent)
    }
}

/// `ServedImports.names` is written from the dispatcher's own source, so the report cannot drift from it.
@Suite struct ServedImportsTests {
    /// Every name in a string literal of the dispatcher's source: a call it matches is always one of them.
    static func namesInSource() throws -> [String] {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/BlueBox")
        // The command line, the host's window and sound, an input script's words and this list itself name no
        // Toolbox calls; the functions of RAVE's draw context are called through it, not imported.
        let skipped: Set<String> = ["ServedImports.swift", "GuestRAVEContext.swift", "ImportReport.swift", "BlueBoxCommand.swift",
                                    "GuestInputScript.swift",
                                    "BlueBoxRunner.swift", "GuestScreenWindow.swift", "GuestGestalt.swift"]
        let literal = try NSRegularExpression(pattern: "\"([A-Za-z_][A-Za-z0-9_]{2,})\"")
        var names: Set<String> = []
        for file in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        where file.hasSuffix(".swift") && !skipped.contains(file) {
            let source = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            for line in source.split(separator: "\n") {
                let line = String(line)
                for match in literal.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                    guard let found = Range(match.range(at: 1), in: line) else { continue }
                    let name = String(line[found])
                    // Not a call: an environment variable, a resource type or a host library's function.
                    if name.allSatisfy({ $0.isUppercase || $0.isNumber || $0 == "_" }) || name.hasPrefix("SDL_") {
                        continue
                    }
                    // A lower-case word is a call only where a `case` matches it, as MathLib's are.
                    if name.allSatisfy({ $0.isLowercase || $0.isNumber }), !line.contains("case \"") { continue }
                    names.insert(name)
                }
            }
        }
        return names.sorted()
    }

    @Test func theListMatchesTheDispatchersSource() throws {
        let names = try Self.namesInSource()
        if ProcessInfo.processInfo.environment["BLUEBOX_WRITE_SERVED_IMPORTS"] != nil {
            var text = """
                /// The names the dispatcher's source matches. Written by `ServedImportsTests`: run the tests with
                /// `BLUEBOX_WRITE_SERVED_IMPORTS=1` after adding a call.
                enum ServedImports {
                    /// With the names the dispatcher puts together from parts.
                    static let names: Set<String> = literals.union(GuestDrawing.symbols).union(GuestProbeCalls.symbols)

                    static let literals: Set<String> = [

                """
            for name in names { text += "        \"\(name)\",\n" }
            text += "    ]\n}\n"
            let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Sources/BlueBox/ServedImports.swift")
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        let listed = ServedImports.literals
        #expect(names.filter { !listed.contains($0) } == [], "run with BLUEBOX_WRITE_SERVED_IMPORTS=1")
        #expect(listed.filter { !names.contains($0) }.sorted() == [], "run with BLUEBOX_WRITE_SERVED_IMPORTS=1")
    }
}
