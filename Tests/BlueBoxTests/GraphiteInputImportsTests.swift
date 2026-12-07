import CMORA
import GraphiteEvents
import Testing
@testable import BlueBox

@Suite struct GraphiteInputImportsTests {
    private func call(_ name: String, _ argument: UInt32, input: InputState, memory: inout [UInt32: UInt8]) -> UInt32? {
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { $0.bindMemory(to: UInt32.self)[0] = argument }
        var written = memory
        let handled = GraphiteInputImports.dispatch(
            GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector), frame: &frame, input: input,
            events: ClassicEventQueue(),
            writeGuest: { address, data in
                for (index, byte) in data.enumerated() { written[address &+ UInt32(index)] = byte }
                return true
            })
        memory = written
        return handled ? frame.returnGPR : nil
    }

    @Test func keyMapAndButtonComeFromInputState() {
        let input = InputState()
        var memory = [UInt32: UInt8]()
        #expect(call("GetKeys", 0x100, input: input, memory: &memory) != nil)
        #expect((0 ..< 16).allSatisfy { memory[0x100 + UInt32($0)] == 0 })
        input.setKey(56, down: true)
        _ = call("GetKeys", 0x100, input: input, memory: &memory)
        #expect(memory[0x100 + 7] == 1)
        #expect(call("Button", 0, input: input, memory: &memory) == 0)
        input.buttons = 1
        #expect(call("Button", 0, input: input, memory: &memory) == 1)
        #expect(call("StillDown", 0, input: input, memory: &memory) == 1)
        // KeyTranslate takes its key code in the second argument, 0 here: the A key.
        #expect(call("KeyTranslate", 0x100, input: input, memory: &memory) == 0x61)
        #expect(call("NoSuchCall", 0, input: input, memory: &memory) == nil)
    }
}
