import Graphite
import GraphiteMemory
import GraphiteMixedMode

/// Guest memory for Graphite's descriptor reader: reads only, through a checked closure.
private final class ReadOnlyGuestMemory: GuestMemory {
    let reader: (UInt32, Int) -> [UInt8]?

    init(_ reader: @escaping (UInt32, Int) -> [UInt8]?) { self.reader = reader }

    func read(_ address: UInt32, count: Int) throws(MacError) -> [UInt8] {
        guard let bytes = reader(address, count), bytes.count == count else { throw .memoryAddress }
        return bytes
    }

    func write(_ bytes: [UInt8], at address: UInt32) throws(MacError) { throw .memoryAddress }
}

/// Routine descriptors for PowerPC callbacks. Graphite's Mixed Mode Manager decides the layout and
/// which record and code a universal procedure pointer reaches, as Mac OS 9.2.2 did; this runs
/// only absolute PowerPC transition vectors, so it refuses the rest.
enum GuestRoutineDescriptor {
    static let byteCount = RoutineDescriptor.size(records: 1)
    static let appleEventHandlerProcInfo: UInt32 = 0x00000FE0

    /// What NewRoutineDescriptor makes: one record with the ISA as passed. A 68k routine is made as
    /// asked, though calling it back is unsupported (`resolve` refuses it).
    static func bytes(vector: UInt32, procInfo: UInt32, isa: UInt8 = 1) -> [UInt8] {
        RoutineDescriptor(procedure: vector, procedureInformation: ProcedureInformation(rawValue: procInfo),
                          isa: InstructionSetArchitecture(rawValue: isa)).bytes
    }

    /// The transition vector a callback pointer reaches. A pointer that isn't a descriptor is a
    /// transition vector already, as BlueBox's callers have always passed.
    static func resolve(_ pointer: UInt32, expectedProcInfo: UInt32?,
                        read: (UInt32, Int) -> [UInt8]?) throws(GuestCallbackError) -> UInt32 {
        guard pointer != 0, pointer & 1 == 0 else { throw .invalidVector }
        let invocation: MixedModeInvocation
        do {
            // The memory object never outlives this call.
            invocation = try withoutActuallyEscaping(read) { read throws(MixedModeError) in
                try MixedMode.invocation(of: pointer, in: ReadOnlyGuestMemory(read),
                                         procedureInformation: ProcedureInformation(rawValue: expectedProcInfo ?? 0))
            }
        } catch .descriptor(.memory) {
            throw .invalidVector
        } catch {
            throw .unsupportedRoutineDescriptor
        }
        guard let record = invocation.record else {
            guard pointer & 3 == 0 else { throw .invalidVector }
            return pointer
        }
        guard case .powerPC(let vector) = invocation.target,
              expectedProcInfo == nil || record.procedureInformation.rawValue == expectedProcInfo else {
            throw .unsupportedRoutineDescriptor
        }
        guard vector != 0, vector & 3 == 0 else { throw .invalidVector }
        return vector
    }
}
