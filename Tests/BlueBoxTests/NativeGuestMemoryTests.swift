import Testing
@testable import BlueBox

@Suite struct NativeGuestMemoryTests {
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
