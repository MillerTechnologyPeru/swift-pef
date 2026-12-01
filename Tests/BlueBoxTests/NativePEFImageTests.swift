import CMORA
import PEFKit
import Testing
@testable import BlueBox

private func nativeWord(_ value: UInt32) -> [UInt8] {
    [UInt8(value >> 24), UInt8(truncatingIfNeeded: value >> 16),
     UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
}

/// Code calls a TVector in r2; data contains the relocated main TVector.
private func nativeImageFixture(symbolClass: UInt8 = 2, invalidCode: Bool = false) -> [UInt8] {
    let loadTarget: [UInt32] = symbolClass == 0 || symbolClass == 4
        ? [0x7c4c1378] : [0x81820000, 0x80420004]
    let code: [UInt32] = [0x7c0802a6, 0x90010008, 0x9421ffc0, 0x90410014]
        + loadTarget + [0x7d8903a6, 0x4e800421,
                          0x80410014, 0x38210040, 0x80010008, 0x7c0803a6, 0x4e800020]
    var loader = [UInt32(1), 0, .max, 0, .max, 0, 1, 1, 1, 96, 100, 108, 0, 0].flatMap(nativeWord)
    loader += [UInt32(0), 0, 0, 1, 0, 0].flatMap(nativeWord) // imported library
    loader += nativeWord(UInt32(symbolClass) << 24 | 4)
    loader += [0, 1, 0, 0] + nativeWord(2) + nativeWord(0) // relocation section 1
    loader += [0x40, 0, 0x60, 0] // code-section adjustment, then import #0
    loader += Array("Lib\0foo\0".utf8) + nativeWord(0)
    let codeOffset = 124
    let dataOffset = codeOffset + code.count * 4
    let loaderOffset = dataOffset + 8
    var bytes = [UInt32(0x4a6f7921), 0x70656666, 0x70777063, 1, 0, 0, 0, 0].flatMap(nativeWord)
    bytes += [0, 3, 0, 2] + nativeWord(0)
    for (length, offset, kind): (Int, Int, UInt8) in [
        (code.count * 4, codeOffset, 0), (8, dataOffset, 1), (loader.count, loaderOffset, 4)
    ] {
        bytes += [UInt32.max, 0, UInt32(length), UInt32(length), UInt32(length), UInt32(offset)].flatMap(nativeWord)
        bytes += [kind, 1, 2, 0]
    }
    bytes += code.flatMap(nativeWord)
    bytes += nativeWord(invalidCode ? 2 : 0) + nativeWord(0)
    return bytes + loader
}

private let nativeImageDispatch: MORADispatchFunction = { symbol, frame, context in
    guard let frame, let context else { return }
    context.assumingMemoryBound(to: UInt32.self).pointee = symbol + 1
    frame.pointee.returnGPR = 42
    frame.pointee.returnFPR = 2.5
}

@Suite struct NativePEFImageTests {
    @Test(.enabled(if: mora_import_thunk_address() != 0)) func rawCodeAndGlueImportsReachDispatcher() throws {
        for symbolClass: UInt8 in [0, 4] {
            try nativeImageFixture(symbolClass: symbolClass).withUnsafeBytes { bytes in
                let report = try NativePEFRunner.run(bytes: bytes) { imported, frame, _ in
                    #expect(imported.symbolClass.rawValue == symbolClass)
                    frame.returnGPR = 91
                    return true
                }
                #expect(report.call.status == MORA_STATUS_SUCCESS)
                #expect(report.r3 == 91)
            }
        }
    }
    @Test func fixtureHasValidLoaderAndRelocationLayout() throws {
        try nativeImageFixture().withUnsafeBytes { bytes in
            let container = try PEFContainer(bytes: bytes)
            guard let loader = try container.loaderSection() else {
                Issue.record("Missing fixture loader")
                return
            }
            #expect(loader.info.mainSection == 1)
            #expect(loader.info.totalImportedSymbolCount == 1)
            #expect(try loader.relocationHeader(at: 0).sectionIndex == 1)
        }
    }

    #if !arch(powerpc)
    @Test func fixtureRelocationsReachImportInInterpreter() throws {
        for symbolClass: UInt8 in [0, 2, 4] {
            try nativeImageFixture(symbolClass: symbolClass).withUnsafeBytes { bytes in
                let report = try BlueBoxRunner.run(bytes: bytes, maxInstructions: 100)
                #expect(report.execution.stop == .unsupportedImport(0))
                #expect(report.imports.count == 1)
                #expect(report.imports[0].symbol == "foo")
            }
        }
    }
    #endif

    @Test(.enabled(if: mora_import_thunk_address() == 0)) func unsupportedHostsRejectNativePreparation() {
        nativeImageFixture().withUnsafeBytes { bytes in
            do {
                _ = try NativePEFImage(bytes: bytes)
                Issue.record("Native image accepted on unsupported host")
            } catch BlueBoxError.nativeExecutionUnavailable {} catch {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test(.enabled(if: mora_import_thunk_address() == 0)) func nativeBackendDoesNotDispatchOnUnsupportedHosts() {
        var frame = MORAInvocationFrame()
        var dispatched = false
        let result = NativePPCBackend.call(vector: MORATVector(codeAddress: 0x10000, tocAddress: 0),
                                            frame: &frame) { _, _ in
            dispatched = true
            return true
        }
        #expect(result.status == MORA_STATUS_UNAVAILABLE)
        #expect(result.unsupportedImport == nil)
        #expect(!dispatched)
        #expect(mora_request_stop() == MORA_STATUS_UNAVAILABLE)
    }

    @Test(.enabled(if: mora_import_thunk_address() != 0)) func nativeBackendHandlesAndStopsImports() throws {
        try nativeImageFixture().withUnsafeBytes { bytes in
            let image = try NativePEFImage(bytes: bytes)
            let vector = try image.transitionVector(for: .main)
            var frame = MORAInvocationFrame()
            let handled = NativePPCBackend.call(vector: vector, frame: &frame) { index, frame in
                #expect(index == 0)
                frame.returnGPR = 51
                return true
            }
            #expect(handled.status == MORA_STATUS_SUCCESS)
            #expect(frame.returnGPR == 51)
            let stopped = NativePPCBackend.call(vector: vector, frame: &frame) { _, _ in false }
            #expect(stopped.status == MORA_STATUS_STOPPED)
            #expect(stopped.unsupportedImport == 0)
            let named = try NativePPCBackend.call(image: image, entry: .main, frame: &frame) { imported, frame, memory in
                #expect(imported.symbol == "foo")
                #expect(memory.read(at: vector.codeAddress, count: 4) != nil)
                #expect(!memory.write(at: vector.codeAddress, bytes: [0]))
                #expect(memory.read(at: vector.tocAddress, count: 8) != nil)
                #expect(!memory.write(at: vector.tocAddress, bytes: [0]))
                frame.returnGPR = 64
                return true
            }
            #expect(named.status == MORA_STATUS_SUCCESS)
            #expect(frame.returnGPR == 64)
            let memory = try image.memoryAccess()
            let callback = try NativePPCBackend.callVector(at: try #require(image.entries.main),
                arguments: [1, 2, 3], frame: &frame, in: memory) { index, frame in
                #expect(index == 0)
                let arguments = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
                #expect(arguments == [1, 2, 3])
                frame.returnGPR = 83
                return true
            }
            #expect(callback.status == MORA_STATUS_SUCCESS)
            #expect(frame.returnGPR == 83)
            withExtendedLifetime(image) {}
        }
    }

    @Test(.enabled(if: mora_import_thunk_address() != 0)) func relocatedEntryCallsNativeImport() throws {
        try nativeImageFixture().withUnsafeBytes { bytes in
            let image = try NativePEFImage(bytes: bytes)
            #expect(image.imports.count == 1)
            #expect(image.imports[0].library == "Lib")
            #expect(image.imports[0].symbol == "foo")
            var vector = try image.transitionVector(for: .main)
            var frame = MORAInvocationFrame()
            var dispatchCount: UInt32 = 0
            withUnsafeMutablePointer(to: &dispatchCount) { count in
                #expect(mora_call(&vector, &frame, nativeImageDispatch, count) == MORA_STATUS_SUCCESS)
            }
            #expect(dispatchCount == 1)
            #expect(frame.returnGPR == 42)
            #expect(frame.returnFPR == 2.5)
            withExtendedLifetime(image) {}
        }
    }

    @Test(.enabled(if: mora_import_thunk_address() != 0)) func invalidEntriesAndRequiredDataImportsAreRejected() {
        for fixture in [nativeImageFixture(invalidCode: true), nativeImageFixture(symbolClass: 1)] {
            fixture.withUnsafeBytes { bytes in
                #expect(throws: (any Error).self) { _ = try NativePEFImage(bytes: bytes) }
            }
        }
    }

    @Test(.enabled(if: mora_import_thunk_address() != 0)) func nativeLaunchContextAndRunnerUseOwnedMappings() throws {
        try nativeImageFixture().withUnsafeBytes { bytes in
            let context = try NativeLaunchContext(bytes: bytes, application: nil)
            let memory = try NativeGuestMemory(regions: context.regions)
            #expect(memory.read(at: context.containerAddress, count: bytes.count) == Array(bytes))
            #expect(!memory.write(at: context.address, bytes: [0]))
            let pointer = try #require(memory.read(at: context.address + 16, count: 4))
            #expect(pointer == nativeWord(context.containerAddress))
            let report = try NativePEFRunner.run(bytes: bytes) { imported, frame, _ in
                #expect(imported.symbol == "foo")
                frame.returnGPR = 75
                return true
            }
            #expect(report.call.status == MORA_STATUS_SUCCESS)
            #expect(report.entry == .main)
            #expect(report.r3 == 75)
            withExtendedLifetime(context) {}
        }
    }
}
