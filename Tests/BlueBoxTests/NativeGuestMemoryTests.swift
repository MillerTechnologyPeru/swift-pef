import Testing
import CMORA
@testable import BlueBox

@Suite struct NativeGuestMemoryTests {
    @Test func callbacksRejectInvalidVectorsAndArgumentOverflow() throws {
        var vector = GuestAppleEventDescriptors.word(0x2000) + GuestAppleEventDescriptors.word(0)
        try vector.withUnsafeMutableBytes { buffer in
            let memory = try NativeGuestMemory(regions: [
                NativeMemoryRegion(address: 0x1000, bytes: buffer, writable: false)
            ])
            var frame = MORAInvocationFrame()
            for address: UInt32 in [0, 0x1001, 0x1000, 0x1004] {
                #expect(throws: GuestCallbackError.invalidVector) {
                    _ = try NativePPCBackend.callVector(at: address, arguments: [], frame: &frame,
                                                        in: memory, dispatchImport: { _, _ in true })
                }
            }
            #expect(throws: GuestCallbackError.tooManyArguments) {
                _ = try NativePPCBackend.callVector(at: 0x1000, arguments: Array(repeating: 0, count: 9),
                                                    frame: &frame, in: memory, dispatchImport: { _, _ in true })
            }
        }
    }

    @Test(.enabled(if: mora_import_thunk_address() == 0)) func callbackDescriptorMarshalsRegistersBeforeUnavailableReturn() throws {
        var descriptor = GuestRoutineDescriptor.bytes(vector: 0x1000,
                                                       procInfo: GuestRoutineDescriptor.appleEventHandlerProcInfo)
        var vector = GuestAppleEventDescriptors.word(0x2000) + GuestAppleEventDescriptors.word(0)
        var code = [UInt8](repeating: 0, count: 4)
        try descriptor.withUnsafeMutableBytes { descriptor in
            try vector.withUnsafeMutableBytes { vector in
                try code.withUnsafeMutableBytes { code in
                    let memory = try NativeGuestMemory(regions: [
                        NativeMemoryRegion(address: 0x3000, bytes: descriptor, writable: false),
                        NativeMemoryRegion(address: 0x1000, bytes: vector, writable: false),
                        NativeMemoryRegion(address: 0x2000, bytes: code, writable: false, executable: true)
                    ])
                    var frame = MORAInvocationFrame()
                    let result = try NativePPCBackend.callVector(at: 0x3000, arguments: [7, 8, 9],
                        frame: &frame, in: memory, expectedProcInfo: GuestRoutineDescriptor.appleEventHandlerProcInfo,
                        dispatchImport: { _, _ in Issue.record("Unexpected native dispatch"); return false })
                    #expect(result.status == MORA_STATUS_UNAVAILABLE)
                    let registers = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self)) }
                    #expect(registers == [7, 8, 9, 0, 0, 0, 0, 0])
                    #expect(throws: GuestCallbackError.unsupportedRoutineDescriptor) {
                        _ = try NativePPCBackend.callVector(at: 0x3000, arguments: [], frame: &frame,
                            in: memory, expectedProcInfo: 0, dispatchImport: { _, _ in true })
                    }
                }
            }
        }
    }

    @Test func checkedReadsAndWritesRespectMappingBoundaries() throws {
        var bytes: [UInt8] = [1, 2, 3, 4]
        try bytes.withUnsafeMutableBytes { buffer in
            let memory = try NativeGuestMemory(regions: [
                NativeMemoryRegion(address: 0x1000, bytes: buffer, writable: true)
            ])
            #expect(memory.read(at: 0x1001, count: 2) == [2, 3])
            #expect(memory.read(at: 0x0fff, count: 1) == nil)
            #expect(memory.read(at: 0x1003, count: 2) == nil)
            #expect(memory.read(at: 0x1000, count: -1) == nil)
            #expect(memory.read(at: 0xffff_ffff, count: Int.max) == nil)
            #expect(!memory.write(at: 0x1003, bytes: [8, 9]))
            #expect(memory.read(at: 0x1000, count: 4) == [1, 2, 3, 4])
            #expect(memory.write(at: 0x1001, bytes: [8, 9]))
            #expect(memory.read(at: 0x1000, count: 4) == [1, 8, 9, 4])
            #expect(memory.read(at: 0x1004, count: 0) == [])
        }
    }

    @Test func readOnlyAndDisjointMappingsRejectCrossingWrites() throws {
        var bytes: [UInt8] = [1, 2, 3, 4]
        try bytes.withUnsafeMutableBytes { buffer in
            let memory = try NativeGuestMemory(regions: [
                NativeMemoryRegion(address: 0x1000, bytes: UnsafeMutableRawBufferPointer(rebasing: buffer[..<2]), writable: false),
                NativeMemoryRegion(address: 0x1002, bytes: UnsafeMutableRawBufferPointer(rebasing: buffer[2...]), writable: true)
            ])
            #expect(!memory.write(at: 0x1000, bytes: [9]))
            #expect(!memory.write(at: 0x1001, bytes: [9, 9]))
            #expect(memory.read(at: 0x1000, count: 3) == nil)
            #expect(memory.write(at: 0x1002, bytes: [8, 9]))
        }
        #expect(bytes == [1, 2, 8, 9])
    }

    @Test func overlappingAndOverflowingRegionsAreRejected() {
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBytes { buffer in
            #expect(throws: BlueBoxError.self) {
                _ = try NativeGuestMemory(regions: [
                    NativeMemoryRegion(address: 0xffff_ffff, bytes: buffer, writable: true)
                ])
            }
            #expect(throws: BlueBoxError.self) {
                _ = try NativeGuestMemory(regions: [
                    NativeMemoryRegion(address: 0x1000, bytes: buffer, writable: true),
                    NativeMemoryRegion(address: 0x1002, bytes: buffer, writable: true)
                ])
            }
        }
    }
}
