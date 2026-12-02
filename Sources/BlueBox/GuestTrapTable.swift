/// The addresses GetOSTrapAddress and GetToolTrapAddress hand out. Each trap BlueBox knows has an address
/// of its own, in a range of the guest's address space nothing else uses and nothing is ever run from; the
/// rest all share _Unimplemented's, as a trap that nothing has patched into the table does on a Mac.
struct GuestTrapTable {

    struct Trap {
        var name: String
        var address: UInt32
        /// Whether BlueBox can run it when a guest calls its address (CallOSTrapUniversalProc).
        var isServed: Bool
    }

    /// Where the addresses are: _Unimplemented's first, then eight bytes a trap.
    static let base: UInt32 = 0xf0ff_0000
    static var unimplementedAddress: UInt32 { base }

    private(set) var traps: [Trap] = []
    private var osTraps: [UInt16: Int] = [:]
    private var toolboxTraps: [UInt16: Int] = [:]
    /// What the guest has patched in with SetOSTrapAddress and its kin, by trap number.
    private var osPatches: [UInt16: UInt32] = [:]
    private var toolboxPatches: [UInt16: UInt32] = [:]

    /// The traps BlueBox answers for. An OS trap is told by the low byte of its number (the bits
    /// above it are flags for the dispatcher), a Toolbox trap by the low ten bits.
    init() {
        // _HWPriv is how a guest asks for cache flushes and the like; there is no cache to flush.
        register("HWPriv", os: 0xa198, served: true)
        register("PostEvent", os: 0xa02f, served: false)
    }

    private mutating func register(_ name: String, os word: UInt16, served: Bool) {
        osTraps[word & 0xff] = add(name, served: served)
    }

    private mutating func register(_ name: String, toolbox word: UInt16, served: Bool) {
        toolboxTraps[word & 0x3ff] = add(name, served: served)
    }

    private mutating func add(_ name: String, served: Bool) -> Int {
        traps.append(Trap(name: name, address: Self.base + 8 * UInt32(traps.count + 1), isServed: served))
        return traps.count - 1
    }

    /// The trap's address, or _Unimplemented's when it isn't one BlueBox knows.
    func address(of number: UInt16, toolbox: Bool) -> UInt32 {
        if let patch = toolbox ? toolboxPatches[number & 0x3ff] : osPatches[number & 0xff] { return patch }
        // _Unimplemented (0xA89F) is the trap everything not in the table is at.
        let index = toolbox ? toolboxTraps[number & 0x3ff] : osTraps[number & 0xff]
        return index.map { traps[$0].address } ?? Self.unimplementedAddress
    }

    /// SetOSTrapAddress and SetToolTrapAddress: the trap is at the guest's address from now on.
    mutating func patch(_ number: UInt16, toolbox: Bool, to address: UInt32) {
        if toolbox { toolboxPatches[number & 0x3ff] = address } else { osPatches[number & 0xff] = address }
    }

    /// The trap an address was handed out for.
    func trap(at address: UInt32) -> Trap? {
        traps.first { $0.address == address }
    }
}
