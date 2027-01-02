import CMORA
import Graphite
import Testing
@testable import BlueBox

/// RAVE: an engine found by a program, and a draw context worked through the functions in its record.
@Suite struct GuestRAVETests {
    private typealias Guest = GuestControlTests.Guest
    private let library = "QuickDraw\u{FFFD} 3D Accelerator"
    private let vectors: UInt32 = 0x2000_0100

    private func ready() throws -> Guest {
        let guest = try Guest()
        guest.runtime.rave.methodVectors = vectors
        return guest
    }

    private func rave(_ guest: Guest, _ name: String, _ arguments: [UInt32]) -> UInt32 {
        let outcome = guest.serves(name, arguments, library: library)
        #expect(outcome.served, "\(name)")
        return outcome.result
    }

    @discardableResult
    private func method(_ guest: Guest, _ name: String, _ arguments: [UInt32], value: Float = 0) -> MORAInvocationFrame {
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { bytes in
            for (index, argument) in arguments.enumerated() { bytes.storeBytes(of: argument, toByteOffset: index * 4, as: UInt32.self) }
        }
        withUnsafeMutableBytes(of: &frame.fpr) { $0.storeBytes(of: Double(value), as: Double.self) }
        let served = guest.runtime.dispatch(GuestImport(library: GuestRAVE.engineLibrary, symbol: name, symbolClass: .tVector),
                                            frame: &frame, readGuest: guest.read, writeGuest: guest.write)
        #expect(served, "\(name)")
        return frame
    }

    private func longs(_ guest: Guest, _ address: UInt32, _ values: [UInt32]) {
        _ = guest.write(address, values.flatMap { GuestPortCodec.bytes($0) })
    }

    /// TQAVGouraud: x, y, z, invW, r, g, b and a.
    private func vertex(_ guest: Guest, _ address: UInt32, _ x: Float, _ y: Float, red: Float, green: Float = 0) {
        longs(guest, address, [x, y, 0.5, 1, red, green, 0, 1].map(\.bitPattern))
    }

    /// A context of 4 by 4 pixels, one pixel in from the corner of 8 by 8 pixels of 32 bits at 0x1000.
    private func context(_ guest: Guest, flags: UInt32 = 4) -> UInt32 {
        longs(guest, 0x300, [0, 32, 3, 8, 8, 0x1000])
        longs(guest, 0x320, [1, 5, 1, 5])
        _ = guest.write(0x1000, [UInt8](repeating: 0x55, count: 256))
        let engine = rave(guest, "QADeviceGetFirstEngine", [0x300])
        #expect(engine != 0 && rave(guest, "QAEngineCheckDevice", [engine, 0x300]) == 0)
        #expect(rave(guest, "QADrawContextNew", [0x300, 0x320, 0, engine, flags, 0x340]) == 0)
        return guest.long(0x340)
    }

    private func pixel(_ guest: Guest, _ x: Int, _ y: Int) -> UInt32 { guest.long(0x1000 + UInt32(y * 32 + x * 4)) }

    @Test func theLibraryIsToldByWhatIsAroundTheTrademark() {
        #expect(GuestRAVE.serves(library) && GuestImport.providesWeakLibrary(library))
        #expect(!GuestRAVE.serves("QuickDraw\u{FFFD} 3D") && !GuestRAVE.serves("InterfaceLib"))
    }

    @Test func theFunctionsAreImportsOfAProgramThatImportsRAVE() {
        let other = GuestImport(library: "InterfaceLib", symbol: "NewPtr", symbolClass: .tVector)
        let found = GuestImport(library: library, symbol: "QADeviceGetFirstEngine", symbolClass: .tVector)
        #expect(GuestRAVE.engineImports(after: [other]).isEmpty)
        #expect(GuestRAVE.engineImports(after: [other, found]).map(\.symbol) == GuestRAVE.methods)
    }

    @Test func withoutTheFunctionsThereIsNoEngine() throws {
        let guest = try Guest()
        #expect(rave(guest, "QADeviceGetFirstEngine", [0]) == 0)
        #expect(rave(guest, "QADrawContextNew", [0x300, 0x320, 0, 0, 0, 0x340]) != 0)
    }

