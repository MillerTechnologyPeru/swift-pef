import CMORA
import Graphite

/// What a control's definition is asked: drawCntl, testCntl and initCntl.
enum ControlDefinitionMessage: UInt32 {
    case draw = 0
    case test = 1
    case initialize = 3
}

/// A FindControl that is waiting for a definition's answer about one control, with those still to ask.
struct ControlSearch {
    let point: UInt32
    let control: UInt32
    let rest: [UInt32]
    let destination: UInt32
}

/// A TrackControl of a control whose definition is the program's, by what the definition was last asked:
/// which part the press is on, to draw that part held, and which part the mouse was let go on.
enum DefinitionTracking {
    case pressed(control: UInt32)
    case held(control: UInt32, part: UInt32)
    case released(control: UInt32, part: UInt32)
}

/// Controls whose definition the program brings itself. A PowerPC program's 'CDEF' is a short 68k stub,
/// `movea.l 4(pc),a0; jmp (a0)`, then the routine to jump to, which the program writes there once it has
/// made a routine descriptor for its own code. That routine is called as the Control Manager called the
/// definition: (varCode, theControl, message, param), answering a long. A definition of 68k code isn't called.
///
/// dispCntl, calcCRgns, posCntl, thumbCntl, dragCntl and autoTrack aren't sent.
extension ToolboxRuntime {
    private static let stub: [UInt8] = [0x20, 0x7A, 0x00, 0x04, 0x4E, 0xD0]

    /// The transition vector of a control's definition, nil for a standard control and for a definition
    /// that isn't such a stub or has no PowerPC routine in it yet.
    func definitionRoutine(of control: UInt32) -> UInt32? {
        guard controls.customDefinition(of: control) != nil,
              let record = controls.record(of: control, heap), record.definitionProc != 0,
              let pointer = try? heap.memory.load32(record.definitionProc), pointer != 0,
              let bytes = try? heap.memory.read(pointer, count: 10),
              Array(bytes[0 ..< 6]) == Self.stub else { return nil }
        let memory = heap.memory
        return try? GuestRoutineDescriptor.resolve(GuestPortCodec.long(bytes, 6), expectedProcInfo: nil,
                                                   read: { try? memory.read($0, count: $1) })
    }

    private func definitionCall(_ control: UInt32, _ message: ControlDefinitionMessage,
                                _ parameter: UInt32 = 0) -> GuestPPCInvocation? {
        guard let routine = definitionRoutine(of: control), let variant = controls.variant(of: control) else { return nil }
        return GuestPPCInvocation(vector: routine,
                                  arguments: [UInt32(UInt16(bitPattern: variant)), control, message.rawValue, parameter],
                                  resultSize: 4)
    }

    /// Runs definition calls one after another; the call that asked for them then returns `result`.
    mutating func run(_ calls: [GuestPPCInvocation], result: UInt32) {
        guard let first = calls.first else { return }
        pendingAppleEventCallback = first
        callbacks.append(.controlDefinitions(rest: Array(calls.dropFirst()), result: result))
    }

    /// A drawCntl for a control that shows.
    private func drawCall(_ control: UInt32) -> GuestPPCInvocation? {
        guard controls.record(of: control, heap)?.isVisible == true else { return nil }
        return definitionCall(control, .draw)
    }

    /// After a Control Manager call is served: what the program's own definitions are to be told of it.
    mutating func askDefinitions(after symbol: String, frame: inout MORAInvocationFrame) {
        let first = frame.gpr.0
        var calls: [GuestPPCInvocation?] = []
        switch symbol {
        case "NewControl", "GetNewControl":
            let control = frame.returnGPR
            guard control != 0, let id = controls.customDefinition(of: control) else { return }
            // The record names the definition's resource, the handle the program has of it too.
            let handle = definitionHandle(id)
            if handle != 0 { controls.setDefinition(handle, of: control, &heap) }
            calls = [definitionCall(control, .initialize), drawCall(control)]
        case "Draw1Control", "ShowControl", "HiliteControl", "SetControlValue", "SetControlMinimum",
             "SetControlMaximum", "SetControlTitle", "MoveControl", "SizeControl":
            calls = [drawCall(first)]
        case "DrawControls", "UpdateControls":
            // The oldest first, as the standard ones are drawn.
            calls = controls.handles(of: first, heap).reversed().map { drawCall($0) }
        case "TestControl":
            // The definition says which part a point is on, for a control that shows and isn't dimmed.
            guard let record = controls.record(of: first, heap), record.isVisible, record.hilite != 255,
                  let call = definitionCall(first, .test, frame.gpr.1) else { return }
            pendingAppleEventCallback = call
            callbacks.append(.universalProc)
            return
        default:
            return
        }
        run(calls.compactMap { $0 }, result: frame.returnGPR)
    }

