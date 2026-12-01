import PEFKit
import CMORA
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

enum BlueBoxError: Error {
    case nativeExecutionUnavailable
    case mmapFailed
    case sectionProtectionFailed
    case unsupportedNativeSection(PEFSectionKind)
    case addressSpaceReservationFailed
    case invalidGuestRange
    case guestMemoryCommitFailed
    case missingEntry(String)
    case invalidEntryVector(UInt32)
    case guestLayoutTooLarge
    case invalidArguments(String)
}

/// Anonymous host memory backing one instantiated PEF section.
struct MappedPEFSection: ~Copyable {
    let baseAddress: UnsafeMutableRawPointer
    let byteCount: Int
    let kind: PEFSectionKind
    private let mappingAddress: UnsafeMutableRawPointer
    private let mappingByteCount: Int

    /// Sections remain writable during unpacking and relocation, including executable sections.
    init(byteCount: Int, kind: PEFSectionKind, executable: Bool,
         alignment: Int = 1) throws(BlueBoxError) {
        let pageSize = Int(sysconf(Int32(_SC_PAGESIZE)))
        guard byteCount >= 0, alignment > 0, alignment & (alignment - 1) == 0,
              pageSize > 0 else { throw .invalidGuestRange }
        let requiredAlignment = max(pageSize, alignment)
        guard byteCount <= Int.max - (pageSize - 1) else { throw .guestLayoutTooLarge }
        let size = max(pageSize, (byteCount + pageSize - 1) / pageSize * pageSize)
        // Keep the complete reservation so alignment padding is released with the section.
        let padding = requiredAlignment - pageSize
        guard size <= Int.max - padding else { throw .guestLayoutTooLarge }
        let mappingSize = size + padding
        guard let ptr = mmap(nil, mappingSize, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              ptr != MAP_FAILED else {
            throw .mmapFailed
        }
        let start = UInt(bitPattern: ptr)
        let (rounded, overflow) = start.addingReportingOverflow(UInt(requiredAlignment - 1))
        guard !overflow else {
            _ = munmap(ptr, mappingSize)
            throw .guestLayoutTooLarge
        }
        let aligned = rounded & ~UInt(requiredAlignment - 1)
        self.mappingAddress = ptr
        self.mappingByteCount = mappingSize
        self.baseAddress = ptr + Int(aligned - start)
        self.byteCount = size
        self.kind = kind
    }

    /// Call only after relocation. No writable/executable mapping is requested.
    func sealExecutable() throws(BlueBoxError) {
        mora_flush_instruction_cache(baseAddress, byteCount)
        guard mprotect(baseAddress, byteCount, PROT_READ | PROT_EXEC) == 0 else {
            throw .sectionProtectionFailed
        }
    }

    func sealReadOnly() throws(BlueBoxError) {
        guard mprotect(baseAddress, byteCount, PROT_READ) == 0 else {
            throw .sectionProtectionFailed
        }
    }

    deinit {
        _ = munmap(mappingAddress, mappingByteCount)
    }
}
