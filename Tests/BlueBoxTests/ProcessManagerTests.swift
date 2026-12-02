import CMORA
import Testing
@testable import BlueBox
import Graphite

/// The guest's Process Manager imports, answered from Graphite's `ProcessManager`.
@Suite struct GuestProcessManagerTests {
    private struct Guest {
        var runtime = ToolboxRuntime(files: [GuestFile(name: "Probe", dataFork: [])])
        var memory: [UInt32: UInt8] = [:]

        mutating func call(_ name: String, _ arguments: [UInt32]) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            var memory = self.memory
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                                     frame: &frame, readGuest: { address, count in
                let data = (0 ..< count).map { memory[address &+ UInt32($0)] ?? 0 }
                return data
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

        mutating func put(_ psn: ProcessSerialNumber, at address: UInt32) {
            for (index, byte) in [psn.high, psn.low].flatMap({ [UInt8($0 >> 24), UInt8(truncatingIfNeeded: $0 >> 16),
                                                                UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0)] }).enumerated() {
                memory[address + UInt32(index)] = byte
            }
        }
    }

    @Test func theCurrentAndFrontProcessesAreTheApplicationAndTheFinder() {
        var guest = Guest()
        #expect(guest.call("GetCurrentProcess", [0x1000]) == 0)
        #expect(guest.word(0x1000) == 0 && guest.word(0x1004) == 0x0227_0001)
        #expect(guest.call("GetFrontProcess", [0x1000]) == 0)
        #expect(guest.word(0x1004) == 0x01F2_0001)
    }

    @Test func getNextProcessWalksTheListAndEndsWithProcNotFound() {
        var guest = Guest()
        guest.put(.none, at: 0x1000)
        #expect(guest.call("GetNextProcess", [0x1000]) == 0)
        #expect(guest.word(0x1004) == 0x01F2_0001)
        #expect(guest.call("GetNextProcess", [0x1000]) == 0)
        #expect(guest.word(0x1004) == 0x0227_0001)
        // After the last, procNotFound and kNoProcess in the number.
        #expect(Int32(bitPattern: guest.call("GetNextProcess", [0x1000])) == -600)
        #expect(guest.word(0x1004) == 0)
    }

    @Test func processInformationFillsTheRecordAndTheCallersPointers() {
        var guest = Guest()
        // processInfoLength 60, a Str255 for the name at 0x3000 and an FSSpec at 0x3100.
        for (offset, value) in [(0, UInt32(60)), (4, 0x3000), (56, 0x3100)] {
            for index in 0 ..< 4 { guest.memory[0x2000 + UInt32(offset + index)] = UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * index)) }
        }
        guest.put(.current, at: 0x1000)
        #expect(guest.call("GetProcessInformation", [0x1000, 0x2000]) == 0)
        #expect(guest.word(0x2000) == 60)
        #expect(guest.word(0x200C) == 0x0227_0001)
        #expect(guest.word(0x2010) == 0x4150_504C)
        #expect(guest.word(0x202C) == 0x01F2_0001)    // the launcher: the Finder
        #expect(guest.memory[0x3000] == 5 && guest.memory[0x3001] == UInt8(ascii: "P"))
        #expect(guest.memory[0x3106] == 5)             // the FSSpec's name
        // A record of another length, and a number that names no process.
        guest.memory[0x2003] = 4
        #expect(Int32(bitPattern: guest.call("GetProcessInformation", [0x1000, 0x2000])) == -50)
        guest.memory[0x2003] = 60
        guest.put(.system, at: 0x1000)
        #expect(Int32(bitPattern: guest.call("GetProcessInformation", [0x1000, 0x2000])) == -600)
    }

    @Test func sameProcessAndSetFrontProcess() {
        var guest = Guest()
        guest.put(ProcessSerialNumber(low: 0x0227_0001), at: 0x1000)
        guest.put(.current, at: 0x1008)
        #expect(guest.call("SameProcess", [0x1000, 0x1008, 0x1010]) == 0)
        #expect(guest.memory[0x1010] == 1)
        guest.put(.system, at: 0x1008)
        #expect(guest.call("SameProcess", [0x1000, 0x1008, 0x1010]) == 0)
        #expect(guest.memory[0x1010] == 0)
        #expect(guest.call("SetFrontProcess", [0x1000]) == 0)
        guest.put(ProcessSerialNumber(high: 0x1234, low: 0x5678), at: 0x1008)
        #expect(Int32(bitPattern: guest.call("SetFrontProcess", [0x1008])) == -600)
    }

    @Test func curApNameIsTheApplicationsNameInTheHeap() {
        var guest = Guest()
        let pointer = guest.call("LMGetCurApName", [])
        #expect(pointer >= GuestHeap.address)
        #expect(guest.memory[pointer] == 5 && guest.memory[pointer + 1] == UInt8(ascii: "P"))
        // The same string each time.
        #expect(guest.call("LMGetCurApName", []) == pointer)
    }

    @Test func notificationRequestsAreQueuedAndLinkedInTheGuestsRecords() {
        var guest = Guest()
        // Two NMRecs with qType 8 (at offset 4) at 0x2000 and 0x2100.
        for record: UInt32 in [0x2000, 0x2100] { guest.memory[record + 5] = 8 }
        #expect(guest.call("NMInstall", [0x2000]) == 0)
        #expect(guest.call("NMInstall", [0x2100]) == 0)
        #expect(guest.word(0x2000) == 0x2100)                                        // the first is linked to the second
        #expect(guest.memory[0x200C] == 0x02 && guest.memory[0x200D] == 0x26)       // nmReserved, 550
        #expect(guest.call("NMRemove", [0x2000]) == 0)
        #expect(Int32(bitPattern: guest.call("NMRemove", [0x2000])) == -1)
        // A record of the wrong type is nmTypErr from both.
        guest.memory[0x2305] = 3
        #expect(Int32(bitPattern: guest.call("NMInstall", [0x2300])) == -299)
        #expect(Int32(bitPattern: guest.call("NMRemove", [0x2300])) == -299)
    }
}
