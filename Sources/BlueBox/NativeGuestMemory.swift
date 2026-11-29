/// A borrowed native mapping. Its owner must keep the storage alive for the adapter's lifetime.
struct NativeMemoryRegion {
    let address: UInt32
    let bytes: UnsafeMutableRawBufferPointer
    let writable: Bool
    var executable: Bool = false
}

/// Checked memory callbacks for native dispatch. Guest CPU accesses are not contained.
final class NativeGuestMemory {
    private let regions: [NativeMemoryRegion]
    // Image-backed adapters retain all section/vector mappings through synchronous dispatch.
    private let image: NativePEFImage?

    init(regions: [NativeMemoryRegion], retaining image: NativePEFImage? = nil) throws {
        for (index, region) in regions.enumerated() {
            let end = UInt64(region.address) + UInt64(region.bytes.count)
            guard !region.bytes.isEmpty, region.bytes.baseAddress != nil, end <= 1 << 32 else {
                throw BlueBoxError.invalidGuestRange
            }
            for previous in regions.prefix(index) {
                let previousEnd = UInt64(previous.address) + UInt64(previous.bytes.count)
                guard end <= UInt64(previous.address) || previousEnd <= UInt64(region.address) else {
                    throw BlueBoxError.invalidGuestRange
                }
            }
        }
        self.regions = regions
        self.image = image
    }

    func read(at address: UInt32, count: Int) -> [UInt8]? {
        guard let region = region(containing: address, count: count) else { return nil }
        let offset = Int(address - region.address)
        return Array(region.bytes[offset..<(offset + count)])
    }

    func containsExecutableCode(at address: UInt32) -> Bool {
        address & 3 == 0 && region(containing: address, count: 4)?.executable == true
    }

    /// Validates the whole write before copying any bytes; read-only mappings stay unchanged.
    func write(at address: UInt32, bytes: [UInt8]) -> Bool {
        guard let region = region(containing: address, count: bytes.count), region.writable else { return false }
        let offset = Int(address - region.address)
        bytes.withUnsafeBytes { source in
            if let pointer = source.baseAddress {
                region.bytes.baseAddress?.advanced(by: offset).copyMemory(from: pointer, byteCount: source.count)
            }
        }
        return true
    }

    private func region(containing address: UInt32, count: Int) -> NativeMemoryRegion? {
        guard count >= 0 else { return nil }
        let end = UInt64(address) + UInt64(count)
        guard end <= 1 << 32 else { return nil }
        return regions.first {
            address >= $0.address && end <= UInt64($0.address) + UInt64($0.bytes.count)
        }
    }
}
