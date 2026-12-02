import CMORA
import Testing
@testable import BlueBox
import Graphite

/// The Resource Manager's imports, served from Graphite's resource chain.
@Suite struct ResourceManagerTests {
    private struct Guest {
        var runtime: ToolboxRuntime
        var memory: [UInt32: UInt8] = [:]

        init(fork custom: [UInt8]? = nil) throws {
            let fork = try custom ?? ResourceMap.write([
                (resource: Resource(type: "TEST", id: 128, name: PascalString(bytes: Array("First".utf8))), bytes: [1, 2]),
                (resource: Resource(type: "TEST", id: 130), bytes: [3]),
                (resource: Resource(type: "ALRT", id: 7), bytes: [4, 5, 6]),
            ])
            runtime = ToolboxRuntime(resources: try ResourceFile(bytes: fork))
        }

        mutating func call(_ name: String, _ arguments: [UInt32]) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            var memory = self.memory
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                                     frame: &frame, readGuest: { address, count in
                let data = (0 ..< count).compactMap { memory[address &+ UInt32($0)] }
                return data.count == count ? data : nil
            }, writeGuest: { address, data in
                for (index, byte) in data.enumerated() { memory[address &+ UInt32(index)] = byte }
                return true
            }), "\(name)")
            self.memory = memory
            return frame.returnGPR
        }

        func word(_ address: UInt32) -> UInt32 {
            (0 ..< 4).reduce(0) { $0 << 8 | UInt32(memory[address + UInt32($1)] ?? 0) }
        }
    }

    private static let test: UInt32 = 0x5445_5354 // 'TEST'

    @Test func cursorsComeFromCURSResourcesAndSetCursorCopiesOne() throws {
        var curs = [UInt8](repeating: 0, count: 68)
        curs[0] = 0x80          // data row 0, leftmost pixel
        curs[32] = 0x80         // mask row 0
        curs[67] = 3            // hot spot h
        let fork = try ResourceMap.write([(resource: Resource(type: "CURS", id: 200), bytes: curs)])
        var guest = try Guest(fork: fork)
        let handle = guest.call("GetCursor", [200])
        #expect(handle != 0)
        #expect(guest.call("ResError", []) == 0)
        #expect(guest.call("GetCursor", [999]) == 0)
        #expect(Int32(bitPattern: guest.call("ResError", [])) == -192)
        for (index, byte) in curs.enumerated() { guest.memory[0x2000 + UInt32(index)] = byte }
        _ = guest.call("SetCursor", [0x2000])
        #expect(guest.runtime.cursor.current.hotSpot == Point(v: 0, h: 3))
        #expect(guest.runtime.cursor.current.data[0] == 0x8000)
    }

    @Test func indexedPatternsComeFromPATListResources() throws {
        var list: [UInt8] = [0, 2]
        list += [0xaa, 0x55, 0xaa, 0x55, 0xaa, 0x55, 0xaa, 0x55]
        list += [1, 2, 3, 4, 5, 6, 7, 8]
        let fork = try ResourceMap.write([(resource: Resource(type: "PAT#", id: 128), bytes: list)])
        var guest = try Guest(fork: fork)
        _ = guest.call("GetIndPattern", [0x2000, 128, 2])
        #expect((0 ..< 8).map { guest.memory[0x2000 + UInt32($0)] ?? 0 } == [1, 2, 3, 4, 5, 6, 7, 8])
        // An index past the end leaves the pattern as it was.
        _ = guest.call("GetIndPattern", [0x2000, 128, 3])
        #expect(guest.memory[0x2000] == 1)
        #expect(guest.call("ResError", []) == 0)
        // A missing list is resNotFound.
        _ = guest.call("GetIndPattern", [0x2000, 999, 1])
        #expect(Int32(bitPattern: guest.call("ResError", [])) == -192)
    }

    @Test func theApplicationsForkIsTheCurrentFile() throws {
        var guest = try Guest()
        // The file is open and current; a file made from bytes has a negative reference number.
        let current = guest.call("CurResFile", [])
        #expect(Int16(truncatingIfNeeded: current) < 0)
        _ = guest.call("UseResFile", [current])
        #expect(guest.call("ResError", []) == 0)
        _ = guest.call("UseResFile", [0x0777])
        #expect(Int32(bitPattern: guest.call("ResError", [])) == -193)
    }

    @Test func countsAndIndexesResourcesAndTypes() throws {
        var guest = try Guest()
        #expect(guest.call("CountResources", [Self.test]) == 2)
        #expect(guest.call("Count1Resources", [Self.test]) == 2)
        #expect(guest.call("CountTypes", []) == 2)
        _ = guest.call("GetIndType", [0x100, 1])
        #expect(guest.word(0x100) == Self.test || guest.word(0x100) == 0x414C_5254)
        _ = guest.call("Get1IndType", [0x100, 3])
        #expect(guest.word(0x100) == 0)
        #expect(Int32(bitPattern: guest.call("ResError", [])) == -192)
        let second = guest.call("GetIndResource", [Self.test, 2])
        #expect(second != 0)
        #expect(guest.call("GetResource", [Self.test, 130]) == second)
        #expect(guest.call("GetIndResource", [Self.test, 3]) == 0)
        #expect(guest.call("UniqueID", [Self.test]) == 129)
    }

    @Test func namedResourcesAreFoundByTheirNames() throws {
        var guest = try Guest()
        for (index, byte) in [5, 0x46, 0x69, 0x72, 0x73, 0x74].enumerated() { guest.memory[0x200 + UInt32(index)] = UInt8(byte) }
        let named = guest.call("GetNamedResource", [Self.test, 0x200])
        #expect(named != 0)
        #expect(guest.call("Get1Resource", [Self.test, 128]) == named)
        guest.memory[0x200] = 3
        #expect(guest.call("Get1NamedResource", [Self.test, 0x200]) == 0)
        #expect(Int32(bitPattern: guest.call("ResError", [])) == -192)
    }
}
