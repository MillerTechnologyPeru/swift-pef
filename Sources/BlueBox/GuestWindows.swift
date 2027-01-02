import CMORA
import Graphite

/// The guest's windows: Graphite's Window Manager holds them, and after each call every window's record
/// in guest memory is brought up to date with it, laid out and filled as Mac OS 9.2.2 did (Graphite's
/// ReferenceTests/Retro68, WindowRecordCapture.c). Fields the program may write itself (the port's pen
/// and text, windowKind, refCon, clipRgn) are left as they are. There is no window definition procedure
/// in the guest, but programs call a window's through windowDefProc (to have its regions recalculated), so
/// the field holds a stand-in that CallUniversalProc answers itself. dataHandle holds the two states of a
/// window that zooms, and is nil for another.
final class GuestWindows {
    private final class Entry {
        let window: Window
        let variant: Int16
        /// Whether NewWindow allocated the record, so DisposeWindow frees it.
        let ownsRecord: Bool
        /// Whether NewCWindow made it, so its port is a color port.
        let isColor: Bool
        /// The activation the record's hilited was last set from; HiliteWindow may change the field since.
        var wasActive = false
        /// The frame to draw around it; nil for a window definition whose look hasn't been captured.
        let frame: PlatinumDocumentFrame?

        init(window: Window, variant: Int16, ownsRecord: Bool, isColor: Bool, frame: PlatinumDocumentFrame?) {
            (self.window, self.variant, self.ownsRecord, self.isColor) = (window, variant, ownsRecord, isColor)
            self.frame = frame
        }
    }

    /// Whether an address is a window this made.
    func contains(_ address: UInt32) -> Bool { entries[address] != nil }

    /// A window's content, which a grow starts from.
    func content(of address: UInt32) -> Rect? { entries[address]?.window.uncollapsedContentBounds }

    /// The size GrowWindow gives a content dragged from `start` to `end`, held between the limits.
    static func grownSize(of content: Rect, from start: Point, to end: Point, limit: Rect) -> (width: Int, height: Int) {
        (max(Int(limit.left), min(Int(limit.right), content.width + Int(end.h) - Int(start.h))),
         max(Int(limit.top), min(Int(limit.bottom), content.height + Int(end.v) - Int(start.v))))
    }

    private let manager: WindowManager
    /// The screen's pixels, if the machine has any.
    let screen: PixelBuffer?
    /// What each window's frame last looked like on the screen.
    var drawn: [UInt32: DrawnFrame] = [:]
    /// The windows a program marked as changed since they were saved, the file each shows, and where each
    /// was before ZoomWindowIdeal took it to its standard state.
    private var modified: Set<UInt32> = []
    private var proxies: [UInt32: [UInt8]] = [:]
    private var userStates: [UInt32: Rect] = [:]
    private var entries: [UInt32: Entry] = [:]
    /// The 'WIND' resource each window GetNewCWindow made came from, which is the ID of its palette's
    /// 'pltt' resource.
    private(set) var paletteIDs: [UInt32: Int16] = [:]
    /// The activate events still to be given, one of each as the Window Manager held them.
    private var pendingDeactivate: UInt32?
    private var pendingActivate: UInt32?
    /// The stand-in window definition: a locked handle, and the address of its block.
    private var definition: (handle: UInt32, code: UInt32)?

    /// Whether an address is the stand-in window definition's. Calling it has nothing to do: the Window
    /// Manager's regions are always up to date.
    func isDefinitionProcedure(_ address: UInt32) -> Bool { address != 0 && address == definition?.code }

    /// The window definition's wCalcRgns, which a program sends to find how much a window's frame takes around
    /// its content: BBEdit makes an invisible window of each kind and reads its regions back. The structure
    /// and content regions are made for the variant, around the window's content, as they are when it's shown.
    func calculateRegions(of address: UInt32, variant: Int16, _ heap: inout GuestHeap) throws(MacError) {
        guard let entry = entries[address], let definition = ClassicWindowDefinition(procID: variant) else { return }
        let record = try self.record(at: address, heap)
        let kind = definition.kind(goAway: record.hasGoAway)
        let content = entry.window.uncollapsedContentBounds
        let structure = definition.structureBounds(around: content, of: kind)
        try GuestRegionManager.store(Region(rect: structure), in: record.structureRegion, &heap)
        try GuestRegionManager.store(Region(rect: content), in: record.contentRegion, &heap)
    }

    private func definitionHandle(_ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        if let definition { return definition.handle }
        let handle = heap.newHandle(size: 4, clear: true)
        guard handle != 0 else { throw .memoryFull }
        heap.update(handle, setting: .locked)
        let code = try heap.memory.load32(handle)
        try heap.memory.write(Array("WDEF".utf8), at: code)
        definition = (handle, code)
        return handle
    }

    init(quickDraw: QuickDraw) {
        manager = WindowManager(quickDraw: quickDraw)
        screen = quickDraw.mainDevice?.pixels
    }

