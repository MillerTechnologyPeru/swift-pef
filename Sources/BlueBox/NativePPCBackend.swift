import CMORA

struct NativePPCResult {
    let status: MORAStatus
    let unsupportedImport: UInt32?
}

/// Owns the Swift callback for one synchronous CMORA entry. This is ABI transport only.
private final class NativeDispatchContext {
    let dispatch: (UInt32, inout MORAInvocationFrame) -> Bool
    var unsupportedImport: UInt32?

    init(dispatch: @escaping (UInt32, inout MORAInvocationFrame) -> Bool) {
        self.dispatch = dispatch
    }

    func invoke(_ index: UInt32, frame: inout MORAInvocationFrame) {
        guard dispatch(index, &frame) else {
            unsupportedImport = index
            // The assembly observes this flag after this Swift invocation returns normally.
            _ = mora_request_stop()
            return
        }
    }
}

private let nativeImportDispatch: MORADispatchFunction = { index, frame, opaque in
    guard let frame, let opaque else { return }
    let context = Unmanaged<NativeDispatchContext>.fromOpaque(opaque).takeUnretainedValue()
    context.invoke(index, frame: &frame.pointee)
}

enum NativePPCBackend {
    /// Calls a checked TVector or the supported absolute PowerPC Mixed Mode descriptor.
    /// The memory owner must register actual native addresses and retain all borrowed regions.
    static func callVector(at address: UInt32, arguments: [UInt32],
                           frame: inout MORAInvocationFrame, in memory: NativeGuestMemory,
                           expectedProcInfo: UInt32? = nil,
                           dispatchImport: @escaping (UInt32, inout MORAInvocationFrame) -> Bool
    ) throws(GuestCallbackError) -> NativePPCResult {
        guard arguments.count <= 8 else { throw .tooManyArguments }
        let address = try GuestRoutineDescriptor.resolve(address, expectedProcInfo: expectedProcInfo,
                                                         read: { memory.read(at: $0, count: $1) })
        guard let bytes = memory.read(at: address, count: 8) else { throw .invalidVector }
        let code = GuestAppleEventDescriptors.word(bytes, 0)
        let toc = GuestAppleEventDescriptors.word(bytes, 4)
        guard code != 0, memory.containsExecutableCode(at: code) else { throw .invalidVector }
        frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { bytes in
            let registers = bytes.bindMemory(to: UInt32.self)
            for (index, argument) in arguments.enumerated() { registers[index] = argument }
        }
        return withExtendedLifetime(memory) {
            call(vector: MORATVector(codeAddress: code, tocAddress: toc), frame: &frame,
                 dispatchImport: dispatchImport)
        }
    }

    /// Resolves image imports and retains their mappings while the owner dispatches API calls.
    static func call(image: NativePEFImage, entry: BlueBoxEntry, frame: inout MORAInvocationFrame,
                     additionalRegions: [NativeMemoryRegion] = [],
                     dispatchImport: @escaping (GuestImport, inout MORAInvocationFrame, NativeGuestMemory) -> Bool
    ) throws -> NativePPCResult {
        let vector = try image.transitionVector(for: entry)
        let memory = try image.memoryAccess(additionalRegions: additionalRegions)
        return call(vector: vector, frame: &frame) { index, frame in
            guard UInt64(index) < UInt64(image.imports.count) else { return false }
            return dispatchImport(image.imports[Int(index)], &frame, memory)
        }
    }

    /// The image and all memory referenced by arguments must outlive this synchronous call.
    /// Native execution has no instruction budget or memory-fault containment.
    static func call(vector: MORATVector, frame: inout MORAInvocationFrame,
                     dispatchImport: @escaping (UInt32, inout MORAInvocationFrame) -> Bool) -> NativePPCResult {
        let context = NativeDispatchContext(dispatch: dispatchImport)
        var vector = vector
        let status = mora_call(&vector, &frame, nativeImportDispatch,
                               Unmanaged.passUnretained(context).toOpaque())
        return withExtendedLifetime(context) {
            NativePPCResult(status: status, unsupportedImport: context.unsupportedImport)
        }
    }
}
