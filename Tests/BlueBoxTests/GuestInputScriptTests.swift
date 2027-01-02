import Graphite
import Testing
@testable import BlueBox

/// A script of input for a run with nobody at the keyboard: its steps, and how a program gets them.
@Suite struct GuestInputScriptTests {
    private typealias Guest = GuestControlTests.Guest

    private func strike(_ code: UInt8, holding held: [UInt8] = []) -> GuestInputScript.Step {
        .input(held.map { .key($0, down: true, repeats: false) }
            + [.key(code, down: true, repeats: false), .key(code, down: false, repeats: false)]
            + held.reversed().map { .key($0, down: false, repeats: false) })
    }

    @Test func eachLineIsAStep() throws {
        let script = try GuestInputScript("""
            # A line that says nothing, then an empty one.

            wait 20
              press 100 50
            move 200 80
            release 200 80
            snapshot shot.ppm
            """)
        // A point is written h then v.
        #expect(script.steps == [
            .wait(20),
            .input([.mouseButton(Point(v: 50, h: 100), down: true)]),
            .input([.mouseMoved(Point(v: 80, h: 200))]),
            .input([.mouseButton(Point(v: 80, h: 200), down: false)]),
            .snapshot("shot.ppm"),
        ])
        #expect(!script.isFinished)
    }

    @Test func aClickIsAPressAndARelease() throws {
        let script = try GuestInputScript("click 520 440")
        let point = Point(v: 440, h: 520)
        #expect(script.steps == [.input([.mouseButton(point, down: true)]), .input([.mouseButton(point, down: false)])])
    }

    @Test func keysAreNamedTypedOrNumbered() throws {
        // On the U.S. layout a is key 0 and q key 12.
        #expect(try GuestInputScript("key return").steps == [strike(0x24)])
        #expect(try GuestInputScript("key 0x33").steps == [strike(0x33)])
        #expect(try GuestInputScript("key a").steps == [strike(0)])
        // Modifier keys are held around the key, and let go in the other order.
        #expect(try GuestInputScript("key command+q").steps == [strike(12, holding: [0x37])])
        #expect(try GuestInputScript("key command+shift+left").steps == [strike(0x7B, holding: [0x37, 0x38])])
    }

    @Test func typingStrikesAKeyForEachCharacter() throws {
        // Shift is held for a capital.
        #expect(try GuestInputScript("type aQ").steps == [strike(0), strike(12, holding: [0x38])])
        // The spaces inside the text are typed too.
        #expect(try GuestInputScript("type a a").steps == [strike(0), strike(0x31), strike(0)])
    }

    @Test(arguments: ["hover 1 2", "wait", "wait 0", "click 5", "move a b", "key", "key hyper+a", "key nosuchkey",
                      "snapshot", "type \u{1F600}"])
    func aLineThatIsNotAStepIsAProblem(line: String) {
        // The problem names the line.
        let problem = #expect(throws: GuestInputScript.Problem.self) { try GuestInputScript("wait 1\n\(line)") }
        #expect(problem?.line == 2)
        #expect(problem?.description.hasPrefix("input script line 2: ") == true)
    }

    @Test func aWaitLastsThatManyAsks() throws {
        let script = try GuestInputScript("wait 2\nmove 3 4")
        #expect(script.next() == [])
        #expect(script.next() == [])
        #expect(script.next() == [.mouseMoved(Point(v: 4, h: 3))])
        #expect(script.isFinished)
        // Over: nothing more, and a call that follows the mouse stops waiting.
        #expect(script.next() == [])
        #expect(script.nextWhileTracking() == nil)
    }

    @Test func aSnapshotOnTheWayIsWritten() throws {
        let script = try GuestInputScript("snapshot first.ppm\nsnapshot second.ppm\nmove 1 2\nsnapshot last.ppm")
        var written: [(path: String, bytes: [UInt8])] = []
        script.write = { written.append(($0, $1)) }
        let device = GraphicsDevice.screen(width: 640, height: 480, depth: 32)
        device.pixels.setColor(.black, at: Point(v: 0, h: 0))
        script.screen = device.pixels
        #expect(script.nextWhileTracking() == [.mouseMoved(Point(v: 2, h: 1))])
        #expect(written.map(\.path) == ["first.ppm", "second.ppm"])
        let header = Array("P6\n640 480\n255\n".utf8)
        #expect(Array(written[0].bytes.prefix(header.count + 3)) == header + [0, 0, 0])
        // The one after the last input is written by the next ask.
        #expect(!script.isFinished)
        #expect(script.next() == [])
        #expect(written.count == 3 && script.isFinished)
    }

    @Test func aSnapshotWithoutAScreenWritesNothing() throws {
        let script = try GuestInputScript("snapshot shot.ppm")
        var written = 0
        script.write = { _, _ in written += 1 }
        #expect(script.next() == [])
        #expect(written == 0 && script.isFinished)
    }

    @Test func aProgramAskingForAnEventGetsTheNextStep() throws {
        let guest = try Guest()
        guest.runtime.inputScript = try GuestInputScript("wait 1\nkey return")
        // keyDown events only. The first ask is the wait's.
        #expect(guest.call("GetNextEvent", [0x0008, 0x380]) == 0)
        #expect(guest.call("GetNextEvent", [0x0008, 0x380]) == 1)
        // A keyDown whose message is the key's code and its character.
        #expect(guest.read(0x380, 6)! == [0, 3, 0, 0, 0x24, 0x0D])
        #expect(guest.runtime.inputScript?.isFinished == true)
        #expect(guest.call("GetNextEvent", [0x0008, 0x380]) == 0)
    }

    @Test func aCallThatFollowsTheMouseGetsTheNextStep() throws {
        let guest = try Guest()
        guest.runtime.inputScript = try GuestInputScript("release 7 9")
        #expect(guest.runtime.waitForInput() == [.mouseButton(Point(v: 9, h: 7), down: false)])
        #expect(guest.runtime.waitForInput() == nil)
    }
}
