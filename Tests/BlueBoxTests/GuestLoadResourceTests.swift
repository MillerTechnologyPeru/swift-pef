import CMORA
import Graphite
import Testing
@testable import BlueBox

/// SetResLoad and LoadResource: a resource got without loading has an empty handle until it is loaded.
@Suite struct GuestLoadResourceTests {
    private final class Guest {
        var memory: [UInt32: UInt8] = [:]
        var runtime: ToolboxRuntime

        init() throws {
            runtime = ToolboxRuntime(resources: try ResourceFile(bytes: ResourceMap.write([
                (resource: Resource(type: "DATA", id: 128), bytes: [1, 2, 3, 4])
            ])))
        }

        func read(_ address: UInt32, _ count: Int) -> [UInt8]? {
            (0 ..< count).map { memory[address &+ UInt32($0)] ?? 0 }
        }
        func write(_ address: UInt32, _ bytes: [UInt8]) -> Bool {
            for (index, byte) in bytes.enumerated() { memory[address &+ UInt32(index)] = byte }
            return true
        }
        @discardableResult
        func call(_ name: String, _ arguments: [UInt32] = []) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                                     frame: &frame, readGuest: read, writeGuest: write), "\(name)")
            return frame.returnGPR
        }
        func long(_ address: UInt32) -> UInt32 { GuestPortCodec.long(read(address, 4)!, 0) }
        func error() -> Int32 { Int32(bitPattern: call("ResError")) }
        func get() -> UInt32 { call("GetResource", [FourCharCode("DATA").rawValue, 128]) }
    }

    @Test func loadsAResourceGotWithoutLoading() throws {
        let guest = try Guest()
        guest.call("SetResLoad", [0])
        let handle = guest.get()
        #expect(handle != 0 && guest.long(handle) == 0)
        guest.call("LoadResource", [handle])
        #expect(guest.error() == 0)
        #expect(guest.read(guest.long(handle), 4) == [1, 2, 3, 4])
        // A loaded resource keeps what the program wrote in it.
        _ = guest.write(guest.long(handle), [9])
        guest.call("LoadResource", [handle])
        #expect(guest.read(guest.long(handle), 4) == [9, 2, 3, 4])
    }

    @Test func gettingWithLoadingFillsAnEmptyHandle() throws {
        let guest = try Guest()
        guest.call("SetResLoad", [0])
        let handle = guest.get()
        guest.call("SetResLoad", [1])
        #expect(guest.get() == handle)
        #expect(guest.read(guest.long(handle), 4) == [1, 2, 3, 4])
    }

    @Test func aHandleThatIsNoResourceIsNotFound() throws {
        let guest = try Guest()
        guest.call("LoadResource", [0])
        #expect(guest.error() == MacError.resourceNotFound.code)
    }
}
