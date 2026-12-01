import CMORA
import Testing
@testable import BlueBox

@Suite struct NativePEFRunnerTests {
    @Test func initializationPrecedesMainWithFreshArgumentRegisters() throws {
        var phases: [BlueBoxEntry] = []
        let report = NativePEFRunner.execute(entry: .main, hasInitializer: true,
                                             contextAddress: 0x12340000) { phase, frame in
            phases.append(phase)
            let first = withUnsafeBytes(of: frame.gpr) { $0.load(as: UInt32.self) }
            #expect(first == (phase == .initialize ? 0x12340000 : 0))
            frame.returnGPR = phase == .initialize ? 0 : 42
            frame.returnFPR = 2.5
            return NativePPCResult(status: MORA_STATUS_SUCCESS, unsupportedImport: nil)
        }
        #expect(phases == [.initialize, .main])
        #expect(report.entry == .main)
        #expect(report.r3 == 42)
        #expect(report.f1 == 2.5)
        #expect(report.initializationError == nil)
    }

    @Test func initializationErrorPreventsMain() {
        var phases: [BlueBoxEntry] = []
        let report = NativePEFRunner.execute(entry: .main, hasInitializer: true,
                                             contextAddress: 0x1000) { phase, frame in
            phases.append(phase)
            frame.returnGPR = UInt32(bitPattern: -50)
            return NativePPCResult(status: MORA_STATUS_SUCCESS, unsupportedImport: nil)
        }
        #expect(phases == [.initialize])
        #expect(report.initializationError == -50)
        #expect(report.entry == .initialize)
    }

    @Test func stoppedInitializationPreventsMainWithoutInventingAnOSErr() {
        var count = 0
        let report = NativePEFRunner.execute(entry: .main, hasInitializer: true,
                                             contextAddress: 0x1000) { _, frame in
            count += 1
            frame.returnGPR = 123
            return NativePPCResult(status: MORA_STATUS_STOPPED, unsupportedImport: 7)
        }
        #expect(count == 1)
        #expect(report.call.unsupportedImport == 7)
        #expect(report.call.status == MORA_STATUS_STOPPED)
        #expect(report.initializationError == nil)
    }

    @Test func explicitEntriesDoNotRunExtraInitialization() {
        for entry in [BlueBoxEntry.initialize, .terminate, .main] {
            var phases: [BlueBoxEntry] = []
            _ = NativePEFRunner.execute(entry: entry, hasInitializer: entry != .main,
                                         contextAddress: 0x1000) { phase, _ in
                phases.append(phase)
                return NativePPCResult(status: MORA_STATUS_SUCCESS, unsupportedImport: nil)
            }
            #expect(phases == [entry])
        }
    }

    @Test func contextUsesCallerSuppliedStorageAddresses() {
        let bytes = GuestFragmentContext.bytes(containerLength: 123, application: nil,
                                                address: 0x10000, containerAddress: 0x20000)
        bytes.withUnsafeBytes { bytes in
            #expect(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 16, as: UInt32.self)) == 0x20000)
            #expect(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 20, as: UInt32.self)) == 123)
            #expect(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 28, as: UInt32.self)) == 0x10090)
        }
    }
}
