import Graphite
import Testing
@testable import BlueBox

/// Where TestControl finds a scroll bar's parts.
@Suite struct GuestScrollBarPartTests {
    private func record(vertical: Bool = true) -> GuestControlRecord {
        var record = GuestControlRecord()
        record.bounds = vertical ? Rect(top: 10, left: 100, bottom: 210, right: 116)
                                 : Rect(top: 100, left: 10, bottom: 116, right: 210)
        record.isVisible = true
        (record.value, record.minimum, record.maximum) = (50, 0, 100)
        return record
    }

    @Test(arguments: [(20, ControlPart.pageUp), (95, .thumb), (150, .pageDown), (185, .upButton),
                      (200, .downButton), (250, .none)])
    func bothArrowsAreAtTheEnd(along: Int, part: ControlPart) {
        #expect(GuestControls.scrollBarPart(at: Point(v: Int16(along), h: 108), of: record()) == part)
        #expect(GuestControls.scrollBarPart(at: Point(v: 108, h: Int16(along)), of: record(vertical: false)) == part)
    }

    @Test func aBarThatCannotScrollHasNoParts() {
        let point = Point(v: 200, h: 108)
        var empty = record()
        (empty.value, empty.maximum) = (0, 0)
        var dimmed = record()
        dimmed.hilite = 255
        var hidden = record()
        hidden.isVisible = false
        for record in [empty, dimmed, hidden] {
            #expect(GuestControls.scrollBarPart(at: point, of: record) == .none)
        }
    }
}
