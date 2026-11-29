import CMORA
import Graphite

/// Argument/result marshalling only; clock values and preferences belong to Graphite.
enum GraphiteClockImports {
    static func dispatch(_ imported: GuestImport, frame: inout MORAInvocationFrame,
                         ticks: () -> UInt32 = { SystemClock.ticks }) -> Bool {
        guard imported.library == "InterfaceLib",
              imported.symbolClass == .tVector || imported.symbolClass == .code || imported.symbolClass == .glue else {
            return false
        }
        switch imported.symbol {
        case "TickCount": frame.returnGPR = ticks()
        case "GetDblTime": frame.returnGPR = SystemClock.doubleClickTicks
        case "GetCaretTime": frame.returnGPR = SystemClock.caretBlinkTicks
        default: return false
        }
        return true
    }
}
