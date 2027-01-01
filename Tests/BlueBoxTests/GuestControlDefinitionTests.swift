import Graphite
import Testing
@testable import BlueBox

/// Controls whose definition the program brings itself: a 'CDEF' that is a stub with the routine to call
/// written after it, asked to set up, draw and test its controls.
@Suite struct GuestControlDefinitionTests {
    private typealias Guest = GuestControlTests.Guest

    /// A 'CNTL' at (40, 0, 60, 50) in its window with definition ID 402 * 16 + 1: 'CDEF' 402, variation 1.
    private static func template(visible: Bool) -> [UInt8] {
        [0, 40, 0, 0, 0, 60, 0, 50, 0, 0, visible ? 1 : 0, 0, 0, 1, 0, 0, 0x19, 0x21, 0, 0, 0, 0, 0]
    }

    /// `movea.l 4(pc),a0; jmp (a0)`, then room for the routine.
    private static let stub: [UInt8] = [0x20, 0x7A, 0x00, 0x04, 0x4E, 0xD0, 0, 0, 0, 0]

    private let routine: UInt32 = 0x5000
    /// drawCntl, testCntl and initCntl.
    private let draw: UInt32 = 0, test: UInt32 = 1, initialize: UInt32 = 3

    /// A guest with a visible control's template, 130, and an invisible one's, 131, and its window.
    private func start(writingRoutine: Bool = true) throws -> (Guest, window: UInt32) {
        let guest = try Guest(extra: [
            (resource: Resource(type: "CNTL", id: 130), bytes: Self.template(visible: true)),
            (resource: Resource(type: "CNTL", id: 131), bytes: Self.template(visible: false)),
            (resource: Resource(type: "CDEF", id: 402), bytes: Self.stub),
        ])
        let window = guest.window()
        if writingRoutine { writeRoutine(guest) }
        return (guest, window)
    }

    /// The program writes its routine after the stub, in the resource's block.
    private func writeRoutine(_ guest: Guest) {
        let definition = guest.call("GetResource", [0x4344_4546, 402])
        #expect(definition != 0)
        _ = guest.write(guest.long(definition) + 6, GuestPortCodec.bytes(routine))
    }

    /// The next call of the definition: its arguments after checking it is the routine's.
    private func asked(_ guest: Guest) -> [UInt32]? {
        guard let call = guest.runtime.takeAppleEventCallback() else { return nil }
        #expect(call.vector == routine && call.resultSize == 4)
        return call.arguments
    }

    private func finish(_ guest: Guest, _ answer: UInt32 = 0) -> UInt32? {
        guest.runtime.completeAppleEventCallback(result: answer, read: guest.read, write: guest.write)
    }

    /// Runs the calls a Control Manager call left, answering each with zero.
    private func drain(_ guest: Guest) {
        while guest.runtime.takeAppleEventCallback() != nil { _ = finish(guest) }
    }

    /// A point passed by value: v in the high half.
    private func point(_ v: UInt32, _ h: UInt32) -> UInt32 { v << 16 | h }

    @Test func aStubWithNoRoutineYetIsNotCalled() throws {
        let (guest, window) = try start(writingRoutine: false)
        let control = guest.call("GetNewControl", [130, window])
        #expect(control != 0)
        #expect(guest.runtime.takeAppleEventCallback() == nil)
        guest.call("Draw1Control", [control])
        #expect(guest.runtime.takeAppleEventCallback() == nil)
        // It has no parts, since nothing can say where they are.
        #expect(guest.call("TestControl", [control, point(50, 8)]) == 0)
        #expect(guest.runtime.takeAppleEventCallback() == nil)
        #expect(guest.call("FindControl", [point(50, 8), window, 0x300]) == 0)
        #expect(guest.runtime.takeAppleEventCallback() == nil)
    }