    /// FindControl(thePoint, theWindow, theControl *): the window's first control, from the newest, with a
    /// part at the point, which is passed by value with v high; NIL and no part where there is none.
    /// Returns false for a window this didn't make.
    mutating func findControl(frame: inout MORAInvocationFrame) -> Bool {
        let (point, window, destination) = (frame.gpr.0, frame.gpr.1, frame.gpr.2)
        guard windows?.contains(window) == true else { return false }
        frame.returnGPR = find(point, in: controls.handles(of: window, heap), destination) ?? 0
        return true
    }

    /// The part, once it is known; nil while a definition is asked.
    private mutating func find(_ point: UInt32, in handles: [UInt32], _ destination: UInt32) -> UInt32? {
        let where_ = Point(v: Int16(truncatingIfNeeded: point >> 16), h: Int16(truncatingIfNeeded: point))
        for (index, control) in handles.enumerated() {
            guard let record = controls.record(of: control, heap) else { continue }
            if record.isVisible, record.hilite != 255, record.bounds.contains(where_),
               let call = definitionCall(control, .test, point) {
                pendingAppleEventCallback = call
                callbacks.append(.findControl(ControlSearch(point: point, control: control,
                                                            rest: Array(handles[(index + 1)...]),
                                                            destination: destination)))
                return nil
            }
            let part = controls.part(at: where_, of: record)
            if part != .none {
                try? heap.memory.write(GuestPortCodec.bytes(control as UInt32), at: destination)
                return UInt32(part.rawValue)
            }
        }
        try? heap.memory.write(GuestPortCodec.bytes(0 as UInt32), at: destination)
        return 0
    }

    /// A definition's answer for one control of a search: that control if the point is on a part of it,
    /// else the search goes on. nil while another definition is asked.
    mutating func continueSearch(_ search: ControlSearch, answer: UInt32) -> UInt32? {
        let part = answer & 0xFFFF
        guard part == 0 else {
            try? heap.memory.write(GuestPortCodec.bytes(search.control as UInt32), at: search.destination)
            return part
        }
        return find(search.point, in: search.rest, search.destination)
    }

    /// TrackControl for a control of the program's own definition: the definition says which part the
    /// press is on, the part is drawn held until the button is up, and the part is the answer if the
    /// mouse is still on it then. Returns false where there is no such definition to ask.
    mutating func trackDefinition(frame: inout MORAInvocationFrame) -> Bool {
        let (control, point) = (frame.gpr.0, frame.gpr.1)
        guard let record = controls.record(of: control, heap), let call = definitionCall(control, .test, point) else {
            return false
        }
        frame.returnGPR = 0
        guard record.isVisible, record.hilite != 255 else { return true }
        pendingAppleEventCallback = call
        callbacks.append(.trackDefinition(.pressed(control: control)))
        return true
    }

    /// Goes on with such a TrackControl after a definition's answer. nil while the answer waits
    /// on another call; the last drawing runs after the answer is known, and keeps it.
    mutating func continueTracking(_ tracking: DefinitionTracking, answer: UInt32) -> UInt32? {
        switch tracking {
        case .pressed(let control):
            let part = answer & 0xFFFF
            guard part != 0 else { return 0 }
            controls.setHilite(UInt8(truncatingIfNeeded: part), of: control, &heap)
            guard let call = definitionCall(control, .draw, part) else { return 0 }
            pendingAppleEventCallback = call
            callbacks.append(.trackDefinition(.held(control: control, part: part)))
            return nil
        case .held(let control, let part):
            while input.buttonDown, let more = waitForInput() {
                for event in more { receive(event) }
            }
            guard let owner = controls.record(of: control, heap)?.owner,
                  let origin = windows?.contentPort(of: owner)?.origin else { return 0 }
            let mouse = Point(v: input.mouse.v &- origin.v, h: input.mouse.h &- origin.h)
            let point = UInt32(UInt16(bitPattern: mouse.v)) << 16 | UInt32(UInt16(bitPattern: mouse.h))
            guard let call = definitionCall(control, .test, point) else { return 0 }
            pendingAppleEventCallback = call
            callbacks.append(.trackDefinition(.released(control: control, part: part)))
            return nil
        case .released(let control, let part):
            let result = answer & 0xFFFF == part ? part : 0
            controls.setHilite(0, of: control, &heap)
            run([definitionCall(control, .draw, part)].compactMap { $0 }, result: result)
            return result
        }
    }
}
