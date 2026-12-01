import CMORA
import Graphite
import Testing
@testable import BlueBox

@Suite struct GuestFragmentSymbolTests {
    private final class Guest {
        var runtime: ToolboxRuntime
        var bytes: [UInt32: UInt8] = [:]
        var deniedWrite: UInt32?
        init(symbols: GuestFragmentSymbols? = nil, interfaceLib: [FragmentSymbol<UInt32>]? = nil) {
            runtime = ToolboxRuntime(fragmentSymbols: symbols, interfaceLibExports: interfaceLib)
        }
        func put(_ address: UInt32, _ data: [UInt8]) {
            for (index, byte) in data.enumerated() { bytes[address + UInt32(index)] = byte }
        }
        func read(_ address: UInt32, _ count: Int) -> [UInt8]? {
            guard UInt64(address) + UInt64(count) <= 1 << 32 else { return nil }
            let data = (0..<count).compactMap { bytes[address + UInt32($0)] }
            return data.count == count ? data : nil
        }
        func call(_ name: String, _ arguments: [UInt32], handled: Bool = true) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            let result = runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                frame: &frame, readGuest: read, writeGuest: { address, bytes in
                    guard address != self.deniedWrite else { return false }
                    self.put(address, bytes)
                    return true
                })
            #expect(result == handled)
            return frame.returnGPR
        }
    }

    @Test func namesAreExactBytesAndOutputsUseGuestWidths() {
        let guest = Guest(symbols: GuestFragmentSymbols(symbols: [
            .init(name: [0x80, 0xFF], address: 0xFEDCBA98, kind: .transitionVector)
        ]))
        guest.put(0x100, [2, 0x80, 0xFF])
        guest.put(0x204, [0xAA, 0xBB])
        #expect(guest.call("FindSymbol", [1, 0x100, 0x200, 0x204]) == 0)
        #expect(guest.read(0x200, 4) == [0xFE, 0xDC, 0xBA, 0x98])
        #expect(guest.read(0x204, 2) == [2, 0xBB])
        #expect(guest.call("CountSymbols", [1, 0x208]) == 0)
        #expect(guest.read(0x208, 4) == [0, 0, 0, 1])
        let empty = Guest(symbols: GuestFragmentSymbols(symbols: []))
        #expect(empty.call("CountSymbols", [1, 0x200]) == 0)
        #expect(empty.read(0x200, 4) == [0, 0, 0, 0])
    }

    @Test func missingSymbolsAndConnectionsPreserveOutputs() {
        let guest = Guest(symbols: GuestFragmentSymbols(symbols: [
            .init(name: Array("Name".utf8), address: 42, kind: .data)
        ]))
        guest.put(0x100, [4] + Array("name".utf8))
        guest.put(0x200, [1, 2, 3, 4, 5])
        #expect(Int32(bitPattern: guest.call("FindSymbol", [1, 0x100, 0x200, 0x204])) == -2802)
        #expect(Int32(bitPattern: guest.call("FindSymbol", [0, 0xFFFFFFFF, 0x200, 0x204])) == -2801)
        #expect(guest.read(0x200, 5) == [1, 2, 3, 4, 5])
        let unprepared = Guest()
        #expect(Int32(bitPattern: unprepared.call("CountSymbols", [1, 0x200])) == -2801)
        #expect(unprepared.bytes.isEmpty)
    }

    @Test func invalidGuestNamesAndOutputsStopWithMemoryFaults() {
        for address: UInt32 in [0x100, 0x200, 0x204] {
            let guest = Guest(symbols: GuestFragmentSymbols(symbols: [
                .init(name: [65], address: 42, kind: .data)
            ]))
            if address != 0x100 { guest.put(0x100, [1, 65]); guest.deniedWrite = address }
            _ = guest.call("FindSymbol", [1, 0x100, 0x200, 0x204], handled: false)
            #expect(guest.runtime.guestMemoryFault == ToolboxMemoryFault(address: address, write: address != 0x100))
            #expect(guest.runtime.handledImportCount == 0)
        }
    }

    @Test func getSharedLibraryAnswersFromGraphitesRegistry() {
        let guest = Guest(symbols: GuestFragmentSymbols(symbols: [], name: PascalString(bytes: Array("App".utf8))))
        guest.put(0x100, [7] + Array("DragLib".utf8))
        guest.put(0x110, [3] + Array("App".utf8))
        guest.put(0x200, [0xAA, 0xAA, 0xAA, 0xAA, 0xBB, 0xBB, 0xBB, 0xBB])
        let pwpc: UInt32 = 0x7077_7063
        // No library is available: cfragNoLibraryErr, the name in errName, outputs untouched.
        #expect(Int32(bitPattern: guest.call("GetSharedLibrary", [0x100, pwpc, 1, 0x200, 0x204, 0x300])) == -2804)
        #expect(guest.read(0x300, 8) == [7] + Array("DragLib".utf8))
        #expect(guest.read(0x200, 8) == [0xAA, 0xAA, 0xAA, 0xAA, 0xBB, 0xBB, 0xBB, 0xBB])
        #expect(Int32(bitPattern: guest.call("GetSharedLibrary", [0x100, pwpc, 2, 0x200, 0x204, 0])) == -2804)
        // The application's own connection, found and referenced.
        #expect(guest.call("GetSharedLibrary", [0x110, pwpc, 2, 0x200, 0x204, 0x300]) == 0)
        #expect(guest.read(0x200, 8) == [0, 0, 0, 1, 0, 0, 0, 0])
        #expect(guest.call("GetSharedLibrary", [0x110, pwpc, 1, 0x200, 0x204, 0x300]) == 0)
        #expect(guest.read(0x200, 4) == [0, 0, 0, 1])
        #expect(Int32(bitPattern: guest.call("GetSharedLibrary", [0x110, 0x6D36386B, 1, 0x200, 0x204, 0x300])) == -50)
        // A private copy needs a fragment BlueBox can't prepare yet: left unsupported.
        _ = guest.call("GetSharedLibrary", [0x110, pwpc, 5, 0x200, 0x204, 0x300], handled: false)
        #expect(guest.runtime.guestMemoryFault == nil)
    }

    @Test func getIndSymbolIsZeroBased() {
        let guest = Guest(symbols: GuestFragmentSymbols(symbols: [
            .init(name: Array("Main".utf8), address: 0x1234, kind: .transitionVector)
        ]))
        #expect(guest.call("GetIndSymbol", [1, 0, 0x100, 0x200, 0x204]) == 0)
        #expect(guest.read(0x100, 5) == [4] + Array("Main".utf8))
        #expect(guest.read(0x200, 4) == [0, 0, 0x12, 0x34])
        #expect(guest.read(0x204, 1) == [2])
        #expect(Int32(bitPattern: guest.call("GetIndSymbol", [1, 1, 0x100, 0x200, 0x204])) == -2802)
        #expect(Int32(bitPattern: guest.call("GetIndSymbol", [2, 0, 0x100, 0x200, 0x204])) == -2801)
    }

    @Test func interfaceLibIsConnectedWithTheApplicationsImports() {
        let guest = Guest(symbols: GuestFragmentSymbols(symbols: []), interfaceLib: [
            FragmentSymbol(name: PascalString(bytes: Array("EqualString".utf8)), address: 0x0120_0010, kind: .transitionVector),
            FragmentSymbol(name: PascalString(bytes: Array("qd".utf8)), address: 0x2000_0000, kind: .data),
        ])
        guest.put(0x100, [12] + Array("InterfaceLib".utf8))
        let pwpc: UInt32 = 0x7077_7063
        #expect(guest.call("GetSharedLibrary", [0x100, pwpc, 2, 0x200, 0x204, 0x300]) == 0)
        #expect(guest.read(0x200, 8) == [0, 0, 0, 2, 0, 0, 0, 0])
        #expect(guest.call("CountSymbols", [2, 0x208]) == 0)
        #expect(guest.read(0x208, 4) == [0, 0, 0, 2])
        guest.put(0x110, [11] + Array("EqualString".utf8))
        #expect(guest.call("FindSymbol", [2, 0x110, 0x210, 0x214]) == 0)
        #expect(guest.read(0x210, 5) == [0x01, 0x20, 0x00, 0x10, 2])
        guest.put(0x120, [2] + Array("qd".utf8))
        #expect(guest.call("FindSymbol", [2, 0x120, 0x210, 0x214]) == 0)
        #expect(guest.read(0x210, 5) == [0x20, 0, 0, 0, 1])
        // InterfaceLib's other calls aren't served, so they aren't exported.
        guest.put(0x130, [7] + Array("SysBeep".utf8))
        #expect(Int32(bitPattern: guest.call("FindSymbol", [2, 0x130, 0x210, 0x214])) == -2802)
        // The application stays connection 1.
        #expect(guest.call("CountSymbols", [1, 0x208]) == 0)
        #expect(guest.read(0x208, 4) == [0, 0, 0, 0])
    }
}
