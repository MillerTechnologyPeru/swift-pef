import CMORA
import GraphiteSound
import Synchronization
import Testing
@testable import BlueBox

struct GuestSoundTests {

    /// A device the test pulls frames from.
    private final class Output: AudioOutput {
        let sampleRate = 44100
        private let render = Mutex<(@Sendable (UnsafeMutableBufferPointer<Float>) -> Void)?>(nil)
        func start(render: @escaping @Sendable (UnsafeMutableBufferPointer<Float>) -> Void) {
            self.render.withLock { $0 = render }
        }
        func stop() { render.withLock { $0 = nil } }
        func play(frames: Int) -> [Float] {
            var buffer = [Float](repeating: 0, count: frames * 2)
            buffer.withUnsafeMutableBufferPointer { samples in render.withLock { $0?(samples) } }
            return buffer
        }
    }

    private final class Guest {
        var memory: [UInt32: UInt8] = [:]
        var runtime = ToolboxRuntime()
        func read(_ address: UInt32, _ count: Int) -> [UInt8]? {
            (0 ..< count).map { memory[address &+ UInt32($0)] ?? 0 }
        }
        func write(_ address: UInt32, _ bytes: [UInt8]) -> Bool {
            for (index, byte) in bytes.enumerated() { memory[address &+ UInt32(index)] = byte }
            return true
        }
        @discardableResult
        func call(_ name: String, _ arguments: [UInt32]) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(runtime.dispatch(GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector),
                                     frame: &frame, readGuest: read, writeGuest: write), "\(name)")
            return frame.returnGPR
        }
    }

    @Test func aBufferCommandIsHeardAndTheChannelIsBusyMeanwhile() {
        let guest = Guest(), output = Output()
        guest.runtime.sound.makeOutput = { output }
        // A standard header: 64 bytes of full-scale samples at 44.1 kHz.
        let header: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 64, 0xAC, 0x44, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 60]
        _ = guest.write(0x1000, header + [UInt8](repeating: 0xFF, count: 64))
        // bufferCmd (81) with the header's address.
        _ = guest.write(0x2000, [0, 81, 0, 0, 0, 0, 0x10, 0])
        #expect(guest.call("SndNewChannel", [0x3000, 5, 0, 0]) == 0)
        let channel = GuestPortCodec.long(guest.read(0x3000, 4)!, 0)
        #expect(channel != 0)
        #expect(guest.call("SndDoImmediate", [channel, 0x2000]) == 0)
        #expect(guest.call("SndChannelStatus", [channel, 24, 0x4000]) == 0)
        #expect(guest.read(0x400C, 1) == [1])
        #expect(output.play(frames: 32).contains { $0 > 0.5 })
        _ = output.play(frames: 256)
        guest.call("SndChannelStatus", [channel, 24, 0x4000])
        #expect(guest.read(0x400C, 1) == [0])
        #expect(guest.call("SndDisposeChannel", [channel, 1]) == 0)
    }

    @Test func aSoundInMACEIsPassedOver() {
        let guest = Guest(), output = Output()
        guest.runtime.sound.makeOutput = { output }
        // A compressed header (0xFE) of one channel and one packet, with compression ID MACE 3:1.
        var header: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 1, 0xAC, 0x44, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFE, 60]
        header += [0, 0, 0, 1] + [UInt8](repeating: 0, count: 14) + Array("MAC3".utf8)
        header += [UInt8](repeating: 0, count: 64 - header.count)
        _ = guest.write(0x1000, header)
        _ = guest.write(0x2000, [0, 81, 0, 0, 0, 0, 0x10, 0])
        #expect(guest.call("SndNewChannel", [0x3000, 5, 0, 0]) == 0)
        let channel = GuestPortCodec.long(guest.read(0x3000, 4)!, 0)
        #expect(guest.call("SndDoImmediate", [channel, 0x2000]) == 0)
    }

    @Test func withoutADeviceNoChannelIsBusy() {
        let guest = Guest()
        _ = guest.write(0x2000, [0, 81, 0, 0, 0, 0, 0x10, 0])
        #expect(guest.call("SndNewChannel", [0x3000, 5, 0, 0]) == 0)
        let channel = GuestPortCodec.long(guest.read(0x3000, 4)!, 0)
        #expect(guest.call("SndDoImmediate", [channel, 0x2000]) == 0)
        #expect(guest.call("SndChannelStatus", [channel, 24, 0x4000]) == 0)
        #expect(guest.read(0x400C, 1) == [0])
    }
}
