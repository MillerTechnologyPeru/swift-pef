import Graphite

/// A RAVE draw context that draws nothing, for a program that sets its state through the context QuickDraw
/// 3D hands out: every one of its functions returns kQANoErr.
struct GuestRAVE {
    /// Where the runner puts the function that returns 0.
    static let nullFunctionAddress: UInt32 = 0x2800_0000

    private var made: (context: UInt32, engine: UInt32)?
    /// The words of a TQADrawContext after its private pointer and version, all of them functions.
    private static let functionCount = 40

    /// The draw context and its engine.
    mutating func context(_ heap: inout GuestHeap) throws(MacError) -> (context: UInt32, engine: UInt32) {
        if let made { return made }
        let context = heap.newPointer(size: Int32(8 + Self.functionCount * 4), clear: true)
        let engine = heap.newPointer(size: 4, clear: true)
        guard context != 0, engine != 0 else { throw .memoryFull }
        for index in 0 ..< Self.functionCount {
            // The transition vector follows the function's two instructions.
            try heap.memory.write(GuestPortCodec.bytes(Self.nullFunctionAddress + 8),
                                  at: context &+ UInt32(8 + index * 4))
        }
        made = (context, engine)
        return (context, engine)
    }
}
