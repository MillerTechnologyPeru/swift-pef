import CMORA
import Graphite

/// ThreadsLib, the cooperative Thread Manager, imported weakly but present on every Mac OS 9. BlueBox runs
/// only the application's own thread, so yielding returns at once; making another thread is not supported.
enum GuestThreads {
    static let library = "ThreadsLib"
    /// kApplicationThreadID.
    private static let applicationThread: UInt32 = 2

    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap) -> Bool {
        switch symbol {
        case "YieldToAnyThread":
            frame.returnGPR = 0
        case "GetCurrentThread":
            heap.memory.clearFault()
            do throws(MacError) {
                try heap.memory.write(GuestPortCodec.bytes(applicationThread), at: frame.gpr.0)
                frame.returnGPR = 0
            } catch {
                // A refused access is the runner's fault to report.
                heap.keepMemoryFault()
            }
        default:
            return false
        }
        return true
    }
}
