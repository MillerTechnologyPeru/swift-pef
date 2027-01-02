import Foundation
import Graphite

/// Input for a run with nobody at the keyboard: what to type and where to click, and when to write the
/// screen to a file, one step on each line.
///
///     wait 20              let the program ask for events that many times first
///     type y=x^2           the keys that type the text, on the U.S. layout
///     key return           one key, by name, character or key code (0x24); command+q holds modifiers
///     click 520 440        the mouse button pressed and let go at a point of the screen (h v)
///     press 100 50         the button pressed, and left down
///     move 200 80          the mouse moved
///     release 200 80       the button let go
///     snapshot shot.ppm    the screen written as a PPM image
///
/// A line that starts with # says nothing. The program gets one step each time it asks for an event with
/// none waiting, and each time a call that follows the mouse waits for it, so a click's release comes
/// while the press is being tracked.
final class GuestInputScript {
    enum Step: Equatable {
        case input([HostInput])
        case wait(Int)
        case snapshot(String)
    }

    struct Problem: Error, CustomStringConvertible {
        let line: Int
        let text: String
        var description: String { "input script line \(line): \(text)" }
    }

    private(set) var steps: [Step]
    /// The screen, for a snapshot: the program's, once it has one.
    var screen: PixelBuffer?
    /// Where a snapshot's file is written; a test keeps the image instead.
    var write: (String, [UInt8]) -> Void = { path, bytes in
        try? Data(bytes).write(to: URL(fileURLWithPath: path))
    }

    var isFinished: Bool { steps.isEmpty }

    private static let modifiers: [String: UInt8] = ["command": 0x37, "shift": 0x38, "option": 0x3A, "control": 0x3B]
    private static let named: [String: UInt8] = [
        "return": 0x24, "tab": 0x30, "space": 0x31, "delete": 0x33, "escape": 0x35, "enter": 0x4C,
        "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,
    ]

    /// The key that types each character on the U.S. layout, and whether shift is held for it.
    private static let keys: [Character: (code: UInt8, shift: Bool)] = {
        var keys: [Character: (code: UInt8, shift: Bool)] = [:]
        // Shifted first, so that a character typed either way is typed without shift.
        for shift in [true, false] {
            for code in (UInt8(0) ..< 0x7F).reversed() where !(0x36 ... 0x3F).contains(code) {
                let text = KeyboardLayout.us.translate(keyCode: UInt16(code), modifiers: shift ? 2 : 0)
                if text.count == 1, let character = text.first { keys[character] = (code, shift) }
            }
        }
        return keys
    }()

    init(_ text: String) throws(Problem) {
        var steps: [Step] = []
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            let rest = parts.count > 1 ? String(parts[1]) : ""
            func problem(_ text: String) -> Problem { Problem(line: index + 1, text: text) }
            func point() throws(Problem) -> Point {
                let numbers = rest.split(separator: " ").compactMap { Int16($0) }
                guard numbers.count == 2 else { throw problem("expected two numbers, h then v") }
                return Point(v: numbers[1], h: numbers[0])
            }
            switch parts[0] {
            case "wait":
                guard let count = Int(rest), count > 0 else { throw problem("expected a count") }
                steps.append(.wait(count))
            case "type":
                for character in rest {
                    guard let key = Self.keys[character] else { throw problem("no key types \(character)") }
                    steps.append(.input(Self.strike(key.code, holding: key.shift ? [0x38] : [])))
                }
            case "key":
                var names = rest.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
                // The key itself may be +.
                if rest.hasSuffix("+") { names = Array(names.dropLast(2)) + ["+"] }
                guard let last = names.last, !last.isEmpty else { throw problem("expected a key") }
                var held: [UInt8] = []
                for name in names.dropLast() {
                    guard let modifier = Self.modifiers[name] else { throw problem("\(name) is not a modifier key") }
                    held.append(modifier)
                }
                if let code = Self.named[last] {
                    steps.append(.input(Self.strike(code, holding: held)))
                } else if last.hasPrefix("0x"), let code = UInt8(last.dropFirst(2), radix: 16) {
                    steps.append(.input(Self.strike(code, holding: held)))
                } else if last.count == 1, let key = Self.keys[last.first!] {
                    steps.append(.input(Self.strike(key.code, holding: held + (key.shift ? [0x38] : []))))
                } else {
                    throw problem("\(last) is not a key")
                }
            case "click":
                let point = try point()
                steps += [.input([.mouseButton(point, down: true)]), .input([.mouseButton(point, down: false)])]
            case "press": steps.append(.input([.mouseButton(try point(), down: true)]))
            case "release": steps.append(.input([.mouseButton(try point(), down: false)]))
            case "move": steps.append(.input([.mouseMoved(try point())]))
            case "snapshot":
                guard !rest.isEmpty else { throw problem("expected a file") }
                steps.append(.snapshot(rest))
            default:
                throw problem("\(parts[0]) is not a step")
            }
        }
        self.steps = steps
    }

    /// A key pressed and let go, with modifier keys held around it.
    private static func strike(_ code: UInt8, holding held: [UInt8]) -> [HostInput] {
        held.map { .key($0, down: true, repeats: false) }
            + [.key(code, down: true, repeats: false), .key(code, down: false, repeats: false)]
            + held.reversed().map { .key($0, down: false, repeats: false) }
    }

    /// The next step's input: nothing while a wait lasts or once the script is over. Snapshots on the way
    /// are written.
    func next() -> [HostInput] {
        while let step = steps.first {
            switch step {
            case .wait(let count):
                if count > 1 { steps[0] = .wait(count - 1) } else { steps.removeFirst() }
                return []
            case .snapshot(let path):
                steps.removeFirst()
                if let screen {
                    write(path, GuestFramebuffer.ppm(UnsafeRawBufferPointer(start: screen.baseAddress,
                                                                           count: GuestQuickDrawGlobals.screenByteCount)))
                }
            case .input(let input):
                steps.removeFirst()
                return input
            }
        }
        return []
    }

    /// For a call that follows the mouse until the button is let go: the next step's input, nil once the
    /// script is over, which ends the wait.
    func nextWhileTracking() -> [HostInput]? {
        return isFinished ? nil : next()
    }
}
