import CMORA
import PEFKit

/// CFM initialization storage containing actual PPC32 pointers, owned for the full launch.
final class NativeLaunchContext {
    private let context: MappedPEFSection
    private let container: MappedPEFSection
    private let containerLength: Int
    let address: UInt32
    let containerAddress: UInt32

    init(bytes: UnsafeRawBufferPointer, application: GuestFile?) throws {
        guard UInt.bitWidth == 32, mora_import_thunk_address() != 0 else {
            throw BlueBoxError.nativeExecutionUnavailable
        }
        guard UInt32(exactly: bytes.count) != nil else { throw BlueBoxError.guestLayoutTooLarge }
        context = try MappedPEFSection(byteCount: 4096, kind: .constant, executable: false)
        containerLength = application == nil ? bytes.count : 0
        container = try MappedPEFSection(byteCount: containerLength, kind: .constant, executable: false)
        guard let address = UInt32(exactly: UInt(bitPattern: context.baseAddress)),
              UInt64(address) + UInt64(context.byteCount) <= 1 << 32,
              let containerAddress = UInt32(exactly: UInt(bitPattern: container.baseAddress)),
              UInt64(containerAddress) + UInt64(containerLength) <= 1 << 32 else {
            throw BlueBoxError.guestLayoutTooLarge
        }
        self.address = address
        self.containerAddress = containerAddress
        let block = GuestFragmentContext.bytes(containerLength: bytes.count, application: application,
                                               address: address, containerAddress: containerAddress)
        block.withUnsafeBytes { source in
            if let pointer = source.baseAddress {
                context.baseAddress.copyMemory(from: pointer, byteCount: source.count)
            }
        }
        if containerLength > 0, let pointer = bytes.baseAddress {
            container.baseAddress.copyMemory(from: pointer, byteCount: containerLength)
        }
        try context.sealReadOnly()
        try container.sealReadOnly()
    }

    var regions: [NativeMemoryRegion] {
        var regions = [NativeMemoryRegion(address: address,
                                          bytes: UnsafeMutableRawBufferPointer(start: context.baseAddress,
                                                                               count: context.byteCount),
                                          writable: false)]
        if containerLength > 0 {
            regions.append(NativeMemoryRegion(address: containerAddress,
                                               bytes: UnsafeMutableRawBufferPointer(start: container.baseAddress,
                                                                                    count: containerLength),
                                               writable: false))
        }
        return regions
    }
}
