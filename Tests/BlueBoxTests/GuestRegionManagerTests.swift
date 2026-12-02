import CMORA
import Graphite
import Testing
@testable import BlueBox

@Suite struct GuestRegionManagerTests {
    private final class Guest {
        var bytes = [UInt8](repeating: 0, count: 4096)
        var heap: GuestHeap

        init() {
            heap = GuestHeap(capacity: 4096)
            heap.memory.reader = { [unowned self] address, count in
                let offset = Int(address) - Int(GuestHeap.address)
                guard offset >= 0, offset + count <= bytes.count else { return nil }
                return Array(bytes[offset ..< offset + count])
            }
            heap.memory.writer = { [unowned self] address, data in
                let offset = Int(address) - Int(GuestHeap.address)
                guard offset >= 0, offset + data.count <= bytes.count else { return false }
                bytes.replaceSubrange(offset ..< offset + data.count, with: data)
                return true
            }
        }

        var port: Port?

        @discardableResult func call(_ name: String, _ arguments: UInt32...) -> UInt32 {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { raw in
                let registers = raw.bindMemory(to: UInt32.self)
                for (index, value) in arguments.enumerated() { registers[index] = value }
            }
            #expect(GuestRegionManager.dispatch(name, frame: &frame, heap: &heap, port: port), "\(name)")
            return frame.returnGPR
        }

        func putRect(_ values: [UInt16]) -> UInt32 {
            let pointer = heap.newPointer(size: 8, clear: false)
            let data = values.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
            heap.memory.writer?(pointer, data)
            return pointer
        }
    }

    @Test func setAlgebraOverGuestHandles() {
        let guest = Guest()
        let (a, b, c) = (guest.call("NewRgn"), guest.call("NewRgn"), guest.call("NewRgn"))
        #expect(a != 0 && guest.call("EmptyRgn", a) == 1)
        guest.call("SetRectRgn", a, 0, 0, 10, 10)
        guest.call("SetRectRgn", b, 5, 5, 15, 15)
        #expect(guest.call("EmptyRgn", a) == 0)
        guest.call("SectRgn", a, b, c)
        #expect(guest.call("PtInRgn", 6 << 16 | 6, c) == 1)
        #expect(guest.call("PtInRgn", 2 << 16 | 2, c) == 0)
        guest.call("UnionRgn", a, b, c)
        #expect(guest.call("PtInRgn", 12 << 16 | 12, c) == 1)
        guest.call("DiffRgn", a, b, c)
        #expect(guest.call("PtInRgn", 6 << 16 | 6, c) == 0)
        guest.call("CopyRgn", a, c)
        #expect(guest.call("EqualRgn", a, c) == 1)
        guest.call("OffsetRgn", c, 20, 0)
        #expect(guest.call("EqualRgn", a, c) == 0)
        let rect = guest.putRect([0, 0, 3, 3])
        #expect(guest.call("RectInRgn", rect, a) == 1)
        guest.call("RectRgn", c, rect)
        guest.call("SetRectRgn", c, 8, 8, 2, 2)
        #expect(guest.call("EmptyRgn", c) == 1)
        guest.call("DisposeRgn", a)
        #expect(guest.heap.memoryFault == nil)
    }

    @Test func openAndCloseRegionRecordFramedShapes() throws {
        let guest = Guest()
        let world = try GraphicsWorld(bounds: Rect(top: 0, left: 0, bottom: 16, right: 32), depth: 1)
        guest.port = world.port
        let rgn = guest.call("NewRgn")
        guest.call("OpenRgn")
        world.port.perform(.frame, rect: Rect(top: 2, left: 2, bottom: 6, right: 6))
        guest.call("CloseRgn", rgn)
        #expect(guest.call("PtInRgn", 3 << 16 | 3, rgn) == 1)
        #expect(guest.call("PtInRgn", 8 << 16 | 8, rgn) == 0)
        // Mac OS 9.2.2: CloseRgn with none open gave an empty region.
        guest.call("CloseRgn", rgn)
        #expect(guest.call("EmptyRgn", rgn) == 1)
        // With no current port there is nothing to record in.
        guest.port = nil
        guest.call("OpenRgn")
        guest.call("CloseRgn", rgn)
        #expect(guest.call("EmptyRgn", rgn) == 1)
    }

    @Test func unservedSymbolsAreLeftAlone() {
        var heap = GuestHeap(capacity: 4096)
        var frame = MORAInvocationFrame()
        #expect(!GuestRegionManager.dispatch("NewWindow", frame: &frame, heap: &heap))
    }
}