    @Test func aNewControlIsSetUpThenDrawn() throws {
        let (guest, window) = try start()
        let control = guest.call("GetNewControl", [130, window])
        #expect(control != 0)
        // The variation code, the control, the message and its parameter.
        #expect(asked(guest) == [1, control, initialize, 0])
        #expect(finish(guest) == control)
        #expect(asked(guest) == [1, control, draw, 0])
        // The call still answers the control.
        #expect(finish(guest) == control)
        #expect(asked(guest) == nil)
        // The record names the definition's resource, by the handle the program has of it.
        #expect(try guest.record(control).definitionProc == guest.call("GetResource", [0x4344_4546, 402]))
        #expect(guest.call("GetControlVariant", [control]) == 1)
    }

    @Test func aControlThatDoesNotShowIsNotDrawn() throws {
        let (guest, window) = try start()
        let control = guest.call("GetNewControl", [131, window])
        #expect(asked(guest) == [1, control, initialize, 0])
        #expect(finish(guest) == control)
        #expect(asked(guest) == nil)
        guest.call("Draw1Control", [control])
        #expect(asked(guest) == nil)
        // Shown, it is.
        guest.call("ShowControl", [control])
        #expect(asked(guest) == [1, control, draw, 0])
        _ = finish(guest)
        #expect(asked(guest) == nil)
    }

    @Test func draw1ControlAsksTheDefinitionToDraw() throws {
        let (guest, window) = try start()
        let control = guest.call("GetNewControl", [130, window])
        drain(guest)
        guest.call("Draw1Control", [control])
        #expect(asked(guest) == [1, control, draw, 0])
        _ = finish(guest)
        #expect(asked(guest) == nil)
    }

    @Test func testControlAsksTheDefinitionWhichPart() throws {
        let (guest, window) = try start()
        let control = guest.call("GetNewControl", [130, window])
        drain(guest)
        guest.call("TestControl", [control, point(50, 8)])
        let taken = guest.runtime.takeAppleEventCallback()
        let call = try #require(taken)
        #expect(call.vector == routine && call.arguments == [1, control, test, point(50, 8)])
        // The definition's answer is the call's.
        #expect(call.result(6) == 6)
        #expect(finish(guest, 6) == nil)
        #expect(asked(guest) == nil)
        // A dimmed control has no parts to ask about.
        guest.call("HiliteControl", [control, 255])
        drain(guest)
        #expect(guest.call("TestControl", [control, point(50, 8)]) == 0)
        #expect(asked(guest) == nil)
    }

    /// A scroll bar 16 wide down the window's left edge, under the newer control of the program's own.
    private func barBeneath(_ guest: Guest, _ window: UInt32) -> (bar: UInt32, control: UInt32) {
        let bar = guest.call("GetNewControl", [128, window])
        guest.call("MoveControl", [bar, 0, 0])
        guest.call("SizeControl", [bar, 16, 100])
        guest.call("SetControlMaximum", [bar, 100])
        guest.call("ShowControl", [bar])
        #expect(guest.runtime.takeAppleEventCallback() == nil)
        let control = guest.call("GetNewControl", [130, window])
        drain(guest)
        return (bar, control)
    }

    @Test func findControlWritesTheControlItsDefinitionAnswersFor() throws {
        let (guest, window) = try start()
        let (_, control) = barBeneath(guest, window)
        guest.call("FindControl", [point(50, 8), window, 0x300])
        #expect(asked(guest) == [1, control, test, point(50, 8)])
        #expect(finish(guest, 9) == 9)
        #expect(guest.long(0x300) == control)
        #expect(asked(guest) == nil)
    }

    @Test func findControlFallsThroughToAStandardControl() throws {
        let (guest, window) = try start()
        let (bar, control) = barBeneath(guest, window)
        let part = guest.call("TestControl", [bar, point(50, 8)])
        #expect(part != 0)
        guest.call("FindControl", [point(50, 8), window, 0x300])
        #expect(asked(guest) == [1, control, test, point(50, 8)])
        // The point is on no part of the program's control, so the search goes on to the bar.
        #expect(finish(guest, 0) == part)
        #expect(guest.long(0x300) == bar)
        #expect(asked(guest) == nil)

        // Outside the program's control it isn't asked.
        #expect(guest.call("FindControl", [point(20, 8), window, 0x300]) == part)
        #expect(guest.long(0x300) == bar && asked(guest) == nil)
        // No control at all: NIL and no part.
        #expect(guest.call("FindControl", [point(90, 150), window, 0x300]) == 0)
        #expect(guest.long(0x300) == 0 && asked(guest) == nil)
    }