    static let symbols: Set<String> = [
        "NewWindow", "DisposeWindow", "CloseWindow", "FrontWindow", "ShowWindow", "HideWindow", "ShowHide",
        "SelectWindow", "SendBehind", "BringToFront", "HiliteWindow", "MoveWindow", "SizeWindow", "SetWTitle", "GetWTitle",
        "SetWRefCon", "GetWRefCon", "GetWVariant", "BeginUpdate", "EndUpdate", "InvalRect", "ValidRect",
        "InvalRgn", "ValidRgn", "NewCWindow", "FindWindow", "DragWindow", "GrowWindow", "TrackGoAway", "LMGetWindowList",
        "GetNewWindow", "GetNewCWindow", "ZoomWindow", "TrackBox",
        "CollapseWindow", "IsWindowCollapsed",
        // The Window Manager of Mac OS 8.5, in WindowsLib.
        "SetWindowModified", "IsWindowModified", "SetWindowProxyFSSpec", "GetWindowProxyFSSpec",
        "SetWindowProxyCreatorAndType", "IsWindowPathSelectClick", "WindowPathSelect", "TrackWindowProxyDrag",
        "RepositionWindow", "IsWindowInStandardState", "ZoomWindowIdeal",
    ]

    /// errWindowDoesNotHaveProxy and errUserWantsToDragWindow.
    private static let noProxy: Int32 = -5604, dragsWindow: Int32 = -5607

    /// Where ZoomWindowIdeal puts a window whose content would best be a size: that size or as much of it as
    /// the screen under the menu bar has room for, with the window where it is if it fits there, and moved
    /// up and left by what it takes if not. A size of zero either way is all the room there is.
    static func idealStandardState(content: Rect, structure: Rect, idealSize: Point) -> Rect {
        let screen = GuestQuickDrawGlobals.screenBounds
        let room = Rect(top: screen.top &+ 20, left: screen.left, bottom: screen.bottom, right: screen.right)
        let above = content.top &- structure.top, before = content.left &- structure.left
        let below = structure.bottom &- content.bottom, after = structure.right &- content.right
        let mostWidth = Int16(room.width) &- before &- after, mostHeight = Int16(room.height) &- above &- below
        let width = idealSize.h > 0 ? min(idealSize.h, mostWidth) : mostWidth
        let height = idealSize.v > 0 ? min(idealSize.v, mostHeight) : mostHeight
        let left = max(room.left &+ before, min(content.left, room.right &- after &- width))
        let top = max(room.top &+ above, min(content.top, room.bottom &- below &- height))
        return Rect(top: top, left: left, bottom: top &+ height, right: left &+ width)
    }

    /// The frontmost shown window's content box on the screen and its title, for a host that shows the
    /// program's window by itself.
    var shownWindow: (content: Rect, title: [UInt8])? {
        manager.windows.first { $0.isVisible }.map { ($0.uncollapsedContentBounds, $0.title.bytes) }
    }

    /// The frontmost window with something to redraw, for an update event.
    var windowNeedingUpdate: UInt32? {
        manager.windows.first { $0.isVisible && !$0.updateRegion.isEmpty }.flatMap { address(of: $0) }
    }

    /// The next activate event: the window, and whether it is becoming the active one. The window going
    /// inactive is told first. `removing` is false for EventAvail.
    func activateEvent(removing: Bool) -> (window: UInt32, isActive: Bool)? {
        if let window = pendingDeactivate {
            if removing { pendingDeactivate = nil }
            return (window, false)
        }
        guard let window = pendingActivate else { return nil }
        if removing { pendingActivate = nil }
        return (window, true)
    }

    /// Makes `new` the active window in `old`'s place, as Mac OS 9.2.2 did for ShowWindow, SelectWindow and
    /// HideWindow (Graphite's ReferenceTests/Retro68, ActivateEventCapture.c): their records' hilited
    /// change at once, and an event for each waits. A window made inactive before it was told that it
    /// was active is told nothing.
    private func activate(_ new: UInt32?, replacing old: UInt32?, _ heap: inout GuestHeap) throws(MacError) {
        if let old {
            if old == pendingActivate { pendingActivate = nil } else { pendingDeactivate = old }
            try setHighlighted(old, false, &heap)
        }
        pendingActivate = new
        if let new { try setHighlighted(new, true, &heap) }
    }

    private func setHighlighted(_ address: UInt32, _ isHighlighted: Bool,
                                _ heap: inout GuestHeap) throws(MacError) {
        var record = try self.record(at: address, heap)
        record.isHighlighted = isHighlighted
        try Self.writeFields(record, at: address, &heap)
    }

    private var front: UInt32? { manager.frontWindow.flatMap { address(of: $0) } }

    /// ShowWindow, and NewWindow of a visible window, which don't reorder: a window that comes to be the
    /// front one by being shown is the active one.
    private func show(_ address: UInt32, _ window: Window, _ heap: inout GuestHeap) throws(MacError) {
        guard !window.isVisible else { return }
        let old = front
        window.showHide(true)
        guard manager.frontWindow === window else { return }
        window.activate(true)
        try activate(address, replacing: old, &heap)
    }

    /// ShowHide, which neither reorders nor activates, with one exception that no probe showed: an
    /// unhighlighted window it shows with no other shown is activated. BBEdit Lite 6.1 shows its first window
    /// so and asks for the activate event, and its window is active on Mac OS 9.2.2, though the same calls in
    /// a probe brought none (Graphite's ReferenceTests/Retro68, LaunchSequenceCapture.c).
    private func showHide(_ address: UInt32, _ window: Window, _ show: Bool,
                          _ heap: inout GuestHeap) throws(MacError) {
        let appears = show && !window.isVisible
        window.showHide(show)
        guard appears, manager.windows.allSatisfy({ $0 === window || !$0.isVisible }),
              try !record(at: address, heap).isHighlighted else { return }
        window.activate(true)
        try activate(address, replacing: nil, &heap)
    }

