import PPC32Core

enum PPCExecutionStop: Equatable {
    case alertPending
    case returned
    case exited
    case initializationFailed(Int16)
    case instructionLimit
    case unsupportedImport(UInt32)
    case unsupportedRoutineDescriptor(UInt32)
    case illegalInstruction(UInt32)
    case invalidInstructionAddress
    case memoryFault(address: UInt32, write: Bool)
}

struct PPCExecutionReport {
    let result: PPC32StepResult
    var stop: PPCExecutionStop
    let pc: UInt32
    let lr: UInt32
    let stackPointer: UInt32
    let toc: UInt32
    let r3: UInt32
    let f1: Double
    /// Instructions attempted, including an instruction which faults or is unsupported.
    let instructions: UInt64
}

/// Shared across the outer invocation and its callbacks, including synthetic trap steps.
final class GuestInstructionBudget {
    var remaining: Int
    init(_ limit: Int) { remaining = max(0, limit) }
}

struct GuestPPCInvocation {
    let vector: UInt32
    let arguments: [UInt32]
    var procInfo: UInt32? = nil
    /// The result's size in bytes (0, 1, 2 or 4) when the caller's procInfo gave it; nil is an AppleEvent handler's OSErr.
    var resultSize: UInt8? = nil

    /// What the caller gets back in r3 when the routine returns this.
    func result(_ r3: UInt32) -> UInt32 {
        switch resultSize {
        case nil: UInt32(bitPattern: Int32(Int16(truncatingIfNeeded: r3))) // A signed 16-bit OSErr.
        case 1: r3 & 0xFF
        case 2: r3 & 0xFFFF
        case 4: r3
        default: 0
        }
    }
}

enum GuestCallbackError: Error, Equatable {
    case invalidVector
    case invalidStack
    case tooManyArguments
    case unsupportedRoutineDescriptor
}
