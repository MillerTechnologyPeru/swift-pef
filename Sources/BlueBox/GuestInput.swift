import Graphite
import GraphiteEvents

/// What a host's mouse and keyboard did. Points are the guest's global ones, and keys classic virtual
/// key codes.
enum HostInput: Equatable {
    case mouseMoved(Point)
    case mouseButton(Point, down: Bool)
    /// `repeats` is a key held down sending itself again.
    case key(UInt8, down: Bool, repeats: Bool)
    /// Whether caps lock is on, which is a state of the keyboard and not a key held.
    case capsLock(Bool)
}

extension ToolboxRuntime {
    /// Keeps the mouse and key state, and queues the events a program is told: mouseDown, mouseUp, keyDown
    /// and autoKey. keyUp isn't queued, as the system event mask a program starts with leaves it out.
    mutating func receive(_ event: HostInput) {
        switch event {
        case .mouseMoved(let point):
            input.mouse = point
        case .mouseButton(let point, let down):
            input.mouse = point
            guard down != input.buttonDown else { return }
            input.buttons = down ? 1 : 0
            post(down ? 1 : 2, message: 0)
        case .key(let code, let down, let repeats):
            input.setKey(code, down: down)
            guard down else { return }
            // Modifiers type nothing, and so make no event.
            let text = KeyboardLayout.us.translate(keyCode: UInt16(code), modifiers: UInt32(eventModifiers >> 8))
            guard let character = text.first, let byte = MacRoman.byte(character) else { return }
            post(repeats ? 5 : 3, message: UInt32(code) << 8 | UInt32(byte))
        case .capsLock(let isOn):
            input.setKey(0x39, down: isOn)
        }
    }

    /// An event record's modifiers as they are now: the modifier keys, and btnState, set while the mouse
    /// button is up.
    var eventModifiers: UInt16 {
        // cmdKey, shiftKey, alphaLock, optionKey and controlKey, by their key codes.
        let keys: [(UInt8, UInt16)] = [(0x37, 0x100), (0x38, 0x200), (0x39, 0x400), (0x3A, 0x800), (0x3B, 0x1000)]
        return keys.reduce(input.buttonDown ? 0 : 0x80) { input.isKeyDown($1.0) ? $0 | $1.1 : $0 }
    }

    private mutating func post(_ what: UInt16, message: UInt32) {
        events.post(ClassicEvent(what: what, message: message, when: ticks(), location: input.mouse,
                                 modifiers: eventModifiers))
    }
}

/// The classic key codes of a USB keyboard's keys, by the usage numbers SDL calls scancodes. The right
/// modifier keys are given as the left ones, and the GUI key is the command key.
enum HostKeys {
    static func keyCode(scancode: Int) -> UInt8? {
        switch scancode {
        case 4 ... 29:  // a to z
            return [0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26, 0x28, 0x25, 0x2E, 0x2D, 0x1F,
                    0x23, 0x0C, 0x0F, 0x01, 0x11, 0x20, 0x09, 0x0D, 0x07, 0x10, 0x06][scancode - 4]
        case 30 ... 39:  // 1 to 9, then 0
            return [0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D][scancode - 30]
        // Return, escape, delete, tab, space and the punctuation keys.
        case 40 ... 56:
            return [0x24, 0x35, 0x33, 0x30, 0x31, 0x1B, 0x18, 0x21, 0x1E, 0x2A, 0x2A, 0x29, 0x27, 0x32, 0x2B,
                    0x2F, 0x2C][scancode - 40]
        case 58 ... 69:  // F1 to F12
            return [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F][scancode - 58]
        // Insert as help, home, page up, forward delete, end, page down and the arrows.
        case 73 ... 82:
            return [0x72, 0x73, 0x74, 0x75, 0x77, 0x79, 0x7C, 0x7B, 0x7D, 0x7E][scancode - 73]
        // The keypad: num lock as clear, / * - + enter, 1 to 9, 0 and the point.
        case 83 ... 99:
            return [0x47, 0x4B, 0x43, 0x4E, 0x45, 0x4C, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C,
                    0x52, 0x41][scancode - 83]
        case 100: return 0x0A
        case 224, 228: return 0x3B
        case 225, 229: return 0x38
        case 226, 230: return 0x3A
        case 227, 231: return 0x37
        default: return nil
        }
    }

    /// The U.S. layout as a 'KCHR' resource: a version, the table each combination of modifiers uses (by an
    /// event's modifier byte), the tables of the characters each key code types, and no dead keys. The
    /// tables are plain, shifted and caps lock's; command, option and control change nothing.
    static var keyboardResource: [UInt8] {
        let tableOf = (0 ..< 256).map { (modifiers: Int) -> UInt8 in
            modifiers & 0x02 != 0 ? 1 : modifiers & 0x04 != 0 ? 2 : 0
        }
        let tables = [0x0000, 0x0200, 0x0400].flatMap { modifiers in
            (0 ..< 128).map { UInt8(truncatingIfNeeded: KeyboardLayout.us.keyTranslate(UInt16(modifiers | $0))) }
        }
        return [0, 0] + tableOf + [0, 3] + tables + [0, 0]
    }

    /// What an SDL_Event says happened, if it is the mouse's or the keyboard's. `origin` is where the
    /// window's top left corner is on the guest's screen.
    static func input(sdlEvent event: UnsafeRawBufferPointer, origin: Point) -> [HostInput] {
        func word(_ offset: Int) -> Int32 { event.loadUnaligned(fromByteOffset: offset, as: Int32.self) }
        func point() -> Point {
            Point(v: Int16(clamping: Int(word(24)) + Int(origin.v)), h: Int16(clamping: Int(word(20)) + Int(origin.h)))
        }
        switch event.loadUnaligned(as: UInt32.self) {
        case 0x400:  // SDL_MOUSEMOTION
            return [.mouseMoved(point())]
        case 0x401, 0x402:  // SDL_MOUSEBUTTONDOWN and UP; button 1 is the left one.
            guard event[16] == 1 else { return [] }
            return [.mouseButton(point(), down: event[17] != 0)]
        case 0x300, 0x301:  // SDL_KEYDOWN and UP, with the keysym's scancode at 16 and modifiers at 24.
            let capsLock = event.loadUnaligned(fromByteOffset: 24, as: UInt16.self) & 0x2000 != 0
            guard let code = keyCode(scancode: Int(word(16))) else { return [.capsLock(capsLock)] }
            return [.capsLock(capsLock), .key(code, down: event[12] != 0, repeats: event[13] != 0)]
        default:
            return []
        }
    }
}
