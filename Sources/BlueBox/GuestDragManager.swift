import CMORA

/// DragLib, the Drag Manager, imported weakly but present on every Mac OS that has the Appearance Manager.
/// BBEdit Lite reports an error on every click in its text without it. BlueBox never starts a drag: the
/// handlers a program installs are accepted and never called, and the mouse never counts as having moved
/// far enough to drag, so a press on a selection stays a click.
enum GuestDragManager {
    static let library = "DragLib"

    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame) -> Bool {
        switch symbol {
        case "InstallTrackingHandler", "InstallReceiveHandler", "RemoveTrackingHandler", "RemoveReceiveHandler",
             "WaitMouseMoved":
            // noErr for the handlers, false for WaitMouseMoved.
            frame.returnGPR = 0
        default:
            return false
        }
        return true
    }
}
