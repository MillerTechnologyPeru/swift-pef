import CMORA
import Graphite

/// InputSprocket for the guest, over Graphite's: elements and devices are tokens.
struct GuestInputSprocket {
    static let library = "InputSprocketLib"
    /// ISpNeed.
    static let needByteCount = 92

    private var manager: InputSprocket?
    private var elements: [UInt32: InputElement] = [:]
    private var devices: [UInt32: InputDevice] = [:]

    /// Serves a call. Nil for one that isn't served; false when guest memory refuses an access, which the
    /// heap keeps for the runner.
    mutating func dispatch(_ name: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                           input: InputState) -> Bool? {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(4)) }
        let manager = self.manager ?? InputSprocket(input: input)
        self.manager = manager
        heap.memory.clearFault()
        do throws(MacError) {
            switch name {
            case "ISpElement_NewVirtualFromNeeds":
                // ISpElement_NewVirtualFromNeeds(count, needs, outElements, flags).
                let made = manager.makeVirtualElements(for: try needs(count: a[0], at: a[1], heap))
                for (index, element) in made.enumerated() {
                    let token = 0x4953_0000 + UInt32(elements.count + 1) * 4
                    elements[token] = element
                    try heap.memory.write(GuestPortCodec.bytes(token), at: a[2] &+ UInt32(index * 4))
                }
            case "ISpInit":
                // ISpInit(count, needs, references, ...).
                var references: [InputElement] = []
                for index in 0 ..< min(a[0], 256) {
                    references.append(try element(try heap.memory.load32(a[2] &+ index * 4)))
                }
                try manager.start(needs: try needs(count: a[0], at: a[1], heap), elements: references)
            case "ISpStop": try manager.stop()
            case "ISpSuspend": try manager.suspend()
            case "ISpResume": try manager.resume()
            case "ISpConfigure": try manager.configure()
            case "ISpDevices_Extract":
                // ISpDevices_Extract(bufferCount, outNeeded, buffer).
                let found = manager.devices()
                try heap.memory.write(GuestPortCodec.bytes(UInt32(found.count)), at: a[1])
                for (index, device) in found.prefix(Int(min(a[0], 64))).enumerated() {
                    let token = 0x4944_0000 + UInt32(index + 1) * 4
                    devices[token] = device
                    try heap.memory.write(GuestPortCodec.bytes(token), at: a[2] &+ UInt32(index * 4))
                }
            case "ISpDevices_Activate", "ISpDevices_Deactivate":
                var listed: [InputDevice] = []
                for index in 0 ..< min(a[0], 64) {
                    if let device = devices[try heap.memory.load32(a[1] &+ index * 4)] { listed.append(device) }
                }
                if name == "ISpDevices_Activate" { manager.activate(listed) } else { manager.deactivate(listed) }
            case "ISpElement_GetSimpleState":
                try heap.memory.write(GuestPortCodec.bytes(manager.simpleState(of: try element(a[0]))), at: a[1])
            default: return nil
            }
            frame.returnGPR = 0
        } catch {
            heap.keepMemoryFault()
            if heap.memoryFault != nil { return false }
            frame.returnGPR = UInt32(bitPattern: error.code)
        }
        return true
    }

    private func element(_ token: UInt32) throws(MacError) -> InputElement {
        guard let element = elements[token] else { throw .parameter }
        return element
    }

    private func needs(count: UInt32, at address: UInt32, _ heap: GuestHeap) throws(MacError) -> [InputNeed] {
        guard count <= 256 else { throw .parameter }
        var needs: [InputNeed] = []
        for index in 0 ..< count {
            let bytes = try heap.memory.read(address &+ index * UInt32(Self.needByteCount), count: Self.needByteCount)
            let name = String(decoding: bytes[1 ..< 1 + min(Int(bytes[0]), 63)], as: UTF8.self)
            needs.append(InputNeed(name: name,
                                   kind: InputElementKind(rawValue: FourCharCode(rawValue: GuestPortCodec.long(bytes, 68))),
                                   label: FourCharCode(rawValue: GuestPortCodec.long(bytes, 72)),
                                   iconSuiteID: Int16(bitPattern: GuestPortCodec.word(bytes, 64)),
                                   playerNumber: bytes[66], group: bytes[67],
                                   flags: GuestPortCodec.long(bytes, 76)))
        }
        return needs
    }
}
