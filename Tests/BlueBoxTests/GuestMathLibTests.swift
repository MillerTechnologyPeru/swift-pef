import CMORA
import Testing
@testable import BlueBox

@Suite struct GuestMathLibTests {
    @Test func functionsTakeAndReturnFloatingPointRegisters() {
        var frame = MORAInvocationFrame()
        frame.fpr.0 = 1
        frame.fpr.1 = -1
        #expect(GuestMathLib.dispatch("atan2", frame: &frame))
        #expect(frame.returnFPR == 3 * Double.pi / 4)
        frame.fpr.0 = 16
        #expect(GuestMathLib.dispatch("sqrt", frame: &frame))
        #expect(frame.returnFPR == 4)
        #expect(!GuestMathLib.dispatch("tan", frame: &frame))
    }
}
