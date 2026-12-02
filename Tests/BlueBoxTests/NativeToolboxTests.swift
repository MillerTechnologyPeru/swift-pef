import CMORA
import Testing
@testable import BlueBox

/// The native path reaches the same ToolboxRuntime as the emulated one, through NativeGuestMemory.
@Suite struct NativeToolboxTests {
    /// Guest memory over host buffers placed at the Toolbox's fixed guest addresses.
    private final class Buffers {
        let regions: [NativeMemoryRegion]
        let storage: [UnsafeMutableRawBufferPointer]

        init() {
            let layout: [(UInt32, Int)] = [
                (GuestQuickDrawGlobals.address, Int(GuestQuickDrawGlobals.byteCount)),
                (GuestWindowManager.address, Int(GuestWindowManager.byteCount)),
                (GuestHeap.address, 1 << 16),
            ]
            storage = layout.map { _, count in
                let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: count, alignment: 16)
                buffer.initializeMemory(as: UInt8.self, repeating: 0)
                return buffer
            }
            regions = zip(layout, storage).map { NativeMemoryRegion(address: $0.0, bytes: $1, writable: true) }
        }

        deinit { storage.forEach { $0.deallocate() } }
    }

    private func call(_ toolbox: inout NativeToolbox, _ name: String, _ arguments: [UInt32],
                      memory: NativeGuestMemory) -> UInt32 {
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { bytes in
            let registers = bytes.bindMemory(to: UInt32.self)
            for (index, value) in arguments.enumerated() { registers[index] = value }
        }
        #expect(toolbox.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                                 frame: &frame, memory: memory), "\(name)")
        return frame.returnGPR
    }

    @Test func toolboxCallsReachGraphiteThroughNativeMemory() throws {
        let buffers = Buffers()
        let memory = try NativeGuestMemory(regions: buffers.regions)
        var toolbox = NativeToolbox()
        let handle = call(&toolbox, "NewHandleClear", [8], memory: memory)
        #expect(handle >= GuestHeap.address)
        #expect(call(&toolbox, "GetHandleSize", [handle], memory: memory) == 8)
        // The master pointer is in the guest's memory, as the guest reads it.
        let block = memory.read(at: handle, count: 4)!.reduce(0) { $0 << 8 | UInt32($1) }
        #expect(block >= GuestHeap.address)
        #expect(memory.read(at: block, count: 8) == [UInt8](repeating: 0, count: 8))
        // GetKeys writes the key map through the same memory.
        _ = call(&toolbox, "GetKeys", [GuestHeap.address + 0x1000], memory: memory)
        #expect(memory.read(at: GuestHeap.address + 0x1000, count: 16) == [UInt8](repeating: 0, count: 16))
        #expect(toolbox.runtime.handledImportCount == 3)
        #expect(toolbox.runtime.guestMemoryFault == nil)
    }

    @Test func scriptManagerAnswersForRoman() throws {
        let buffers = Buffers()
        let memory = try NativeGuestMemory(regions: buffers.regions)
        var toolbox = NativeToolbox()
        // Only the low halves of the registers are the shorts; the high halves are ignored.
        #expect(call(&toolbox, "GetScriptVariable", [0xdead_0000, 0xbeef_0054], memory: memory) == 12)
        #expect(call(&toolbox, "GetScriptVariable", [0, 78], memory: memory) == 0x0016_000c)
        #expect(call(&toolbox, "GetScriptVariable", [0, 4], memory: memory) == 0xffff_ffff)
        #expect(call(&toolbox, "GetScriptVariable", [1, 84], memory: memory) == 0)
        #expect(call(&toolbox, "GetScriptManagerVariable", [0], memory: memory) == 0x0710)
        #expect(call(&toolbox, "FontScript", [], memory: memory) == 0)
        // Every font is Roman's, as there is only the one script.
        #expect(call(&toolbox, "FontToScript", [22], memory: memory) == 0)
    }

    @Test func trapAddressesComeFromTheTable() throws {
        let buffers = Buffers()
        let memory = try NativeGuestMemory(regions: buffers.regions)
        var toolbox = NativeToolbox()
        let unimplemented = call(&toolbox, "GetToolTrapAddress", [0xa89f], memory: memory)
        #expect(unimplemented == GuestTrapTable.unimplementedAddress)
        // Flags above an OS trap's low byte don't change which trap it is.
        let hwPriv = call(&toolbox, "GetOSTrapAddress", [0xa198], memory: memory)
        #expect(hwPriv != unimplemented)
        #expect(call(&toolbox, "GetOSTrapAddress", [0x98], memory: memory) == hwPriv)
        // A trap nothing here knows is _Unimplemented's.
        #expect(call(&toolbox, "GetOSTrapAddress", [0xa0ee], memory: memory) == unimplemented)
        // A patched trap is at the guest's address, and a call to it is the guest's own code to run.
        _ = call(&toolbox, "SetOSTrapAddress", [0x0123_4560, 0xa198], memory: memory)
        #expect(call(&toolbox, "GetOSTrapAddress", [0xa198], memory: memory) == 0x0123_4560)
        _ = call(&toolbox, "SetOSTrapAddress", [hwPriv, 0xa198], memory: memory)
        // A served trap can be called through its address; the register arguments don't matter to a no-op.
        #expect(call(&toolbox, "CallOSTrapUniversalProc", [hwPriv, 0x5e67_1822, 9, 0xa198], memory: memory) == 0)
    }

    @Test func zonesAreTheApplicationHeapAndTheSystemOne() throws {
        let buffers = Buffers()
        let memory = try NativeGuestMemory(regions: buffers.regions)
        var toolbox = NativeToolbox()
        let application = call(&toolbox, "ApplicationZone", [], memory: memory)
        let system = call(&toolbox, "SystemZone", [], memory: memory)
        #expect(application == GuestHeap.address)
        #expect(system != application)
        #expect(call(&toolbox, "GetZone", [], memory: memory) == application)
        _ = call(&toolbox, "SetZone", [system], memory: memory)
        #expect(call(&toolbox, "GetZone", [], memory: memory) == system)
        #expect(call(&toolbox, "MemError", [], memory: memory) == 0)
        _ = call(&toolbox, "SetGrowZone", [0x1234_5678], memory: memory)
        #expect(call(&toolbox, "GetGrowZone", [], memory: memory) == 0x1234_5678)
    }

    @Test func reserveMemFailsOnlyForABlockTheHeapCannotHold() throws {
        let buffers = Buffers()
        let memory = try NativeGuestMemory(regions: buffers.regions)
        var toolbox = NativeToolbox()
        _ = call(&toolbox, "ReserveMem", [1024], memory: memory)
        #expect(call(&toolbox, "MemError", [], memory: memory) == 0)
        _ = call(&toolbox, "ReserveMem", [0x7fff_0000], memory: memory)
        #expect(Int32(bitPattern: call(&toolbox, "MemError", [], memory: memory)) == -108)
    }

    @Test func specialFoldersAreOnTheScratchVolume() throws {
        let buffers = Buffers()
        let memory = try NativeGuestMemory(regions: buffers.regions)
        var toolbox = NativeToolbox()
        let output = GuestHeap.address + 0x2000
        // FindFolder(kOnSystemDisk, 'pref', kDontCreateFolder, ...) and again asked to create: the same
        // folder of the scratch volume, whose root is folder 2.
        var found: [(Int16, UInt32)] = []
        for create: UInt32 in [0, 1] {
            #expect(call(&toolbox, "FindFolder", [0xffff, 0x7072_6566, create, output, output + 4], memory: memory) == 0)
            let bytes = memory.read(at: output, count: 8)!
            found.append((Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1])),
                          bytes[4...].reduce(0) { $0 << 8 | UInt32($1) }))
        }
        #expect(found[0] == found[1])
        #expect(found[0].0 == -101)
        #expect(found[0].1 > 2)
        // A type with no folder is fnfErr, and the outputs are left as they were.
        memory.write(at: output, bytes: [UInt8](repeating: 0xAA, count: 8))
        #expect(Int32(bitPattern: call(&toolbox, "FindFolder", [0xffff, 0x7a7a_7a7a, 0, output, output + 4], memory: memory)) == -43)
        #expect(memory.read(at: output, count: 8) == [UInt8](repeating: 0xAA, count: 8))
    }

    @Test func systemZoneBlocksComeFromTheHeap() throws {
        let buffers = Buffers()
        let memory = try NativeGuestMemory(regions: buffers.regions)
        var toolbox = NativeToolbox()
        let pointer = call(&toolbox, "NewPtrSysClear", [16], memory: memory)
        #expect(pointer >= GuestHeap.address)
        #expect(call(&toolbox, "GetPtrSize", [pointer], memory: memory) == 16)
        let handle = call(&toolbox, "NewHandleSys", [8], memory: memory)
        #expect(call(&toolbox, "GetHandleSize", [handle], memory: memory) == 8)
    }

    @Test func memoryOutsideTheMappedRegionsFaults() throws {
        let buffers = Buffers()
        let memory = try NativeGuestMemory(regions: buffers.regions)
        var toolbox = NativeToolbox()
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { $0.bindMemory(to: UInt32.self)[0] = 0x6000_0000 }
        #expect(toolbox.dispatch(GuestImport(library: "InterfaceLib", symbol: "GetKeys", symbolClass: .tVector),
                                 frame: &frame, memory: memory) == false)
    }

    @Test func qdIsTheQuickDrawGlobals() {
        #expect(NativeToolbox.resolveData(GuestImport(library: "InterfaceLib", symbol: "qd", symbolClass: .data))
                == GuestQuickDrawGlobals.address)
        // Other InterfaceLib data points at a zero page; other libraries' data is left unresolved.
        #expect(NativeToolbox.resolveData(GuestImport(library: "InterfaceLib", symbol: "CallComponentUPP", symbolClass: .data))
                == NativeToolboxMemory.unresolvedDataAddress)
        #expect(NativeToolbox.resolveData(GuestImport(library: "Other", symbol: "x", symbolClass: .data)) == nil)
    }
}

@Suite struct NativeToolboxMemoryTests {
    @Test func mapsTheFixedRegionsOrRefusesToMoveThem() throws {
        // An address this process already uses makes the launch fail; one that is free is mapped exactly.
        guard let memory = try? NativeToolboxMemory() else { return }
        #expect(memory.regions.map(\.address).contains(GuestHeap.address))
        let heap = try #require(memory.regions.first { $0.address == GuestHeap.address })
        heap.bytes.storeBytes(of: 0x5A, as: UInt8.self)
        #expect(heap.bytes[0] == 0x5A)
        #expect(memory.screenPixels == UnsafeMutableRawPointer(bitPattern: UInt(GuestQuickDrawGlobals.screenAddress)))
    }
}