    /// SelectWindow: to the front, and active. Nothing for the front window that is already highlighted.
    private func select(_ address: UInt32, _ window: Window, _ heap: inout GuestHeap) throws(MacError) {
        let old = front
        guard window.isVisible else {
            // A hidden window is activated where it is; only seen with no window shown.
            if old == nil { try activate(address, replacing: nil, &heap) }
            return
        }
        if old == address, try record(at: address, heap).isHighlighted { return }
        window.select()
        try activate(address, replacing: old == address ? nil : old, &heap)
    }

    /// Returns false for a symbol this doesn't serve, a window it didn't make, or a window definition
    /// it doesn't have.
    /// `input` is the mouse that DragWindow and TrackGoAway follow. No host feeds it while a call runs, so
    /// they answer for a button already released, and refuse one held down.
    func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                  ports: inout GuestPorts, fonts: FontRegistry, input: InputState,
                  resources: ResourceChain? = nil) -> Bool {
        guard Self.symbols.contains(symbol) else { return false }
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(8)) }
        heap.memory.clearFault()
        do throws(MacError) {
            switch symbol {
            case "FrontWindow":
                frame.returnGPR = manager.frontWindow.flatMap { address(of: $0) } ?? 0
                return true
            case "LMGetWindowList":
                // The head of the window list, front to back, invisible windows included.
                frame.returnGPR = manager.windows.first.flatMap { address(of: $0) } ?? 0
                return true
            case "NewWindow", "NewCWindow":
                // NewWindow(wStorage, boundsRect, title, visible, procID, behind, goAwayFlag, refCon).
                let template = Template(bounds: try Self.rect(at: a[1], heap), title: try Self.string(at: a[2], heap),
                                        procID: Int16(truncatingIfNeeded: a[4]), isVisible: a[3] & 0xFF != 0,
                                        hasGoAway: a[6] & 0xFF != 0, referenceConstant: a[7])
                guard let window = try newWindow(template, storage: a[0], behind: a[5],
                                                 color: symbol == "NewCWindow", &heap) else { return false }
                paletteIDs[window] = nil
                frame.returnGPR = window
            case "GetNewWindow", "GetNewCWindow":
                // GetNewWindow(windowID, wStorage, behind): nil for a template that isn't there.
                frame.returnGPR = 0
                guard let bytes = try? resources?.get(type: "WIND", id: Int16(truncatingIfNeeded: a[0])).bytes,
                      let template = Template(resource: bytes) else { return true }
                guard let window = try newWindow(template, storage: a[1], behind: a[2],
                                                 color: symbol == "GetNewCWindow", &heap) else { return false }
                paletteIDs[window] = symbol == "GetNewCWindow" ? Int16(truncatingIfNeeded: a[0]) : nil
                frame.returnGPR = window
            case "FindWindow":
                // FindWindow(thePoint, window): the point is passed by value, v in the high half.
                let hit = manager.findWindow(at: Self.point(a[0]))
                let found = hit.window.flatMap { address(of: $0) } ?? 0
                try heap.memory.write(GuestPortCodec.bytes(found), at: a[1])
                frame.returnGPR = UInt32(UInt16(bitPattern: hit.part.rawValue))
                return true
            case "InvalRect", "ValidRect":
                // These act on the current port, which must be a window's.
                guard let window = entries[ports.current]?.window else { return false }
                let local = try Self.rect(at: a[0], heap)
                let origin = window.uncollapsedContentBounds.topLeft
                let rect = local.offsetBy(dh: origin.h, dv: origin.v)
                if symbol == "InvalRect" { window.invalidate(rect) } else { window.validate(rect) }
            case "InvalRgn", "ValidRgn":
                guard let window = entries[ports.current]?.window else { return false }
                let local = try GuestRegionManager.load(a[0], &heap)
                let origin = window.uncollapsedContentBounds.topLeft
                let region = local.offsetBy(dh: origin.h, dv: origin.v)
                if symbol == "InvalRgn" { window.invalidate(region) } else { window.validate(region) }
            default:
                guard let entry = entries[a[0]] else { return false }
                let window = entry.window
                var record = try self.record(at: a[0], heap)
                switch symbol {
                case "DragWindow":
                    // DragWindow(theWindow, startPt, boundsRect).
                    guard !input.buttonDown else { return false }
                    let drag = WindowDrag(window: window, start: Self.point(a[1]), limit: try Self.rect(at: a[2], heap))
                    drag.end(at: input.mouse == .zero ? drag.start : input.mouse)
                case "GrowWindow":
                    // GrowWindow(theWindow, startPt, bBox): the content's new size, height high, or 0 to keep
                    // the old one. bBox holds the least height and width, then the greatest.
                    guard !input.buttonDown else { return false }
                    let start = Self.point(a[1])
                    var end = input.mouse == .zero ? start : input.mouse
                    // A Mac's pointer stays on its screen; the host's may not, and a corner dragged off it
                    // couldn't be reached again.
                    let screen = GuestQuickDrawGlobals.screenBounds
                    end = Point(v: min(end.v, screen.bottom - 1), h: min(end.h, screen.right - 1))
                    let limit = try Self.rect(at: a[2], heap)
                    let content = window.uncollapsedContentBounds
                    let (width, height) = Self.grownSize(of: content, from: start, to: end, limit: limit)
                    frame.returnGPR = (width, height) == (content.width, content.height) ? 0
                        : UInt32(truncatingIfNeeded: height) << 16 | UInt32(truncatingIfNeeded: width) & 0xFFFF
                case "TrackBox":
                    // TrackBox(theWindow, thePt, partCode): whether the button came up on the zoom box.
                    guard !input.buttonDown else { return false }
                    let point = input.mouse == .zero ? Self.point(a[1]) : input.mouse
                    frame.returnGPR = window.isTracking(.zoomBox, at: point) ? 1 : 0
                case "ZoomWindow":
                    // ZoomWindow(theWindow, partCode, front): to the standard state for inZoomOut (8), back
                    // to the user state for inZoomIn (7). The states are the record's, which the program
                    // may have written; leaving for the standard state keeps where the window was.
                    guard record.dataHandle != 0 else { break }
                    let states = try heap.memory.load32(record.dataHandle)
                    if a[1] & 0xFFFF == 8 {
                        let user = window.uncollapsedContentBounds
                        try heap.memory.write(GuestPortCodec.bytes(user), at: states)
                        try? window.setBounds(try Self.rect(at: states &+ 8, heap), region: .content)
                    } else {
                        try? window.setBounds(try Self.rect(at: states, heap), region: .content)
                    }
                    if a[2] & 0xFF != 0 { try select(a[0], window, &heap) }
                case "CollapseWindow":
                    // CollapseWindow(window, collapse): to its title bar and back. A window with no title
                    // bar stays as it is.
                    window.collapse(a[1] & 0xFF != 0)
                    frame.returnGPR = 0
                case "SetWindowModified":
                    if a[1] & 0xFF != 0 { modified.insert(a[0]) } else { modified.remove(a[0]) }
                    frame.returnGPR = 0
                case "IsWindowModified":
                    frame.returnGPR = modified.contains(a[0]) ? 1 : 0
                case "SetWindowProxyFSSpec":
                    // The file a window shows: kept, though no icon for it is drawn in the title bar.
                    proxies[a[0]] = try heap.memory.read(a[1], count: 70)
                    frame.returnGPR = 0
                case "GetWindowProxyFSSpec":
                    if let proxy = proxies[a[0]] {
                        try heap.memory.write(proxy, at: a[1])
                        frame.returnGPR = 0
                    } else {
                        frame.returnGPR = UInt32(bitPattern: Self.noProxy)
                    }
                case "SetWindowProxyCreatorAndType", "WindowPathSelect":
                    frame.returnGPR = 0
                case "IsWindowPathSelectClick":
                    frame.returnGPR = 0
                case "TrackWindowProxyDrag":
                    // No icon was dragged: the program drags the window, as for any click in its title.
                    frame.returnGPR = UInt32(bitPattern: Self.dragsWindow)
                case "RepositionWindow":
                    // RepositionWindow(window, parentWindow, method): 1 to 3 center it, 7 to 9 put it where
                    // an alert goes, a fifth of the way down; 4 to 6 cascade it, which for one window is
                    // where it is. The parent's screen is the only screen.
                    let method = a[2], content = window.uncollapsedContentBounds
                    let screen = GuestQuickDrawGlobals.screenBounds
                    guard (1 ... 3).contains(method) || (7 ... 9).contains(method) else {
                        frame.returnGPR = 0
                        break
                    }
                    let room = Int16(screen.height) &- 20 &- Int16(content.height)
                    let top = screen.top &+ 20 &+ ((1 ... 3).contains(method) ? room / 2 : room / 5)
                    let left = screen.left &+ (Int16(screen.width) &- Int16(content.width)) / 2
                    window.move(h: left, v: max(top, screen.top &+ 20 &+ (content.top &- window.structureBounds.top)))
                    frame.returnGPR = 0
                case "IsWindowInStandardState", "ZoomWindowIdeal":
                    // IsWindowInStandardState(window, idealSize, idealStandardState) and
                    // ZoomWindowIdeal(window, partCode, ioIdealSize).
                    let content = window.uncollapsedContentBounds
                    let sizeAddress = symbol == "ZoomWindowIdeal" ? a[2] : a[1]
                    let size = sizeAddress == 0 ? Point.zero : Self.point(try heap.memory.load32(sizeAddress))
                    let ideal = Self.idealStandardState(content: content, structure: window.structureBounds, idealSize: size)
                    if symbol == "IsWindowInStandardState" {
                        if a[2] != 0 { try heap.memory.write(GuestPortCodec.bytes(ideal), at: a[2]) }
                        frame.returnGPR = content == ideal ? 1 : 0
                        break
                    }
                    // inZoomOut (8) goes to the ideal state, keeping where the window was; inZoomIn (7)
                    // goes back there.
                    if a[1] & 0xFFFF == 8 {
                        userStates[a[0]] = content
                        try? window.setBounds(ideal, region: .content)
                    } else if let user = userStates[a[0]] {
                        try? window.setBounds(user, region: .content)
                    }
                    frame.returnGPR = 0
                case "IsWindowCollapsed":
                    frame.returnGPR = window.contentBounds.isEmpty && !window.uncollapsedContentBounds.isEmpty ? 1 : 0
                case "TrackGoAway":
                    guard !input.buttonDown else { return false }
                    let point = input.mouse == .zero ? Self.point(a[1]) : input.mouse
                    frame.returnGPR = window.isTracking(.closeBox, at: point) ? 1 : 0
                case "DisposeWindow", "CloseWindow":
                    try dispose(a[0], entry, record, freeing: symbol == "DisposeWindow", &heap, &ports)
                case "ShowWindow": try show(a[0], window, &heap)
                case "HideWindow":
                    let wasFront = front == a[0]
                    window.hide()
                    if wasFront { try activate(front, replacing: a[0], &heap) }
                case "ShowHide": try showHide(a[0], window, a[1] & 0xFF != 0, &heap)
                case "SelectWindow": try select(a[0], window, &heap)
                case "BringToFront": window.bringToFront()
                case "SendBehind":
                    // Behind no window is behind them all.
                    if let other = a[1] == 0 ? manager.windows.last : entries[a[1]]?.window { window.sendBehind(other) }
                case "HiliteWindow":
                    record.isHighlighted = a[1] & 0xFF != 0
                    try Self.writeFields(record, at: a[0], &heap)
                case "MoveWindow":
                    window.move(h: Int16(truncatingIfNeeded: a[1]), v: Int16(truncatingIfNeeded: a[2]))
                    // With `front` it selects the window too.
                    if a[3] & 0xFF != 0 { try select(a[0], window, &heap) }
                case "SizeWindow":
                    window.size(width: Int16(truncatingIfNeeded: a[1]), height: Int16(truncatingIfNeeded: a[2]))
                case "SetWTitle": window.title = try Self.string(at: a[1], heap)
                case "GetWTitle":
                    try heap.memory.write([UInt8(window.title.bytes.count)] + window.title.bytes, at: a[1])
                case "SetWRefCon":
                    record.referenceConstant = a[1]
                    try Self.writeFields(record, at: a[0], &heap)
                case "GetWRefCon": frame.returnGPR = record.referenceConstant
                case "GetWVariant": frame.returnGPR = UInt32(UInt16(bitPattern: entry.variant))
                case "BeginUpdate": window.beginUpdate()
                default: window.endUpdate()
                }
            }
            try synchronize(&heap, fonts: fonts)
            try drawFrames(&heap, fonts: fonts)
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
        }
        return true
    }

    private func address(of window: Window) -> UInt32? {
        entries.first { $0.value.window === window }?.key
    }

    /// The shown windows this made, back to front, each with its frame and whether its record says it is
    /// highlighted.
    private func shownWindows(_ heap: GuestHeap) throws(MacError)
        -> [(address: UInt32, window: Window, frame: PlatinumDocumentFrame?, isHighlighted: Bool)] {
        var shown: [(address: UInt32, window: Window, frame: PlatinumDocumentFrame?, isHighlighted: Bool)] = []
        for window in manager.windows.reversed() {
            guard window.isVisible, let address = address(of: window), let entry = entries[address] else { continue }
            shown.append((address, window, entry.frame, try record(at: address, heap).isHighlighted))
        }
        return shown
    }

    /// A port on the screen, in global coordinates, that draws where a region of a window isn't covered
    /// by the windows in front of it.
    private func screenPort(_ region: Region, of window: Window) -> Port? {
        guard let screen else { return nil }
        var visible = region
        for other in manager.windows {
            if other === window { break }
            if other.isVisible { visible = visible.subtracting(other.structureRegion) }
        }
        let port = Port(pixels: screen)
        port.visibleRegion = visible.intersection(Region(rect: screen.bounds))
        return port
    }

    /// A port to draw a window's content in, as its controls are, and where the content's top left is;
    /// nil for a window that isn't shown.
    /// Adds a rectangle of a window's content, in the window's coordinates, to what it has to draw again.
    func invalidate(_ local: Rect, in address: UInt32) {
        guard let window = entries[address]?.window else { return }
        let origin = window.uncollapsedContentBounds.topLeft
        window.invalidate(local.offsetBy(dh: origin.h, dv: origin.v))
    }

    func contentPort(of address: UInt32) -> (port: Port, origin: Point)? {
        guard let window = entries[address]?.window, window.isVisible,
              let port = screenPort(window.contentRegion, of: window) else { return nil }
        return (port, window.uncollapsedContentBounds.topLeft)
    }

    /// DrawGrowIcon: the grow box of a document window. Returns false for a window this didn't make.
    func drawGrowIcon(_ address: UInt32, _ heap: GuestHeap) throws(MacError) -> Bool {
        guard let entry = entries[address] else { return false }
        let window = entry.window
        // The box reaches a pixel past the content, into the frame.
        guard entry.frame != nil, window.isVisible,
              let port = screenPort(window.structureRegion, of: window) else { return true }
        PlatinumDocumentFrame.drawGrowBox(contentBounds: window.uncollapsedContentBounds,
                                          isActive: try record(at: address, heap).isHighlighted, in: port)
        return true
    }

    /// What a window's frame on the screen was drawn from.
    struct DrawnFrame: Equatable {
        var structure: Rect
        var isHighlighted: Bool
        var title: [UInt8]
        /// Its place from the back.
        var order: Int
    }

    /// Brings the screen up to date with the windows: where one has gone, white; a newly shown, moved or
    /// resized window's content white, for the program to draw in; and every frame that changed.
    private func drawFrames(_ heap: inout GuestHeap, fonts: FontRegistry) throws(MacError) {
        guard let screen else { return }
        let shown = try shownWindows(heap)
        var now: [UInt32: DrawnFrame] = [:]
        for (order, item) in shown.enumerated() {
            now[item.address] = DrawnFrame(structure: item.window.structureRegion.bounds,
                                           isHighlighted: item.isHighlighted,
                                           title: item.window.title.bytes, order: order)
        }
        guard now != drawn else { return }
        let desktop = Port(pixels: screen)
        for (address, old) in drawn where now[address]?.structure != old.structure {
            var uncovered = Region(rect: old.structure)
            for item in shown { uncovered = uncovered.subtracting(item.window.structureRegion) }
            for rect in uncovered.rectangles { desktop.paint(rect, color: .white) }
        }
        for item in shown {
            if drawn[item.address]?.structure != now[item.address]?.structure,
               let port = screenPort(item.window.contentRegion, of: item.window) {
                port.paint(item.window.uncollapsedContentBounds, color: .white)
                // What was in the content went with the paint: the program is asked to draw it again.
                if drawn[item.address] != nil { item.window.invalidate(item.window.uncollapsedContentBounds) }
            }
            if var frame = item.frame, let port = screenPort(item.window.structureRegion, of: item.window) {
                frame.isActive = item.isHighlighted
                draw(frame, structure: item.window.structureRegion.bounds, title: item.window.title.bytes,
                     in: port, fonts: fonts)
                // A movable dialog's title bar is taller than a document's: the rest of it is the frame's grey.
                let content = item.window.uncollapsedContentBounds
                let extra = content.top - item.window.structureRegion.bounds.top - 22
                if extra > 0 {
                    port.paint(Rect(top: content.top - extra, left: content.left, bottom: content.top, right: content.right),
                               color: RGBColor(red8: 0xDD, green8: 0xDD, blue8: 0xDD))
                }
            } else if drawn[item.address] != now[item.address],
                      let port = screenPort(item.window.structureRegion, of: item.window) {
                Self.drawBox(structure: item.window.structureRegion.bounds,
                             content: item.window.uncollapsedContentBounds, in: port)
            }
        }
        drawn = now
    }

    /// The border of a window without a title bar: a black line around it, and for a dialog box's wider
    /// border a second line two pixels thick inside that, on white.
    private static func drawBox(structure: Rect, content: Rect, in port: Port) {
        func ring(_ outer: Rect, _ thickness: Int16, _ color: RGBColor) {
            let inner = outer.insetBy(dh: thickness, dv: thickness)
            port.paint(Rect(top: outer.top, left: outer.left, bottom: inner.top, right: outer.right), color: color)
            port.paint(Rect(top: inner.bottom, left: outer.left, bottom: outer.bottom, right: outer.right), color: color)
            port.paint(Rect(top: inner.top, left: outer.left, bottom: inner.bottom, right: inner.left), color: color)
            port.paint(Rect(top: inner.top, left: inner.right, bottom: inner.bottom, right: outer.right), color: color)
        }
        let top = content.top - structure.top, side = content.left - structure.left
        guard top > 0 else { return }
        port.paint(Rect(top: structure.top, left: structure.left, bottom: content.top, right: structure.right), color: .white)
        port.paint(Rect(top: content.bottom, left: structure.left, bottom: structure.bottom, right: structure.right), color: .white)
        port.paint(Rect(top: content.top, left: structure.left, bottom: content.bottom, right: content.left), color: .white)
        port.paint(Rect(top: content.top, left: content.right, bottom: content.bottom, right: structure.right), color: .white)
        ring(structure, 1, .black)
        if side >= 6 {
            ring(structure.insetBy(dh: 3, dv: 3), 2, .black)
        } else if top > 10 {
            // A title bar: a line under it.
            port.paint(Rect(top: content.top - 1, left: structure.left, bottom: content.top, right: structure.right), color: .black)
        }
    }

    private func draw(_ frame: PlatinumDocumentFrame, structure: Rect, title: [UInt8], in port: Port,
                      fonts: FontRegistry) {
        var frame = frame
        let width = port.textWidth(macRoman: title, fonts: fonts)
        // "untitled" had a break of 56 pixels in Charcoal, about six to either side of it.
        frame.titleGap = title.isEmpty ? 0 : Int16(clamping: width + 12)
        frame.draw(structure: structure, in: port)
        let area = frame.titleArea(of: structure)
        guard !area.isEmpty else { return }
        port.foreColor = frame.isActive ? .black : RGBColor(red8: 0x77, green8: 0x77, blue8: 0x77)
        port.move(to: Point(v: structure.top &+ 15, h: area.left &+ 6))
        fonts.drawText(macRoman: title, in: port)
    }

    /// What NewWindow is passed, or a 'WIND' resource holds.
    private struct Template {
        var bounds: Rect
        var title: PascalString
        var procID: Int16
        var isVisible: Bool
        var hasGoAway: Bool
        var referenceConstant: UInt32

        init(bounds: Rect, title: PascalString, procID: Int16, isVisible: Bool, hasGoAway: Bool,
             referenceConstant: UInt32) {
            (self.bounds, self.title, self.procID) = (bounds, title, procID)
            (self.isVisible, self.hasGoAway, self.referenceConstant) = (isVisible, hasGoAway, referenceConstant)
        }

        /// The bounds, procID, visible and goAway words, refCon and title. A positioning word may follow
        /// the title, and is not followed: the window is where its bounds say.
        init?(resource bytes: [UInt8]) {
            guard bytes.count >= 19, bytes.count >= 19 + Int(bytes[18]) else { return nil }
            func word(_ offset: Int) -> Int16 { Int16(bitPattern: UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])) }
            self.init(bounds: Rect(top: word(0), left: word(2), bottom: word(4), right: word(6)),
                      title: PascalString(bytes: Array(bytes[19 ..< 19 + Int(bytes[18])])),
                      procID: word(8), isVisible: bytes[10] != 0, hasGoAway: bytes[12] != 0,
                      referenceConstant: GuestPortCodec.long(bytes, 14))
        }
    }

    /// Nil for a window definition Graphite doesn't have. `behind` is -1 for in front of all windows,
    /// and nil for behind them all.
    private func newWindow(_ template: Template, storage: UInt32, behind: UInt32, color: Bool,
                           _ heap: inout GuestHeap) throws(MacError) -> UInt32? {
        // The floating window definition, WDEF 124, isn't one Graphite has: its windows are laid out
        // as noGrowDocProc's, keeping their own variant.
        // Nor is a definition the program brings itself as 68k code, which can't be run: such a window
        // gets the same stand-in.
        let isFloating = template.procID >> 4 == 124 || template.procID >> 4 > 1
        guard let definition = ClassicWindowDefinition(procID: isFloating ? 4 : template.procID) else { return nil }
        let variant = isFloating ? template.procID & 0x0F : definition.variant
        var (bounds, title, goAway) = (template.bounds, template.title, template.hasGoAway)
        // A stand-in's title bar may be taller than the definition's own: it is kept below the menu bar.
        if template.procID >> 4 > 1, template.procID >> 4 != 124, bounds.top < 42 {
            bounds = bounds.offsetBy(dh: 0, dv: 42 - bounds.top)
        }
        let kind = definition.kind(goAway: goAway)
        let window = try manager.newWindow(windowClass: kind.windowClass, attributes: kind.attributes,
                                           bounds: bounds, title: title, definition: definition)
        var record = GuestWindowRecord()
        record.port = GrafPortRecord(baseAddress: GuestQuickDrawGlobals.screenAddress,
                                     rowBytes: UInt16(GuestQuickDrawGlobals.screenRowBytes),
                                     bounds: GuestQuickDrawGlobals.screenBounds)
        // A window's port starts with the application font.
        record.port.text.font = 1
        record.port.visibleRegion = try Self.newRegion(&heap)
        record.port.clipRegion = try Self.newRegion(&heap)
        try GuestRegionManager.store(Region(rect: Rect(top: -32767, left: -32767, bottom: 32767, right: 32767)),
                                     in: record.port.clipRegion, &heap)
        record.structureRegion = try Self.newRegion(&heap)
        record.contentRegion = try Self.newRegion(&heap)
        record.updateRegion = try Self.newRegion(&heap)
        record.titleHandle = heap.newHandle(size: 1, clear: true)
        guard record.titleHandle != 0 else { throw .memoryFull }
        record.definitionProc = try definitionHandle(&heap)
        record.hasGoAway = definition.recordsGoAway(goAway)
        record.zooms = definition.zooms
        if definition.zooms {
            // WStateData: the user state, where the window is, and the standard state it zooms out to.
            record.dataHandle = heap.loadedHandle(bytes: GuestPortCodec.bytes(window.uncollapsedContentBounds)
                                                  + GuestPortCodec.bytes(window.standardState))
            guard record.dataHandle != 0 else { throw .memoryFull }
        }
        record.referenceConstant = template.referenceConstant
        let address = storage != 0 ? storage : heap.newPointer(size: Int32(GuestWindowRecord.byteCount), clear: true)
        guard address != 0 else { throw .memoryFull }
        try heap.memory.write(record.bytes, at: address)
        if color {
            // The same screen, named by a PixMap.
            let pixMap = try GuestPortCodec.newPixMap(base: GuestQuickDrawGlobals.screenAddress,
                                                      rowBytes: UInt16(GuestQuickDrawGlobals.screenRowBytes),
                                                      bounds: GuestQuickDrawGlobals.screenBounds,
                                                      depth: GuestQuickDrawGlobals.screenDepth, &heap)
            try GuestPortCodec.initializeColor(at: address, pixMapHandle: pixMap, portRect: record.port.portRect,
                                               visibleRegion: record.port.visibleRegion,
                                               clipRegion: record.port.clipRegion, font: 1, &heap)
        }
        // The document windows, procIDs 0, 4, 8 and 12, share the captured frame; a movable dialog, 5, has it
        // without the boxes.
        let isDocument = !isFloating && [0, 4, 5, 8, 12].contains(template.procID)
        let frame = isDocument
            ? PlatinumDocumentFrame(hasCloseBox: record.hasGoAway, hasZoomBox: definition.zooms) : nil
        entries[address] = Entry(window: window, variant: variant, ownsRecord: storage == 0,
                                 isColor: color, frame: frame)

        if behind != 0xFFFF_FFFF {
            let other = behind == 0 ? manager.windows.last : entries[behind]?.window
            if let other, other !== window { window.sendBehind(other) }
        }
        if template.isVisible { try show(address, window, &heap) }
        return address
    }

    private func dispose(_ address: UInt32, _ entry: Entry, _ record: GuestWindowRecord, freeing: Bool,
                         _ heap: inout GuestHeap, _ ports: inout GuestPorts) throws(MacError) {
        if entry.isColor {
            heap.disposeHandle(try GuestPortCodec.pixMapHandle(of: address, heap))
        }
        let wasFront = front == address
        entry.window.dispose()
        entries[address] = nil
        // No event is left for a window that has gone.
        if pendingDeactivate == address { pendingDeactivate = nil }
        if pendingActivate == address { pendingActivate = nil }
        if wasFront { try activate(front, replacing: nil, &heap) }
        ports.forget(address)
        for handle in [record.port.visibleRegion, record.port.clipRegion, record.structureRegion,
                       record.contentRegion, record.updateRegion, record.titleHandle, record.dataHandle] {
            heap.disposeHandle(handle)
        }
        if freeing, entry.ownsRecord { heap.disposePointer(address) }
    }

    /// Writes what the Window Manager holds into every window's record.
    private func synchronize(_ heap: inout GuestHeap, fonts: FontRegistry) throws(MacError) {
        let order = manager.windows
        for (index, window) in order.enumerated() {
            guard let pointer = address(of: window), let entry = entries[pointer] else { continue }
            var record = try self.record(at: pointer, heap)
            let content = window.uncollapsedContentBounds
            record.port.bounds = GuestQuickDrawGlobals.screenBounds.offsetBy(dh: 0 &- content.left, dv: 0 &- content.top)
            record.port.portRect = window.port.portRect
            record.isVisible = window.isVisible
            if window.isActive != entry.wasActive {
                record.isHighlighted = window.isActive
                entry.wasActive = window.isActive
            }
            record.nextWindow = index + 1 < order.count ? address(of: order[index + 1]) ?? 0 : 0
            try GuestRegionManager.store(window.port.visibleRegion, in: record.port.visibleRegion, &heap)
            let none = Region()
            try GuestRegionManager.store(window.isVisible ? window.structureRegion : none, in: record.structureRegion, &heap)
            try GuestRegionManager.store(window.isVisible ? window.contentRegion : none, in: record.contentRegion, &heap)
            try GuestRegionManager.store(window.isVisible ? window.updateRegion : none, in: record.updateRegion, &heap)

            let title = [UInt8(window.title.bytes.count)] + window.title.bytes
            heap.setHandleSize(record.titleHandle, Int32(title.count))
            // A full heap leaves the old block, which the new title may not fit.
            guard heap.handleSize(record.titleHandle) == title.count else { throw .memoryFull }
            try heap.memory.write(title, at: try heap.memory.load32(record.titleHandle))
            // The title is drawn in the system font.
            record.titleWidth = Int16(clamping: Port(portRect: .zero).textWidth(macRoman: window.title.bytes, fonts: fonts))
            if entry.isColor {
                // Only the window's own fields; its port is a color port, written through the codec.
                var port = try GuestPortCodec.read(pointer, heap)
                (port.bounds, port.portRect) = (record.port.bounds, record.port.portRect)
                try GuestPortCodec.write(port, at: pointer, &heap)
                try heap.memory.write(Array(record.bytes.dropFirst(GrafPortRecord.byteCount)),
                                      at: pointer &+ UInt32(GrafPortRecord.byteCount))
            } else {
                try heap.memory.write(record.bytes, at: pointer)
            }
        }
    }

    private func record(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> GuestWindowRecord {
        try GuestWindowRecord(bytes: try heap.memory.read(address, count: GuestWindowRecord.byteCount))
    }

    /// A window record's fields after its port, which stays as it is.
    private static func writeFields(_ record: GuestWindowRecord, at address: UInt32,
                                    _ heap: inout GuestHeap) throws(MacError) {
        try heap.memory.write(Array(record.bytes.dropFirst(GrafPortRecord.byteCount)),
                              at: address &+ UInt32(GrafPortRecord.byteCount))
    }

    private static func point(_ value: UInt32) -> Point {
        Point(v: Int16(truncatingIfNeeded: value >> 16), h: Int16(truncatingIfNeeded: value))
    }

    private static func newRegion(_ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        let handle = heap.newHandle(size: 10, clear: false)
        guard handle != 0 else { throw .memoryFull }
        try GuestRegionManager.store(Region(), in: handle, &heap)
        return handle
    }

    private static func rect(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> Rect {
        let bytes = try heap.memory.read(address, count: 8)
        func value(_ index: Int) -> Int16 { Int16(bitPattern: UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1])) }
        return Rect(top: value(0), left: value(2), bottom: value(4), right: value(6))
    }

    private static func string(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> PascalString {
        let length = try heap.memory.read(address, count: 1)[0]
        return PascalString(bytes: length == 0 ? [] : try heap.memory.read(address + 1, count: Int(length)))
    }
}
