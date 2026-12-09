import CMORA
import Testing
@testable import BlueBox

@Suite struct GuestDragManagerTests {
    /// What BBEdit Lite checks before it uses the Drag Manager: Gestalt, then the weakly imported library.
    @Test func offersTheDragManager() throws {
        #expect(GuestImport.providesWeakLibrary("DragLib"))
        #expect(try GuestGestalt.makeTable().response(for: "drag") & 1 == 1)
    }

    @Test(arguments: ["InstallTrackingHandler", "InstallReceiveHandler", "RemoveTrackingHandler",
                      "RemoveReceiveHandler", "WaitMouseMoved"])
    func acceptsHandlersAndNeverStartsADrag(symbol: String) {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        frame.returnGPR = 1
        #expect(runtime.dispatch(GuestImport(library: "DragLib", symbol: symbol, symbolClass: .tVector),
                                 frame: &frame))
        #expect(frame.returnGPR == 0)
    }
}
