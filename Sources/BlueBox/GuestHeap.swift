import Graphite
import GraphiteMemory

/// Guest memory for Graphite during one Toolbox dispatch: the runner's checked read and write
/// closures, installed by ToolboxRuntime for the call. The first access they refuse is kept as
/// the call's memory fault.
final class DispatchGuestMemory: GuestMemory {
    var reader: ((UInt32, Int) -> [UInt8]?)?
    var writer: ((UInt32, [UInt8]) -> Bool)?
    private(set) var fault: ToolboxMemoryFault?

    func read(_ address: UInt32, count: Int) throws(MacError) -> [UInt8] {
        guard let bytes = reader?(address, count), bytes.count == count else {
            fault = fault ?? ToolboxMemoryFault(address: address, write: false)
            throw .memoryAddress
        }
        return bytes
    }

    func write(_ bytes: [UInt8], at address: UInt32) throws(MacError) {
        guard writer?(address, bytes) == true else {
            fault = fault ?? ToolboxMemoryFault(address: address, write: true)
            throw .memoryAddress
        }
    }

    func clearFault() { fault = nil }
}

/// The application heap: Graphite's HeapZone, which owns allocation, handles, master pointers,
/// sizes, state bits and MemError, over the guest range the runner commits. This adapter maps its
/// results to Toolbox return values and keeps the first memory fault for the runner.
struct GuestHeap {
    static let address: UInt32 = 0x4000_0000
    static let byteCount: UInt32 = 16 * 1024 * 1024

    let memory: DispatchGuestMemory
    let zone: HeapZone
    private(set) var lastError: Int16 = 0
    private(set) var memoryFault: ToolboxMemoryFault?

    var freeBytes: UInt32 { zone.freeBytes }

    var largestBlock: UInt32 { zone.largestBlock }

    init(capacity: UInt32 = Self.byteCount, memory: DispatchGuestMemory = DispatchGuestMemory()) {
        self.memory = memory
        zone = HeapZone(memory: memory, range: Self.address ..< Self.address + min(capacity, Self.byteCount))
    }

    func handleGeneration(_ handle: UInt32) -> UInt64? {
        zone.handleID(handle).map { UInt64($0.generation) }
    }

    /// Runs a HeapZone call, keeping MemError, and a memory fault if the guest's memory refused it.
    private mutating func run<T>(_ fallback: T,
                                 _ body: (HeapZone, DispatchGuestMemory) throws(MacError) -> T) -> T {
        let (zone, memory) = (zone, memory)
        memory.clearFault()
        do {
            let value = try body(zone, memory)
            lastError = zone.memError
            return value
        } catch {
            lastError = zone.memError == 0 ? Int16(truncatingIfNeeded: error.code) : zone.memError
            if let fault = memory.fault { memoryFault = fault }
            return fallback
        }
    }

    /// The fixed application zone is already committed to its limit.
    mutating func maximizeApplicationZone() { lastError = 0 }

    /// HeapZone makes master pointers as handles need them.
    mutating func moreMasters() { lastError = 0 }

    // HeapZone keeps a block whose clearing faults, which can't happen on a Mac, so BlueBox
    // allocates uncleared, clears through the guest's memory and disposes of the block if that fails.

    mutating func newPointer(size: Int32, clear: Bool) -> UInt32 {
        let pointer = run(0) { zone, _ throws(MacError) in try zone.newPointer(size, clear: false) }
        guard clear, pointer != 0, size > 0 else { return pointer }
        guard run(false, { _, memory throws(MacError) in try memory.zero(pointer, count: Int(size)); return true }) else {
            let fault = memoryFault
            disposePointer(pointer)
            (memoryFault, lastError) = (fault, -110)
            return 0
        }
        return pointer
    }

    mutating func newHandle(size: Int32, clear: Bool) -> UInt32 {
        let handle = run(0) { zone, _ throws(MacError) in try zone.newHandle(size, clear: false) }
        guard clear, handle != 0, size > 0 else { return handle }
        guard run(false, { _, memory throws(MacError) in
            try memory.zero(try memory.load32(handle), count: Int(size))
            return true
        }) else {
            let fault = memoryFault
            disposeHandle(handle)
            (memoryFault, lastError) = (fault, -110)
            return 0
        }
        return handle
    }

    mutating func newEmptyHandle() -> UInt32 {
        run(0) { zone, _ throws(MacError) in try zone.newEmptyHandle() }
    }

    /// A handle holding `bytes`, never left partly written for the guest to see.
    mutating func loadedHandle(bytes: [UInt8]) -> UInt32 {
        guard bytes.count <= Int32.max else { lastError = -108; return 0 }
        let handle = newHandle(size: Int32(bytes.count), clear: false)
        guard handle != 0, !bytes.isEmpty else { return handle }
        let written = run(false) { _, memory throws(MacError) in
            try memory.write(bytes, at: try memory.load32(handle))
            return true
        }
        guard written else {
            let fault = memoryFault
            disposeHandle(handle)
            (memoryFault, lastError) = (fault, -110)
            return 0
        }
        return handle
    }

    mutating func disposePointer(_ pointer: UInt32) {
        run(()) { zone, _ throws(MacError) in try zone.disposePointer(pointer) }
    }

    mutating func disposeHandle(_ handle: UInt32) {
        run(()) { zone, _ throws(MacError) in try zone.disposeHandle(handle) }
    }

    mutating func pointerSize(_ pointer: UInt32) -> Int32 {
        run(0) { zone, _ throws(MacError) in try zone.pointerSize(pointer) }
    }

    mutating func handleSize(_ handle: UInt32) -> Int32 {
        run(0) { zone, _ throws(MacError) in try zone.handleSize(handle) }
    }

    mutating func setHandleSize(_ handle: UInt32, _ size: Int32) {
        run(()) { zone, _ throws(MacError) in try zone.setHandleSize(handle, size) }
    }

    mutating func setPointerSize(_ pointer: UInt32, _ size: Int32) {
        run(()) { zone, _ throws(MacError) in try zone.setPointerSize(pointer, size) }
    }

    mutating func emptyHandle(_ handle: UInt32) {
        run(()) { zone, _ throws(MacError) in try zone.emptyHandle(handle) }
    }

    mutating func reallocateHandle(_ handle: UInt32, _ size: Int32) {
        run(()) { zone, _ throws(MacError) in try zone.reallocateHandle(handle, size) }
    }

    mutating func recoverHandle(_ pointer: UInt32) -> UInt32 {
        run(0) { zone, _ throws(MacError) in try zone.recoverHandle(pointer) }
    }

    /// HGetState. A handle with no block gives the low byte of its error, as on Mac OS 9.2.2.
    mutating func state(_ handle: UInt32) -> UInt8 {
        memory.clearFault()
        do {
            let state = try zone.state(handle)
            lastError = zone.memError
            return state.rawValue
        } catch {
            lastError = zone.memError
            return UInt8(truncatingIfNeeded: error.code)
        }
    }

    mutating func setState(_ handle: UInt32, _ state: UInt8) {
        run(()) { zone, _ throws(MacError) in try zone.setState(handle, HeapZone.State(rawValue: state)) }
    }

    mutating func update(_ handle: UInt32, setting set: HeapZone.State = [], clearing clear: HeapZone.State = []) {
        run(()) { zone, _ throws(MacError) in try zone.update(handle, setting: set, clearing: clear) }
    }

    mutating func compact() -> UInt32 {
        run(0) { zone, _ throws(MacError) in try zone.compact() }
    }

    mutating func purge(needing size: Int32) {
        run(()) { zone, _ throws(MacError) in try zone.purge(needing: size) }
    }
}
