import CMORA
import Testing
@testable import BlueBox

/// GuestHeap adapts Graphite's HeapZone, whose own tests check its rules against Mac OS 9.2.2.
/// These check the adapter: guest memory through dispatch closures, MemError, faults and rollback.
@Suite struct GuestHeapTests {
    /// A heap over a byte array at GuestHeap.address, with a write filter.
    private final class Guest {
        var bytes: [UInt8]
        var heap: GuestHeap
        var refuse: (UInt32, [UInt8]) -> Bool = { _, _ in false }

        init(capacity: UInt32 = 4096) {
            bytes = [UInt8](repeating: 0xCC, count: Int(capacity))
            heap = GuestHeap(capacity: capacity)
            heap.memory.reader = { [unowned self] address, count in
                let offset = Int(address) - Int(GuestHeap.address)
                guard offset >= 0, offset + count <= bytes.count else { return nil }
                return Array(bytes[offset ..< offset + count])
            }
            heap.memory.writer = { [unowned self] address, data in
                let offset = Int(address) - Int(GuestHeap.address)
                guard !refuse(address, data), offset >= 0, offset + data.count <= bytes.count else { return false }
                bytes.replaceSubrange(offset ..< offset + data.count, with: data)
                return true
            }
        }

        func word(_ address: UInt32) -> UInt32 {
            let offset = Int(address - GuestHeap.address)
            return bytes[offset ..< offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }

        func put(_ data: [UInt8], at address: UInt32) {
            let offset = Int(address - GuestHeap.address)
            bytes.replaceSubrange(offset ..< offset + data.count, with: data)
        }
    }

    @Test func allocatesInGuestMemoryThroughGraphite() {
        let guest = Guest()
        let pointer = guest.heap.newPointer(size: 12, clear: true)
        #expect(pointer >= GuestHeap.address)
        #expect(guest.heap.pointerSize(pointer) == 12)
        #expect(guest.heap.lastError == 0)
        let handle = guest.heap.newHandle(size: 4, clear: false)
        let block = guest.word(handle)
        #expect(block >= GuestHeap.address)
        #expect(guest.heap.handleSize(handle) == 4)
        guest.put([1, 2, 3, 4], at: block)
        // Growing keeps the contents, wherever the block ends up.
        guest.heap.setHandleSize(handle, 300)
        #expect(guest.heap.lastError == 0)
        #expect(guest.heap.handleSize(handle) == 300)
        #expect(guest.word(guest.word(handle)) == 0x0102_0304)
        #expect(guest.heap.recoverHandle(guest.word(handle)) == handle)
        // Mac OS 9.2.2: a negative size is memSCErr; a block too large, memFullErr.
        #expect(guest.heap.newPointer(size: -1, clear: false) == 0)
        #expect(guest.heap.lastError == -116)
        #expect(guest.heap.newHandle(size: 1 << 20, clear: false) == 0)
        #expect(guest.heap.lastError == -108)
        #expect(guest.heap.memoryFault == nil)
    }

    @Test func stateBitsAndEmptyHandles() {
        let guest = Guest()
        let handle = guest.heap.newHandle(size: 8, clear: false)
        guest.heap.update(handle, setting: .locked)
        #expect(guest.heap.state(handle) == 0x80)
        guest.heap.setState(handle, 0xFF)
        #expect(guest.heap.state(handle) == 0xE0)
        let empty = guest.heap.newEmptyHandle()
        #expect(empty != 0)
        #expect(guest.word(empty) == 0)
        // Mac OS 9.2.2: HGetState of a handle with no block gives nilHandleErr's low byte.
        #expect(guest.heap.state(empty) == 0x93)
        #expect(guest.heap.lastError == -109)
        guest.heap.disposeHandle(0)
        #expect(guest.heap.lastError == 0)
    }

    @Test func refusedWritesBecomeFaultsAndRollBack() {
        let guest = Guest()
        let free = guest.heap.freeBytes
        guest.refuse = { _, data in data.count == 64 }
        #expect(guest.heap.newPointer(size: 64, clear: true) == 0)
        #expect(guest.heap.freeBytes == free)
        #expect(guest.heap.memoryFault?.write == true)
        #expect(guest.heap.lastError == -110)
    }

    @Test func failedResourcePayloadIsNeverPublished() {
        let guest = Guest()
        let first = guest.heap.newHandle(size: 0, clear: false)
        guest.heap.disposeHandle(first)
        let free = guest.heap.freeBytes
        guest.refuse = { _, data in data == [1, 2, 3] }
        #expect(guest.heap.loadedHandle(bytes: [1, 2, 3]) == 0)
        #expect(guest.heap.freeBytes == free)
        #expect(guest.heap.memoryFault?.write == true)
        guest.refuse = { _, _ in false }
        let loaded = guest.heap.loadedHandle(bytes: [1, 2, 3])
        #expect(guest.heap.handleSize(loaded) == 3)
    }

