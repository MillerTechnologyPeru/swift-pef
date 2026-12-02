import CMORA

struct NativeFragmentReport {
    let entry: BlueBoxEntry
    let call: NativePPCResult
    let r3: UInt32
    let f1: Double
    let initializationError: Int16?
}

/// Native fragment lifecycle and ABI transport. The owner supplies all imported API behavior.
enum NativePEFRunner {
    static func run(bytes: UnsafeRawBufferPointer, application: GuestFile? = nil,
                    entry: BlueBoxEntry = .main,
                    resolveData: (GuestImport) -> UInt32? = { _ in nil },
                    additionalRegions: [NativeMemoryRegion] = [],
                    prepared: (NativePEFImage) -> Void = { _ in },
                    dispatchImport: @escaping (GuestImport, inout MORAInvocationFrame, NativeGuestMemory) -> Bool
    ) throws -> NativeFragmentReport {
        let image = try NativePEFImage(bytes: bytes, resolveData: resolveData)
        // Reject an absent selected entry before entering an initializer with side effects.
        _ = try image.transitionVector(for: entry)
        prepared(image)
        let context = try NativeLaunchContext(bytes: bytes, application: application)
        return try withExtendedLifetime(context) {
            try execute(entry: entry, hasInitializer: image.entries.initialize != nil,
                        contextAddress: context.address) { phase, frame in
                try NativePPCBackend.call(image: image, entry: phase, frame: &frame,
                                          additionalRegions: context.regions + additionalRegions,
                                          dispatchImport: dispatchImport)
            }
        }
    }

    /// Kept independent of native entry so lifecycle ordering can also be verified on host builds.
    static func execute(entry: BlueBoxEntry, hasInitializer: Bool, contextAddress: UInt32,
                        invoke: (BlueBoxEntry, inout MORAInvocationFrame) throws -> NativePPCResult
    ) rethrows -> NativeFragmentReport {
        func call(_ phase: BlueBoxEntry) throws -> NativeFragmentReport {
            var frame = MORAInvocationFrame()
            if phase == .initialize {
                withUnsafeMutableBytes(of: &frame.gpr) { $0.storeBytes(of: contextAddress, as: UInt32.self) }
            }
            let result = try invoke(phase, &frame)
            let error = phase == .initialize && result.status == MORA_STATUS_SUCCESS
                ? Int16(truncatingIfNeeded: frame.returnGPR) : 0
            return NativeFragmentReport(entry: phase, call: result, r3: frame.returnGPR,
                                         f1: frame.returnFPR, initializationError: error == 0 ? nil : error)
        }
        if entry == .main, hasInitializer {
            let initialized = try call(.initialize)
            guard initialized.call.status == MORA_STATUS_SUCCESS,
                  initialized.initializationError == nil else { return initialized }
        }
        return try call(entry)
    }
}
