import CMORA
import Graphite

/// The guest's windows: Graphite's Window Manager holds them, and after each call every window's record
/// in guest memory is brought up to date with it, laid out and filled as Mac OS 9.2.2 did (Graphite's
/// ReferenceTests/Retro68, WindowRecordCapture.c). Fields the program may write itself (the port's pen
/// and text, windowKind, refCon, clipRgn) are left as they are. There is no window definition procedure
/// in the guest, but programs call a window's through windowDefProc (to have its regions recalculated), so
/// the field holds a stand-in that CallUniversalProc answers itself. dataHandle is nil.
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

        init(window: Window, variant: Int16, ownsRecord: Bool, isColor: Bool) {
            (self.window, self.variant, self.ownsRecord, self.isColor) = (window, variant, ownsRecord, isColor)
        }
    }

    /// Whether an address is a window this made.
    func contains(_ address: UInt32) -> Bool { entries[address] != nil }

    private let manager: WindowManager
    private var entries: [UInt32: Entry] = [:]
    /// The stand-in window definition: a locked handle, and the address of its block.
    private var definition: (handle: UInt32, code: UInt32)?

    /// Whether an address is the stand-in window definition's. Calling it has nothing to do: the Window
    /// Manager's regions are always up to date.
    func isDefinitionProcedure(_ address: UInt32) -> Bool { address != 0 && address == definition?.code }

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
    }

    static let symbols: Set<String> = [
        "NewWindow", "DisposeWindow", "CloseWindow", "FrontWindow", "ShowWindow", "HideWindow", "ShowHide",
        "SelectWindow", "SendBehind", "HiliteWindow", "MoveWindow", "SizeWindow", "SetWTitle", "GetWTitle",
        "SetWRefCon", "GetWRefCon", "GetWVariant", "BeginUpdate", "EndUpdate", "InvalRect", "ValidRect",
        "InvalRgn", "ValidRgn", "NewCWindow", "FindWindow", "DragWindow", "TrackGoAway", "LMGetWindowList",
        "GetNewWindow", "GetNewCWindow",
    ]

    /// The frontmost shown window's content box on the screen and its title, for a host that shows the
    /// program's window by itself.
    var shownWindow: (content: Rect, title: [UInt8])? {
        manager.windows.first { $0.isVisible }.map { ($0.uncollapsedContentBounds, $0.title.bytes) }
    }

    /// The frontmost window with something to redraw, for an update event.
    var windowNeedingUpdate: UInt32? {
        manager.windows.first { $0.isVisible && !$0.updateRegion.isEmpty }.flatMap { address(of: $0) }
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
                frame.returnGPR = window
            case "GetNewWindow", "GetNewCWindow":
                // GetNewWindow(windowID, wStorage, behind): nil for a template that isn't there.
                frame.returnGPR = 0
                guard let bytes = try? resources?.get(type: "WIND", id: Int16(truncatingIfNeeded: a[0])).bytes,
                      let template = Template(resource: bytes) else { return true }
                guard let window = try newWindow(template, storage: a[1], behind: a[2],
                                                 color: symbol == "GetNewCWindow", &heap) else { return false }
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
                case "TrackGoAway":
                    guard !input.buttonDown else { return false }
                    let point = input.mouse == .zero ? Self.point(a[1]) : input.mouse
                    frame.returnGPR = window.isTracking(.closeBox, at: point) ? 1 : 0
                case "DisposeWindow", "CloseWindow":
                    try dispose(a[0], entry, record, freeing: symbol == "DisposeWindow", &heap, &ports)
                case "ShowWindow":
                    // ShowWindow doesn't reorder; the front window becomes the active one.
                    window.showHide(true)
                    if manager.frontWindow === window { window.activate(true) }
                case "HideWindow": window.hide()
                case "ShowHide": window.showHide(a[1] & 0xFF != 0)
                case "SelectWindow": if window.isVisible { window.select() }
                case "SendBehind":
                    // Behind no window is behind them all.
                    if let other = a[1] == 0 ? manager.windows.last : entries[a[1]]?.window { window.sendBehind(other) }
                case "HiliteWindow":
                    record.isHighlighted = a[1] & 0xFF != 0
                    try Self.writeFields(record, at: a[0], &heap)
                case "MoveWindow":
                    window.move(h: Int16(truncatingIfNeeded: a[1]), v: Int16(truncatingIfNeeded: a[2]),
                                front: a[3] & 0xFF != 0)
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
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
        }
        return true
    }

    private func address(of window: Window) -> UInt32? {
        entries.first { $0.value.window === window }?.key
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
        let isFloating = template.procID >> 4 == 124
        guard let definition = ClassicWindowDefinition(procID: isFloating ? 4 : template.procID) else { return nil }
        let variant = isFloating ? template.procID & 0x0F : definition.variant
        let (bounds, title, goAway) = (template.bounds, template.title, template.hasGoAway)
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
        entries[address] = Entry(window: window, variant: variant, ownsRecord: storage == 0,
                                 isColor: color)

        if behind != 0xFFFF_FFFF {
            let other = behind == 0 ? manager.windows.last : entries[behind]?.window
            if let other, other !== window { window.sendBehind(other) }
        }
        if template.isVisible {
            window.showHide(true)
            if manager.frontWindow === window { window.activate(true) }
        }
        return address
    }

    private func dispose(_ address: UInt32, _ entry: Entry, _ record: GuestWindowRecord, freeing: Bool,
                         _ heap: inout GuestHeap, _ ports: inout GuestPorts) throws(MacError) {
        if entry.isColor {
            heap.disposeHandle(try GuestPortCodec.pixMapHandle(of: address, heap))
        }
        entry.window.dispose()
        entries[address] = nil
        ports.forget(address)
        for handle in [record.port.visibleRegion, record.port.clipRegion, record.structureRegion,
                       record.contentRegion, record.updateRegion, record.titleHandle] {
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