    /// TrackControl of a press at (50, 8) in the window, let go at `release`; the definition answers the
    /// second test with `last`. Returns what TrackControl answers.
    private func track(releasingAt release: (v: Int16, h: Int16), answering last: UInt32) throws -> UInt32? {
        let (guest, window) = try start()
        let control = guest.call("GetNewControl", [130, window])
        drain(guest)
        // The window's content begins at (40, 10) on the screen.
        guest.runtime.receive(.mouseButton(Point(v: 90, h: 18), down: true))
        var polls: [[HostInput]] = [[], [.mouseButton(Point(v: 40 + release.v, h: 10 + release.h), down: false)]]
        guest.runtime.waitForInput = { polls.isEmpty ? nil : polls.removeFirst() }

        guest.call("TrackControl", [control, point(50, 8), 0])
        #expect(asked(guest) == [1, control, test, point(50, 8)])
        #expect(finish(guest, 7) == nil)
        // The part is drawn held.
        #expect(try guest.record(control).hilite == 7)
        #expect(asked(guest) == [1, control, draw, 7])
        // Once the button is up, where the mouse is then is tested.
        #expect(finish(guest) == nil)
        #expect(polls.isEmpty)
        let where_ = point(UInt32(UInt16(bitPattern: release.v)), UInt32(UInt16(bitPattern: release.h)))
        #expect(asked(guest) == [1, control, test, where_])
        let result = finish(guest, last)
        // The part is let go and drawn so.
        #expect(try guest.record(control).hilite == 0)
        #expect(asked(guest) == [1, control, draw, 7])
        #expect(finish(guest) == result)
        #expect(asked(guest) == nil)
        return result
    }

    @Test func trackingAnswersThePartTheMouseWasLetGoOn() throws {
        #expect(try track(releasingAt: (50, 8), answering: 7) == 7)
    }

    @Test func lettingGoOffThePartAnswersZero() throws {
        #expect(try track(releasingAt: (55, 30), answering: 3) == 0)
        #expect(try track(releasingAt: (90, 90), answering: 0) == 0)
    }

    @Test func aPressOnNoPartIsNotTracked() throws {
        let (guest, window) = try start()
        let control = guest.call("GetNewControl", [130, window])
        drain(guest)
        guest.call("TrackControl", [control, point(50, 8), 0])
        #expect(asked(guest) == [1, control, test, point(50, 8)])
        #expect(finish(guest, 0) == 0)
        #expect(try guest.record(control).hilite == 0)
        #expect(asked(guest) == nil)
    }

    @Test func hidingAControlHasItsWindowDrawThereAgain() throws {
        let guest = try Guest()
        let window = guest.window()
        let bar = guest.call("GetNewControl", [128, window])
        guest.call("MoveControl", [bar, 0, 0])
        guest.call("SizeControl", [bar, 16, 100])
        guest.call("ShowControl", [bar])
        // The window has drawn all it had to.
        guest.call("BeginUpdate", [window])
        guest.call("EndUpdate", [window])
        #expect(guest.runtime.windows?.windowNeedingUpdate == nil)
        // Update events only.
        #expect(guest.call("WaitNextEvent", [0x0040, 0x380, 0, 0]) == 0)

        guest.call("HideControl", [bar])
        #expect(guest.runtime.windows?.windowNeedingUpdate == window)
        #expect(guest.call("WaitNextEvent", [0x0040, 0x380, 0, 0]) == 1)
        // An update event, whose message is the window.
        #expect(guest.read(0x380, 2)! == [0, 6] && guest.long(0x382) == window)
        // What is to be drawn again is the control's rectangle.
        _ = guest.write(0x300, [0, 50, 0, 100, 0, 60, 0, 110])
        guest.call("SetPort", [window])
        guest.call("BeginUpdate", [window])
        guest.call("PaintRect", [0x300])
        guest.call("EndUpdate", [window])
        #expect(try #require(guest.runtime.screen).color(at: Point(v: 95, h: 115)) == .white)
        #expect(guest.runtime.windows?.windowNeedingUpdate == nil)
    }
}