    @Test func reusedHandlesGetNewGenerations() {
        let guest = Guest()
        let handle = guest.heap.newHandle(size: 4, clear: false)
        let generation = guest.heap.handleGeneration(handle)
        guest.heap.disposeHandle(handle)
        #expect(guest.heap.handleGeneration(handle) == nil)
        let again = guest.heap.newHandle(size: 4, clear: false)
        #expect(again == handle)
        #expect(guest.heap.handleGeneration(again) != generation)
    }

    @Test func memoryOutsideADispatchIsUnavailable() {
        var heap = GuestHeap(capacity: 4096)
        #expect(heap.newPointer(size: 8, clear: true) == 0)
        #expect(heap.memoryFault != nil)
    }

    @Test func temporaryMemoryCallsWriteTheirResultCode() {
        var memory = [UInt32: UInt8]()
        var runtime = ToolboxRuntime()
        func call(_ name: String, _ arguments: [UInt32]) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                                     frame: &frame, readGuest: { address, count in
                let data = (0 ..< count).compactMap { memory[address &+ UInt32($0)] }
                return data.count == count ? data : nil
            }, writeGuest: { address, data in
                for (index, byte) in data.enumerated() { memory[address &+ UInt32(index)] = byte }
                return true
            }), "\(name)")
            return frame.returnGPR
        }
        memory[0x100] = 0xFF; memory[0x101] = 0xFF
        let handle = call("TempNewHandle", [64, 0x100])
        #expect(handle != 0)
        #expect(memory[0x100] == 0 && memory[0x101] == 0)
        #expect(call("GetHandleSize", [handle]) == 64)
        _ = call("TempHLock", [handle, 0x100])
        #expect(call("HGetState", [handle]) == 0x80)
        _ = call("TempHUnlock", [handle, 0x100])
        #expect(call("HGetState", [handle]) == 0)
        _ = call("TempDisposeHandle", [handle, 0x100])
        #expect(memory[0x101] == 0)
        // More than the heap has: a NULL handle and memFullErr (-108 = 0xFF94).
        #expect(call("TempNewHandle", [0x7000_0000, 0x100]) == 0)
        #expect(memory[0x100] == 0xFF && memory[0x101] == 0x94)
        // A NULL result pointer is allowed.
        _ = call("TempNewHandle", [16, 0])
    }

    @Test func numberAndStringConversion() {
        var memory = [UInt32: UInt8]()
        var runtime = ToolboxRuntime()
        func call(_ name: String, _ arguments: [UInt32]) {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                                     frame: &frame, readGuest: { address, count in
                let data = (0 ..< count).compactMap { memory[address &+ UInt32($0)] }
                return data.count == count ? data : nil
            }, writeGuest: { address, data in
                for (index, byte) in data.enumerated() { memory[address &+ UInt32(index)] = byte }
                return true
            }), "\(name)")
        }
        call("NumToString", [UInt32(bitPattern: -1234), 0x100])
        #expect((0 ..< 6).map { memory[0x100 + UInt32($0)] ?? 0 } == [5] + Array("-1234".utf8))
        memory[0x200] = 6
        for (index, byte) in Array(" 42abc".utf8).enumerated() { memory[0x201 + UInt32(index)] = byte }
        call("StringToNum", [0x200, 0x300])
        #expect((0 ..< 4).map { memory[0x300 + UInt32($0)] ?? 0xEE } == [0, 0, 0, 42])
    }

    @Test func memoryManagerImportsDispatchToGraphite() {
        var memory = [UInt32: UInt8]()
        var runtime = ToolboxRuntime()
        func call(_ name: String, _ arguments: [UInt32]) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                                     frame: &frame, readGuest: { address, count in
                let data = (0 ..< count).compactMap { memory[address &+ UInt32($0)] }
                return data.count == count ? data : nil
            }, writeGuest: { address, data in
                for (index, byte) in data.enumerated() { memory[address &+ UInt32(index)] = byte }
                return true
            }), "\(name)")
            return frame.returnGPR
        }
        let handle = call("NewHandleClear", [8])
        _ = call("SetHandleSize", [handle, 100])
        #expect(call("MemError", []) == 0)
        #expect(call("GetHandleSize", [handle]) == 100)
        _ = call("HLock", [handle])
        #expect(call("HGetState", [handle]) == 0x80)
        _ = call("HSetState", [handle, 0x40])
        #expect(call("HGetState", [handle]) == 0x40)
        _ = call("EmptyHandle", [handle])
        #expect(call("HGetState", [handle]) == 0x93)
        #expect(Int32(bitPattern: call("MemError", [])) == -109)
        _ = call("ReallocateHandle", [handle, 12])
        #expect(call("GetHandleSize", [handle]) == 12)
        let pointer = call("NewPtr", [16])
        _ = call("SetPtrSize", [pointer, 8])
        #expect(call("GetPtrSize", [pointer]) == 8)
        #expect(call("MaxBlock", []) > 0)
        #expect(call("CompactMem", [0x7FFF_FFFF]) > 0)
        _ = call("PurgeMem", [16])
        #expect(call("MemError", []) == 0)
    }
}
