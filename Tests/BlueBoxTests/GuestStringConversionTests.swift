import CMORA
import Testing
@testable import BlueBox

@Suite struct GuestStringConversionTests {
    @Test(arguments: ["p2cstr", "P2CStr", "c2pstr", "C2PStr", "p2cstrcpy", "c2pstrcpy",
                      "CopyPascalStringToC", "CopyCStringToPascal"])
    func convertsAliasesWithCorrectArgumentOrderAndOverlap(_ name: String) {
        let toC = ["p2cstr", "P2CStr", "p2cstrcpy", "CopyPascalStringToC"].contains(name)
        let inPlace = ["p2cstr", "P2CStr", "c2pstr", "C2PStr"].contains(name)
        let destinationFirst = name == "p2cstrcpy" || name == "c2pstrcpy"
        let source: UInt32 = 32
        let destination: UInt32 = inPlace ? source : source + 1
        var memory = [UInt8](repeating: 0xCC, count: 512)
        let input: [UInt8] = toC ? [2, 0x8E, 65] : [0x8E, 65, 0]
        memory.replaceSubrange(32..<35, with: input)
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { bytes in
            let registers = bytes.bindMemory(to: UInt32.self)
            registers[0] = destinationFirst ? destination : source
            registers[1] = destinationFirst ? source : destination
        }
        var runtime = ToolboxRuntime()
        let handled = runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                                       frame: &frame, readGuest: { address, count in
            guard Int(address) <= memory.count, count <= memory.count - Int(address) else { return nil }
            return Array(memory[Int(address)..<Int(address) + count])
        }, writeGuest: { address, bytes in
            guard Int(address) <= memory.count, bytes.count <= memory.count - Int(address) else { return false }
            memory.replaceSubrange(Int(address)..<Int(address) + bytes.count, with: bytes)
            return true
        })
        #expect(handled)
        let expected: [UInt8] = toC ? [0x8E, 65, 0] : [2, 0x8E, 65]
        #expect(Array(memory[Int(destination)..<Int(destination) + expected.count]) == expected)
        #expect(memory[Int(destination) + expected.count] == 0xCC)
        if inPlace { #expect(frame.returnGPR == source) }
    }

    @Test func handlesEmptyAndMaximumLengthWithoutReadingBeyondLimit() throws {
        var output: [UInt8] = []
        try GuestStringConversion.pascalToC(source: 100, destination: 200, read: { _, _ in [0] },
                                           write: { _, bytes in output = bytes; return true })
        #expect(output == [0])
        try GuestStringConversion.cToPascal(source: 100, destination: 200, read: { _, _ in [0] },
                                           write: { _, bytes in output = bytes; return true })
        #expect(output == [0])
        var reads = 0
        try GuestStringConversion.cToPascal(source: 100, destination: 500, read: { address, count in
            #expect(address < 355)
            #expect(count == 1)
            reads += 1
            return [65]
        }, write: { _, bytes in output = bytes; return true })
        #expect(reads == 255)
        #expect(output == [255] + Array(repeating: 65, count: 255))
    }

    @Test func reportsReadAndWriteFaultsWithoutPartialWrites() {
        var writes = 0
        #expect(throws: ToolboxMemoryFault(address: 100, write: false)) {
            try GuestStringConversion.pascalToC(source: 100, destination: 200,
                read: { _, count in count == 1 ? [5] : nil },
                write: { _, _ in writes += 1; return true })
        }
        #expect(writes == 0)
        #expect(throws: ToolboxMemoryFault(address: 102, write: false)) {
            try GuestStringConversion.cToPascal(source: 100, destination: 200,
                read: { address, _ in address < 102 ? [65] : nil },
                write: { _, _ in writes += 1; return true })
        }
        #expect(writes == 0)
        #expect(throws: ToolboxMemoryFault(address: 200, write: true)) {
            try GuestStringConversion.pascalToC(source: 100, destination: 200,
                read: { _, _ in [0] }, write: { _, _ in false })
        }
    }

    @Test func rejectsAddressWraparound() {
        #expect(throws: ToolboxMemoryFault(address: UInt32.max, write: false)) {
            try GuestStringConversion.cToPascal(source: UInt32.max, destination: 200,
                                               read: { _, _ in [65] }, write: { _, _ in true })
        }
    }

    /// Runs EqualString or RelString on strings at 16 and `secondAddress`, with
    /// whole registers for the Boolean arguments.
    private func compare(_ name: String, _ first: [UInt8], _ second: [UInt8], caseSensitive: UInt32,
                         diacriticSensitive: UInt32 = 0, secondAddress: UInt32 = 288) -> (Bool, UInt32, ToolboxRuntime) {
        var memory = [UInt8](repeating: 0, count: 600)
        memory.replaceSubrange(16 ..< 16 + first.count, with: first)
        memory.replaceSubrange(Int(secondAddress) ..< Int(secondAddress) + second.count, with: second)
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { bytes in
            let registers = bytes.bindMemory(to: UInt32.self)
            registers[0] = 16
            registers[1] = secondAddress
            registers[2] = caseSensitive
            registers[3] = diacriticSensitive
        }
        var runtime = ToolboxRuntime()
        let handled = runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                                       frame: &frame, readGuest: { address, count in
            guard Int(address) <= memory.count, count <= memory.count - Int(address) else { return nil }
            return Array(memory[Int(address)..<Int(address) + count])
        })
        return (handled, frame.returnGPR, runtime)
    }

    @Test func equalStringUsesGraphiteAndTheBooleansLowBytes() {
        // "Résumé" against "RESUME": equal only ignoring case and diacritics.
        let first: [UInt8] = [6, 0x52, 0x8E, 0x73, 0x75, 0x6D, 0x8E]
        let second: [UInt8] = [6] + Array("RESUME".utf8)
        #expect(compare("EqualString", first, second, caseSensitive: 0, diacriticSensitive: 0).1 == 1)
        #expect(compare("EqualString", first, second, caseSensitive: 0, diacriticSensitive: 1).1 == 0)
        #expect(compare("EqualString", first, second, caseSensitive: 1).1 == 0)
        // Only the low byte of a Boolean counts.
        #expect(compare("EqualString", first, second, caseSensitive: 0x100, diacriticSensitive: 0xFF00).1 == 1)
        #expect(compare("EqualString", [0], [0], caseSensitive: 1).1 == 1)
    }

    @Test func relStringOrdersThroughGraphite() {
        let (handled, result, _) = compare("RelString", [1, 0x61], [1, 0x62], caseSensitive: 0)
        #expect(handled)
        #expect(result == UInt32(bitPattern: -1))
        #expect(compare("RelString", [1, 0x62], [1, 0x61], caseSensitive: 0).1 == 1)
        #expect(compare("RelString", [1, 0x61], [1, 0x41], caseSensitive: 0).1 == 0)
    }

    @Test func unreadableStringStopsAsAMemoryFault() {
        // A length byte whose string runs past the end of guest memory.
        let (handled, _, runtime) = compare("EqualString", [1, 0x61], [5], caseSensitive: 0, secondAddress: 599)
        #expect(!handled)
        #expect(runtime.guestMemoryFault == ToolboxMemoryFault(address: 599, write: false))
    }
}
