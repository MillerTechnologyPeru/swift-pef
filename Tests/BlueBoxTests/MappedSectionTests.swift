import PEFKit
import Testing
@testable import BlueBox

@Suite struct MappedSectionTests {
    @Test func executableSectionsAreWritableBeforeSealingAndHonorAlignment() throws {
        let section = try MappedPEFSection(byteCount: 20, kind: .code, executable: true,
                                           alignment: 65536)
        #expect(UInt(bitPattern: section.baseAddress) & 65535 == 0)
        #expect(section.byteCount >= 20)
        section.baseAddress.storeBytes(of: UInt32(0x4e800020).bigEndian, as: UInt32.self)
        try section.sealExecutable()
        #expect(section.baseAddress.load(as: UInt32.self) == UInt32(0x4e800020).bigEndian)
    }

    @Test func invalidLengthsAndAlignmentsAreRejected() {
        for (count, alignment) in [(-1, 1), (4, 0), (4, 3), (Int.max, 1)] {
            do {
                let section = try MappedPEFSection(byteCount: count, kind: .code,
                                                   executable: true, alignment: alignment)
                _ = section.baseAddress
                Issue.record("Accepted invalid section size/alignment")
            } catch {}
        }
    }
}