    @Test func theEngineDescribesItself() throws {
        let guest = try ready()
        let engine = rave(guest, "QADeviceGetFirstEngine", [0])
        #expect(rave(guest, "QADeviceGetNextEngine", [0, engine]) == 0)
        #expect(rave(guest, "QAEngineGestalt", [engine, 5, 0x300]) == 0)
        let length = Int(guest.long(0x300))
        #expect(rave(guest, "QAEngineGestalt", [engine, 6, 0x300]) == 0)
        #expect(guest.read(0x300, length + 1)! == GuestRAVE.engineName + [0])
        #expect(rave(guest, "QAEngineGestalt", [engine, 999, 0x300]) == 1)
        // A device with pixels of a byte isn't drawn to.
        longs(guest, 0x300, [0, 8, 6, 8, 8, 0x1000])
        #expect(rave(guest, "QADeviceGetFirstEngine", [0x300]) == 0)
    }

    @Test func aRecordHoldsTheVectorOfEachFunction() throws {
        let guest = try ready()
        let record = context(guest)
        for index in GuestRAVE.methods.indices {
            #expect(guest.long(record + 8 + UInt32(index * 4)) == vectors + UInt32(index * 8))
        }
    }

    @Test func aFrameIsShownWhereTheContextIs() throws {
        let guest = try ready()
        let record = context(guest)
        // A blue background; the value is in a floating-point register.
        method(guest, "setFloat", [record, 4], value: 1)
        #expect(method(guest, "getFloat", [record, 4]).returnFPR == 1)
        method(guest, "renderStart", [record, 0, 0])
        // A triangle over the top left half.
        vertex(guest, 0x400, 0, 0, red: 1)
        vertex(guest, 0x420, 4, 0, red: 1)
        vertex(guest, 0x440, 0, 4, red: 1)
        method(guest, "drawTriGouraud", [record, 0x400, 0x420, 0x440, 0])
        #expect(pixel(guest, 1, 1) == 0x5555_5555)
        #expect(method(guest, "renderEnd", [record, 0]).returnGPR == 0)
        #expect(pixel(guest, 1, 1) == 0x00FF_0000 && pixel(guest, 4, 4) == 0x0000_00FF)
        // Nothing around it.
        #expect(pixel(guest, 0, 0) == 0x5555_5555 && pixel(guest, 5, 5) == 0x5555_5555)
        #expect(rave(guest, "QADrawContextDelete", [record]) == 0)
        #expect(method(guest, "renderStart", [record, 0, 0]).returnGPR != 0)
    }

    @Test func aMeshAndVerticesAreRead() throws {
        let guest = try ready()
        let record = context(guest)
        for (index, corner) in [(0, 0), (4, 0), (0, 4), (4, 4)].enumerated() {
            vertex(guest, 0x400 + UInt32(index * 32), Float(corner.0), Float(corner.1), red: 0, green: 1)
        }
        method(guest, "renderStart", [record, 0, 0])
        method(guest, "submitVerticesGouraud", [record, 4, 0x400])
        longs(guest, 0x500, [0, 0, 1, 2, 0, 1, 3, 2])
        method(guest, "drawTriMeshGouraud", [record, 2, 0x500])
        method(guest, "renderEnd", [record, 0])
        #expect((1 ..< 5).allSatisfy { pixel(guest, $0, $0) == 0x0000_FF00 })
        // kQAVertexMode_Strip.
        method(guest, "renderStart", [record, 0, 0])
        method(guest, "drawVGouraud", [record, 4, 4, 0x400, 0])
        method(guest, "renderEnd", [record, 0])
        #expect((1 ..< 5).allSatisfy { pixel(guest, $0, $0) == 0x0000_FF00 })
    }

    @Test func aContextOffTheDevicesEdgeIsCut() throws {
        let guest = try ready()
        longs(guest, 0x300, [0, 32, 3, 8, 8, 0x1000])
        longs(guest, 0x320, [0xFFFF_FFFE, 10, 6, 12])
        _ = guest.write(0x0FE0, [UInt8](repeating: 0x55, count: 0x160))
        let engine = rave(guest, "QADeviceGetFirstEngine", [0x300])
        #expect(rave(guest, "QADrawContextNew", [0x300, 0x320, 0, engine, 4, 0x340]) == 0)
        let record = guest.long(0x340)
        method(guest, "renderStart", [record, 0, 0])
        method(guest, "renderEnd", [record, 0])
        #expect(guest.read(0x1000 + 6 * 32, 64)!.allSatisfy { $0 == 0 })
        #expect(guest.read(0x0FE0, 32 + 6 * 32)!.allSatisfy { $0 == 0x55 })
        #expect(guest.read(0x1100, 32)!.allSatisfy { $0 == 0x55 })
    }
}
