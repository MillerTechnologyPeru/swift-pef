import CMORA
import Graphite
import GraphiteEvents

/// Argument/result marshalling only; the key map, button state and queue belong to Graphite.
enum GraphiteInputImports {
    static func dispatch(_ imported: GuestImport, frame: inout MORAInvocationFrame, input: InputState,
                         events: ClassicEventQueue, writeGuest: ((UInt32, [UInt8]) -> Bool)?) -> Bool {
        guard imported.library == "InterfaceLib",
              imported.symbolClass == .tVector || imported.symbolClass == .code || imported.symbolClass == .glue else {
            return false
        }
        switch imported.symbol {
        case "GetKeys":
            let address = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            guard let writeGuest, writeGuest(address, input.keyMap) else { return false }
        // KeyTranslate(transData, keycode, state): the U.S. layout whatever the data, which has no dead keys
        // to keep in the state.
        case "KeyTranslate":
            let keycode = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[1] }
            frame.returnGPR = KeyboardLayout.us.keyTranslate(UInt16(truncatingIfNeeded: keycode))
        case "Button": frame.returnGPR = input.buttonDown ? 1 : 0
        // Down, and not up since the mouseDown the program was told of.
        case "StillDown", "WaitMouseUp":
            let isDown = input.buttonDown && events.next(mask: 0x0006, remove: false) == nil
            frame.returnGPR = isDown ? 1 : 0
            // WaitMouseUp takes the mouseUp that ends it.
            if !isDown, imported.symbol == "WaitMouseUp" { _ = events.next(mask: 0x0004) }
        default: return false
        }
        return true
    }
}
