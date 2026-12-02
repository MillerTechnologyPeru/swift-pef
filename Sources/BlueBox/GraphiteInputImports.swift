import CMORA
import Graphite
import GraphiteEvents

/// Argument/result marshalling only; the key map and button state belong to Graphite's InputState.
enum GraphiteInputImports {
    static func dispatch(_ imported: GuestImport, frame: inout MORAInvocationFrame, input: InputState,
                         writeGuest: ((UInt32, [UInt8]) -> Bool)?) -> Bool {
        guard imported.library == "InterfaceLib",
              imported.symbolClass == .tVector || imported.symbolClass == .code || imported.symbolClass == .glue else {
            return false
        }
        switch imported.symbol {
        case "GetKeys":
            let address = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            guard let writeGuest, writeGuest(address, input.keyMap) else { return false }
        case "Button": frame.returnGPR = input.buttonDown ? 1 : 0
        case "StillDown": frame.returnGPR = input.buttonDown ? 1 : 0
        default: return false
        }
        return true
    }
}
