import Graphite
import Testing
@testable import BlueBox

/// GrowWindow, and the Munger call BBEdit Lite makes when its window changes size.
@Suite struct GuestResizeTests {
    private typealias Guest = GuestControlTests.Guest

    /// Drags the grow box of a window whose content is 200 by 100, at (10, 40), to a point.
    private func grow(to point: Point, limit: [UInt8] = [0, 50, 0, 60, 0x7F, 0xFF, 0x7F, 0xFF]) throws -> UInt32 {
        let guest = try Guest()
        let window = guest.window()
        _ = guest.write(0x3000, limit)
        guest.runtime.receive(.mouseButton(Point(v: 140, h: 210), down: true))
        var polls: [[HostInput]] = [[.mouseButton(point, down: false)]]
        guest.runtime.waitForInput = { polls.isEmpty ? nil : polls.removeFirst() }
        return guest.call("GrowWindow", [window, 140 << 16 | 210, 0x3000])
    }

    @Test(arguments: [
        (Point(v: 170, h: 260), UInt32(130 << 16 | 250)),
        // Not past the least size, nor further than the screen reaches.
        (Point(v: 1, h: 1), UInt32(50 << 16 | 60)),
        (Point(v: 2000, h: 2000), UInt32(439 << 16 | 629)),
        // Back where it started, so nothing changes.
        (Point(v: 140, h: 210), UInt32(0)),
    ])
    func theNewSizeFollowsThePointer(point: Point, size: UInt32) throws {
        #expect(try grow(to: point) == size)
    }

    /// While the grow box is held, the new size is outlined; once released the screen is as it was.
    @Test func outlinesTheNewSizeWhileGrowing() throws {
        let guest = try Guest()
        let window = guest.window()
        _ = guest.write(0x3000, [0, 50, 0, 60, 0x7F, 0xFF, 0x7F, 0xFF])
        let screen = try #require(guest.runtime.screen)
        let before = (0 ..< 480).flatMap { v in (0 ..< 640).map { screen.value(at: Point(v: Int16(v), h: Int16($0))) } }
        guest.runtime.receive(.mouseButton(Point(v: 140, h: 210), down: true))
        // Content at (top 40, left 10), 200 by 100; dragging 30 right and 20 down makes it 230 by 120, whose bottom
        // right is (160, 270). The outline is seen on the second poll, with the button still down.
        var seen: [UInt32?] = []
        var polls = 0
        guest.runtime.waitForInput = {
            polls += 1
            if polls == 1 { return [.mouseMoved(Point(v: 160, h: 240))] }
            // Every other pixel of the border: (159, 239) has an even sum of 398.
            seen.append(screen.value(at: Point(v: 159, h: 239)))
            return polls == 2 ? [.mouseButton(Point(v: 160, h: 240), down: false)] : nil
        }
        _ = guest.call("GrowWindow", [window, 140 << 16 | 210, 0x3000])
        let after = (0 ..< 480).flatMap { v in (0 ..< 640).map { screen.value(at: Point(v: Int16(v), h: Int16($0))) } }
        // The corner of the outline was inverted while the button was down.
        let corner = before[159 * 640 + 239]
        #expect(seen.last != nil && seen.last! != corner)
        #expect(after == before)
    }

    @Test func invertingAnOutlineTwiceRestoresThePixels() throws {
        let guest = try Guest()
        let screen = try #require(guest.runtime.screen)
        let rect = Rect(top: 20, left: 30, bottom: 60, right: 90)
        let before = screen.value(at: Point(v: 20, h: 30))
        ToolboxRuntime.invertOutline(rect, in: screen)
        #expect(screen.value(at: Point(v: 20, h: 30)) != before)
        // The pixel beside it is left alone: the outline is dotted.
        ToolboxRuntime.invertOutline(rect, in: screen)
        #expect(screen.value(at: Point(v: 20, h: 30)) == before)
    }

    /// Runs Munger on a block holding "one two": nil strings are passed as 0.
    private func munge(offset: Int32 = 0, find: String?, length: Int32? = nil,
                       replace: String?) throws -> (result: Int32, block: String) {
        let guest = try Guest()
        _ = guest.window()
        let handle = guest.call("NewHandle", [7])
        _ = guest.write(guest.long(handle), Array("one two".utf8))
        if let find { _ = guest.write(0x3000, Array(find.utf8)) }
        if let replace { _ = guest.write(0x3100, Array(replace.utf8)) }
        let result = guest.call("Munger", [handle, UInt32(bitPattern: offset), find == nil ? 0 : 0x3000,
                                           UInt32(bitPattern: length ?? Int32(find?.utf8.count ?? 0)),
                                           replace == nil ? 0 : 0x3100, UInt32(replace?.utf8.count ?? 0)])
        let size = Int(guest.call("GetHandleSize", [handle]))
        return (Int32(bitPattern: result), String(decoding: guest.read(guest.long(handle), size)!, as: UTF8.self))
    }

    @Test func mungerFindsAndReplaces() throws {
        #expect(try munge(find: "two", replace: "three") == (9, "one three"))
        #expect(try munge(find: "two", replace: nil) == (4, "one two"))
        #expect(try munge(find: "one ", replace: "") == (0, "two"))
        // A match cut off by the end of the block counts.
        #expect(try munge(find: "wore", replace: "ie") == (7, "one tie"))
        #expect(try munge(find: "six", replace: "ten").result < 0)
    }

    @Test func mungerReplacesARangeWithoutSearching() throws {
        #expect(try munge(offset: 0, find: nil, length: 3, replace: "three") == (5, "three two"))
        #expect(try munge(offset: 3, find: "", replace: "!") == (4, "one! two"))
        #expect(try munge(offset: 3, find: nil, length: -1, replace: "") == (3, "one"))
    }
}
