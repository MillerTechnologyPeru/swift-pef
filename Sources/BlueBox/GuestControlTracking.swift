import CMORA
import Graphite

/// A TrackControl whose action procedure is running: the control, the part first pressed and the procedure.
struct ControlTracking {
    let control: UInt32
    let part: ControlPart
    let procedure: UInt32
}

/// TrackControl follows the mouse while the program waits. For a scroll bar's arrows and pages it calls the
/// program's action procedure over and over while the button is held on the part first pressed, so it
/// returns to the runner for each call and goes on when the procedure comes back.
extension ToolboxRuntime {
    /// TrackControl(control, startPoint, actionProc). Returns false for a control this didn't make.
    mutating func trackControl(frame: inout MORAInvocationFrame) -> Bool {
        let (control, point, procedure) = (frame.gpr.0, frame.gpr.1, frame.gpr.2)
        guard controls.record(of: control, heap) != nil else { return false }
        let start = Point(v: Int16(truncatingIfNeeded: point >> 16), h: Int16(truncatingIfNeeded: point))
        let part = controls.part(at: start, of: control, heap)
        frame.returnGPR = 0
        guard part != .none else { return true }
        if part == .thumb {
            while input.buttonDown, let more = waitForInput() {
                for event in more { receive(event) }
            }
            if let windows, let end = localMouse(of: control),
               controls.dragThumb(control, from: start, to: end, &heap, windows: windows) {
                frame.returnGPR = UInt32(part.rawValue)
            }
        } else if procedure != 0, procedure != .max {
            // The press is on the part, so the action runs once even if the button is up again by now. -1
            // asks for the control definition's own action, which there is none of.
            call(ControlTracking(control: control, part: part, procedure: procedure))
        } else {
            while input.buttonDown, let more = waitForInput() {
                for event in more { receive(event) }
            }
            frame.returnGPR = result(of: ControlTracking(control: control, part: part, procedure: 0))
        }
        return true
    }

    /// After the action procedure returns: calls it again if the button is still held on the part, waiting
    /// while the mouse is off it. Returns TrackControl's result once the button is up, nil until then.
    mutating func continueTracking(_ tracking: ControlTracking) -> UInt32? {
        while let more = waitForInput() {
            for event in more { receive(event) }
            guard input.buttonDown else { break }
            if isOnPart(tracking) {
                call(tracking)
                return nil
            }
        }
        return result(of: tracking)
    }

    private mutating func call(_ tracking: ControlTracking) {
        // ControlActionProc(control, partCode), which returns nothing.
        pendingAppleEventCallback = GuestPPCInvocation(
            vector: tracking.procedure, arguments: [tracking.control, UInt32(tracking.part.rawValue)], resultSize: 0)
        callbacks.append(.controlAction(tracking))
    }

    /// The part, if the mouse ended on it.
    private func result(of tracking: ControlTracking) -> UInt32 {
        isOnPart(tracking) ? UInt32(tracking.part.rawValue) : 0
    }

    private func isOnPart(_ tracking: ControlTracking) -> Bool {
        guard let mouse = localMouse(of: tracking.control) else { return false }
        return controls.part(at: mouse, of: tracking.control, heap) == tracking.part
    }

    /// The mouse in the coordinates of a control's window.
    private func localMouse(of control: UInt32) -> Point? {
        guard let owner = controls.record(of: control, heap)?.owner,
              let origin = windows?.contentPort(of: owner)?.origin else { return nil }
        return Point(v: input.mouse.v &- origin.v, h: input.mouse.h &- origin.h)
    }
}
