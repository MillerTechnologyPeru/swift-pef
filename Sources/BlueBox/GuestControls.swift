import CMORA
import Graphite

/// The guest's controls: each is a record in guest memory, laid out as Mac OS 9.2.2's (Graphite's
/// ReferenceTests/Retro68, ControlRecordCapture.c), in its window's control list, newest first. The record is
/// what is kept, since a program may write it itself; Graphite's `Control` decides how calls change it.
/// Scroll bars are drawn as Graphite's `PlatinumScrollBar` draws them and the other standard kinds as its
/// `Control` does, when a call changes one or asks for it. A control of a definition the program brings
/// itself ('CDEF') is kept and answered for here; its definition draws it (`GuestControlDefinitions`).
struct GuestControls {
    static let symbols: Set<String> = [
        "NewControl", "GetNewControl", "DisposeControl", "KillControls", "ShowControl", "HideControl",
        "HiliteControl", "GetControlValue", "SetControlValue", "GetControlMinimum", "SetControlMinimum",
        "GetControlMaximum", "SetControlMaximum", "GetControlReference", "SetControlReference",
        "GetControlTitle", "SetControlTitle", "MoveControl", "SizeControl", "GetControlVariant", "Draw1Control",
        "TestControl", "DrawControls", "UpdateControls",
    ]

    /// The size of a control's data handle. Mac OS 9.2.2's sizes weren't measured.
    static let dataByteCount: Int32 = 64

    /// Where a window's record holds its control list.
    private static let listOffset: UInt32 = 140

    /// The part of a control that is held down, which is drawn darker until the button is released.
    var pressed: (control: UInt32, part: ControlPart)?

    /// Each control's variation code.
    private var variants: [UInt32: Int16] = [:]
    /// Each control's standard kind, by its data handle, which its record carries. A control of the
    /// program's own definition has none.
    private var kinds: [UInt32: ControlKind] = [:]
    /// Each control's data handle.
    private var dataHandles: [UInt32: UInt32] = [:]
    /// The menu of each pop-up menu control that has one, by its data handle: its chosen item's text is
    /// what the control shows.
    var popUpMenus: [UInt32: Menu] = [:]
    /// The fonts a pop-up's text is drawn with.
    var fonts: FontRegistry?
    /// The 'CDEF' of each control whose definition is the program's own.
    private var customDefinitions: [UInt32: Int16] = [:]

    /// The standard kind a definition ID names: Graphite's, and the pop-up menu's other variants.
    static func kind(definitionID: Int16) -> ControlKind? {
        (1008 ... 1023).contains(definitionID) ? .popUpMenu : ControlKind(definitionID: definitionID)
    }
    /// The stand-in control definition: there is none in the guest to call.
    private var definition: UInt32 = 0

    /// Returns false for a control or window this didn't make, and a control that isn't a scroll bar.
    mutating func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                           windows: GuestWindows, resources: ResourceChain) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(8)) }
        let short = { (index: Int) in Int16(truncatingIfNeeded: a[index]) }
        heap.memory.clearFault()
        do throws(MacError) {
            switch symbol {
            case "NewControl":
                // NewControl(window, boundsRect, title, visible, value, min, max, procID, refCon): the ninth
                // argument is on the stack.
                guard windows.contains(a[0]) else { return false }
                let bytes = try heap.memory.read(a[1], count: 8)
                func word(_ offset: Int) -> Int16 { Int16(bitPattern: GuestPortCodec.word(bytes, offset)) }
                var record = GuestControlRecord()
                record.owner = a[0]
                record.bounds = Rect(top: word(0), left: word(2), bottom: word(4), right: word(6))
                record.title = try Self.string(at: a[2], heap)
                record.isVisible = a[3] & 0xFF != 0
                (record.value, record.minimum, record.maximum) = (short(4), short(5), short(6))
                record.referenceConstant = try heap.memory.load32(frame.callerSP &+ 56)
                let handle = try add(record, definitionID: short(7), &heap)
                frame.returnGPR = handle
                drawControl(try self.record(handle, heap), in: windows)
            case "GetNewControl":
                // GetNewControl(controlID, owner): nil for a template that isn't there.
                frame.returnGPR = 0
                guard windows.contains(a[1]) else { return false }
                guard let bytes = try? resources.get(type: "CNTL", id: short(0)).bytes, bytes.count >= 22 else { return true }
                // A 'CNTL': bounds, value, visible and a filler byte, maximum, minimum, definition ID,
                // reference constant and title.
                func word(_ offset: Int) -> Int16 { Int16(bitPattern: GuestPortCodec.word(bytes, offset)) }
                var record = GuestControlRecord()
                record.owner = a[1]
                record.bounds = Rect(top: word(0), left: word(2), bottom: word(4), right: word(6))
                (record.value, record.maximum, record.minimum) = (word(8), word(12), word(14))
                record.isVisible = bytes[10] != 0
                record.referenceConstant = GuestPortCodec.long(bytes, 18)
                let length = bytes.count > 22 ? min(Int(bytes[22]), bytes.count - 23) : 0
                record.title = PascalString(bytes: length > 0 ? Array(bytes[23 ..< 23 + length]) : [])
                let handle = try add(record, definitionID: word(16), &heap)
                frame.returnGPR = handle
                drawControl(try self.record(handle, heap), in: windows)
            case "KillControls":
                guard windows.contains(a[0]) else { return false }
                try killControls(of: a[0], &heap)
            case "DrawControls", "UpdateControls":
                // DrawControls(window) and UpdateControls(window, updateRgn): the window's controls, the
                // oldest first. All of them are drawn, not only those the region touches.
                guard windows.contains(a[0]) else { return false }
                var handles: [UInt32] = []
                var next = try heap.memory.load32(a[0] &+ Self.listOffset)
                while variants[next] != nil, handles.count < variants.count {
                    handles.append(next)
                    next = try self.record(next, heap).nextControl
                }
                for handle in handles.reversed() { drawControl(try self.record(handle, heap), in: windows) }
            default:
                guard let variant = variants[a[0]] else { return false }
                var record = try self.record(a[0], heap)
                let before = record
                let control = model(record)
                switch symbol {
                case "TestControl":
                    // TestControl(control, point), the point passed by value, v high.
                    let point = Point(v: Int16(truncatingIfNeeded: a[1] >> 16), h: short(1))
                    frame.returnGPR = UInt32(part(at: point, of: record).rawValue)
                    return true
                case "Draw1Control":
                    drawControl(record, in: windows)
                    return true
                case "DisposeControl":
                    if record.isVisible { Self.erase(record, in: windows) }
                    try dispose(a[0], &heap)
                    return true
                case "GetControlValue": frame.returnGPR = UInt32(bitPattern: Int32(record.value))
                case "GetControlMinimum": frame.returnGPR = UInt32(bitPattern: Int32(record.minimum))
                case "GetControlMaximum": frame.returnGPR = UInt32(bitPattern: Int32(record.maximum))
                case "GetControlReference": frame.returnGPR = record.referenceConstant
                case "GetControlVariant": frame.returnGPR = UInt32(UInt16(bitPattern: variant))
                case "GetControlTitle":
                    try heap.memory.write([UInt8(record.title.bytes.count)] + record.title.bytes, at: a[1])
                case "ShowControl": record.isVisible = true
                case "HideControl": record.isVisible = false
                case "HiliteControl": record.hilite = UInt8(truncatingIfNeeded: a[1])
                case "SetControlReference": record.referenceConstant = a[1]
                case "SetControlTitle": record.title = try Self.string(at: a[1], heap)
                case "SetControlValue":
                    control.setValue(Int32(short(1)))
                    Self.store(control, in: &record)
                case "SetControlMinimum":
                    control.minimum = Int32(short(1))
                    Self.store(control, in: &record)
                case "SetControlMaximum":
                    control.maximum = Int32(short(1))
                    Self.store(control, in: &record)
                case "MoveControl":
                    control.move(h: short(1), v: short(2))
                    record.bounds = control.bounds
                default:
                    // SizeControl(control, w, h), the top left kept; the guest's numbers may wrap.
                    record.bounds.right = record.bounds.left &+ short(1)
                    record.bounds.bottom = record.bounds.top &+ short(2)
                }
                try write(record, to: a[0], &heap)
                switch symbol {
                case "HideControl", "MoveControl", "SizeControl":
                    // Where it was, then where it is now, if it still shows.
                    var old = before
                    old.isVisible = false
                    if before.isVisible { Self.erase(old, in: windows) }
                    drawControl(record, in: windows)
                case "ShowControl", "HiliteControl", "SetControlValue", "SetControlMinimum", "SetControlMaximum":
                    drawControl(record, in: windows)
                default:
                    break
                }
            }
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
        }
        return true
    }

    /// Disposes of a window's controls, as disposing of the window does.
    mutating func killControls(of window: UInt32, _ heap: inout GuestHeap) throws(MacError) {
        // The list is the program's to write, so no more are followed than were made.
        for _ in 0 ..< variants.count {
            let handle = try heap.memory.load32(window &+ Self.listOffset)
            guard variants[handle] != nil else { return }
            try dispose(handle, &heap)
        }
    }

    private mutating func add(_ template: GuestControlRecord, definitionID: Int16,
                              _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        if definition == 0 {
            definition = heap.newHandle(size: 4, clear: true)
            guard definition != 0 else { throw .memoryFull }
        }
        var record = template
        record.definitionProc = definition
        // The definition's own data. A program that knows the standard definition's may write there (one
        // puts a procedure 28 bytes into a scroll bar's), so it has room, though nothing here reads it.
        record.dataHandle = heap.newHandle(size: Self.dataByteCount, clear: true)
        let handle = heap.newHandle(size: Int32(record.bytes.count), clear: false)
        guard record.dataHandle != 0, handle != 0 else { throw .memoryFull }
        record.nextControl = try heap.memory.load32(record.owner &+ Self.listOffset)
        try heap.memory.write(record.bytes, at: try heap.memory.load32(handle))
        try heap.memory.write(GuestPortCodec.bytes(handle), at: record.owner &+ Self.listOffset)
        variants[handle] = definitionID & 0x0F
        kinds[record.dataHandle] = Self.kind(definitionID: definitionID)
        dataHandles[handle] = record.dataHandle
        if kinds[record.dataHandle] == nil { customDefinitions[handle] = definitionID >> 4 }
        return handle
    }

    private mutating func dispose(_ handle: UInt32, _ heap: inout GuestHeap) throws(MacError) {
        let record = try record(handle, heap)
        // Unlink it: the list's head, or the control before it, names it.
        var link = record.owner &+ Self.listOffset
        for _ in 0 ..< variants.count {
            let next = try heap.memory.load32(link)
            if next == handle {
                try heap.memory.write(GuestPortCodec.bytes(record.nextControl), at: link)
                break
            }
            guard variants[next] != nil else { break }
            link = try heap.memory.load32(next)
        }
        heap.disposeHandle(record.dataHandle)
        heap.disposeHandle(handle)
        variants[handle] = nil
        dataHandles[handle] = nil
        customDefinitions[handle] = nil
        kinds[record.dataHandle] = nil
        popUpMenus[record.dataHandle] = nil
    }

    private func record(_ handle: UInt32, _ heap: GuestHeap) throws(MacError) -> GuestControlRecord {
        let pointer = try heap.memory.load32(handle)
        let fixed = GuestControlRecord.fixedByteCount
        let length = Int(try heap.memory.read(pointer &+ UInt32(fixed), count: 1)[0])
        return try GuestControlRecord(bytes: try heap.memory.read(pointer, count: fixed + 1 + length))
    }

    private func write(_ record: GuestControlRecord, to handle: UInt32,
                       _ heap: inout GuestHeap) throws(MacError) {
        let bytes = record.bytes
        if heap.handleSize(handle) != Int32(bytes.count) {
            heap.setHandleSize(handle, Int32(bytes.count))
            // A full heap leaves the old block, which a longer title doesn't fit.
            guard heap.handleSize(handle) == Int32(bytes.count) else { throw .memoryFull }
        }
        try heap.memory.write(bytes, at: try heap.memory.load32(handle))
    }

    /// The part of a scroll bar a point of its window is on, where `PlatinumScrollBar` draws it: both arrows
    /// together at the bar's end. A bar that is hidden, dimmed or has nothing to scroll has no parts.
    ///
    /// Another standard control answers as Graphite's does; one of the program's own definition has no
    /// parts here: its definition is asked (`GuestControlDefinitions`).
    func part(at point: Point, of record: GuestControlRecord) -> ControlPart {
        guard let kind = kinds[record.dataHandle] else { return .none }
        guard kind != .scrollBar else { return Self.scrollBarPart(at: point, of: record) }
        guard record.isVisible, record.hilite < 254 else { return .none }
        return model(record).hitTest(point)
    }

    static func scrollBarPart(at point: Point, of record: GuestControlRecord) -> ControlPart {
        let bounds = record.bounds
        guard record.isVisible, record.hilite < 254, record.maximum > record.minimum,
              bounds.contains(point) else { return .none }
        let isVertical = bounds.height >= bounds.width
        let length = isVertical ? bounds.height : bounds.width
        let along = isVertical ? Int(point.v) - Int(bounds.top) : Int(point.h) - Int(bounds.left)
        if along >= length - 16 { return .downButton }
        if along >= length - 31 { return .upButton }
        let bar = PlatinumScrollBar(value: Int32(record.value), minimum: Int32(record.minimum),
                                    maximum: Int32(record.maximum))
        // A bar too short for a thumb has only its arrows.
        guard let thumb = bar.thumbOffset(length: length) else { return .none }
        if along < thumb { return .pageUp }
        return along < thumb + 17 ? .thumb : .pageDown
    }

    /// A control's record, nil for a handle this didn't make.
    func record(of control: UInt32, _ heap: GuestHeap) -> GuestControlRecord? {
        guard variants[control] != nil else { return nil }
        return try? record(control, heap)
    }

    func part(at point: Point, of control: UInt32, _ heap: GuestHeap) -> ControlPart {
        guard let record = record(of: control, heap) else { return .none }
        return part(at: point, of: record)
    }

    /// The ID of the 'CDEF' of a control whose definition is the program's own, nil for a standard control.
    func customDefinition(of control: UInt32) -> Int16? { customDefinitions[control] }

    func variant(of control: UInt32) -> Int16? { variants[control] }

    func isPopUp(_ record: GuestControlRecord) -> Bool { kinds[record.dataHandle] == .popUpMenu }

    /// A window's controls, the newest first, as its list has them.
    func handles(of window: UInt32, _ heap: GuestHeap) -> [UInt32] {
        var handles: [UInt32] = []
        var next = (try? heap.memory.load32(window &+ Self.listOffset)) ?? 0
        while variants[next] != nil, handles.count < variants.count, let record = try? record(next, heap) {
            handles.append(next)
            next = record.nextControl
        }
        return handles
    }

    /// Names the handle of a control's definition in its record.
    mutating func setDefinition(_ definition: UInt32, of control: UInt32, _ heap: inout GuestHeap) {
        guard var record = record(of: control, heap) else { return }
        record.definitionProc = definition
        try? write(record, to: control, &heap)
    }

    /// contrlHilite, without drawing.
    mutating func setHilite(_ hilite: UInt8, of control: UInt32, _ heap: inout GuestHeap) {
        guard var record = record(of: control, heap) else { return }
        record.hilite = hilite
        try? write(record, to: control, &heap)
    }

    /// Whether a pointer is what the stand-in control definition's handle holds, which a program that calls a
    /// control's definition itself reaches.
    func isDefinitionProcedure(_ pointer: UInt32, _ heap: GuestHeap) -> Bool {
        definition != 0 && (try? heap.memory.load32(definition)) == pointer
    }

    /// What the definition's thumbCntl message writes for a drag of the thumb that began at a point: an
    /// IndicatorDragConstraint. The limit is where the mouse may be, its top (or left) where the thumb would be
    /// at the minimum and its length one more than the thumb's travel; then how far the mouse may stray
    /// (24 pixels, not measured on a Mac), and the axis.
    static func thumbConstraint(of record: GuestControlRecord, from start: Point) -> [UInt8]? {
        guard let (isVertical, offset, travel) = thumbTravel(of: record) else { return nil }
        let bounds = record.bounds
        let limit = isVertical
            ? Rect(top: start.v &- Int16(offset), left: bounds.left,
                   bottom: start.v &- Int16(offset) &+ Int16(travel + 1), right: bounds.right)
            : Rect(top: bounds.top, left: start.h &- Int16(offset),
                   bottom: bounds.bottom, right: start.h &- Int16(offset) &+ Int16(travel + 1))
        // hAxisOnly is 1 and vAxisOnly 2.
        let axis: Int16 = isVertical ? 2 : 1
        var words: [Int16] = []
        for rect in [limit, slop(of: record)] { words += [rect.top, rect.left, rect.bottom, rect.right] }
        words.append(axis)
        return words.flatMap { GuestPortCodec.bytes(UInt16(bitPattern: $0)) }
    }

    /// The value a thumb dragged from one point to another leaves; nil if there is no thumb or the mouse
    /// strayed too far.
    static func value(draggingThumbOf record: GuestControlRecord, from start: Point, to end: Point) -> Int16? {
        guard let (isVertical, offset, travel) = thumbTravel(of: record), travel > 0,
              slop(of: record).contains(end) else { return nil }
        let delta = isVertical ? Int(end.v) - Int(start.v) : Int(end.h) - Int(start.h)
        let span = Int(record.maximum) - Int(record.minimum)
        let place = min(max(offset + delta, 0), travel)
        return Int16(truncatingIfNeeded: Int(record.minimum) + (place * span + travel / 2) / travel)
    }

    /// Moves a scroll bar's value with its thumb, and redraws it.
    mutating func dragThumb(_ control: UInt32, from start: Point, to end: Point, _ heap: inout GuestHeap,
                            windows: GuestWindows) -> Bool {
        guard var record = record(of: control, heap),
              let value = Self.value(draggingThumbOf: record, from: start, to: end) else { return false }
        record.value = value
        do throws(MacError) { try write(record, to: control, &heap) } catch { heap.keepMemoryFault() }
        drawControl(record, in: windows)
        return true
    }

    private static func thumbTravel(of record: GuestControlRecord) -> (isVertical: Bool, offset: Int, travel: Int)? {
        let isVertical = record.bounds.height >= record.bounds.width
        let length = isVertical ? record.bounds.height : record.bounds.width
        let bar = PlatinumScrollBar(value: Int32(record.value), minimum: Int32(record.minimum),
                                    maximum: Int32(record.maximum))
        guard let offset = bar.thumbOffset(length: length) else { return nil }
        return (isVertical, offset, length - 47)
    }

    private static func slop(of record: GuestControlRecord) -> Rect {
        let bounds = record.bounds
        return Rect(top: bounds.top &- 24, left: bounds.left &- 24, bottom: bounds.bottom &+ 24, right: bounds.right &+ 24)
    }

    /// Draws a control, with the part that is held down darkened. Mac OS 9.2.2's pressed parts weren't
    /// captured, so this is a stand-in look: the part's pixels at 60 percent.
    func drawControl(_ record: GuestControlRecord, in windows: GuestWindows) {
        guard let kind = kinds[record.dataHandle] else { return }
        guard kind == .scrollBar else {
            guard record.isVisible, let (port, origin) = windows.contentPort(of: record.owner) else { return }
            if let menu = popUpMenus[record.dataHandle] {
                Self.drawPopUp(record.bounds.offsetBy(dh: origin.h, dv: origin.v), in: port, fonts: fonts,
                               text: menu.items.indices.contains(Int(record.value) - 1)
                                   ? menu.items[Int(record.value) - 1].text.bytes : [])
                return
            }
            // Graphite draws in the owner's coordinates; the port here is the screen's.
            let control = model(record, at: origin)
            if let pressed, pressed.part != .none, variants.keys.contains(pressed.control),
               dataHandles[pressed.control] == record.dataHandle {
                control.hilite(pressed.part)
            }
            control.draw(in: port)
            return
        }
        Self.draw(record, in: windows)
        guard let pressed, pressed.part != .none, variants.keys.contains(pressed.control),
              let (port, origin) = windows.contentPort(of: record.owner), let pixels = port.pixels,
              let rect = Self.rect(of: pressed.part, in: record),
              pixels.format == .argb32 else { return }
        let global = rect.offsetBy(dh: origin.h, dv: origin.v)
        for v in global.top ..< global.bottom {
            for h in global.left ..< global.right {
                guard let value = pixels.value(at: Point(v: v, h: h)) else { continue }
                let channels = [(value >> 16) & 0xFF, (value >> 8) & 0xFF, value & 0xFF].map { $0 * 6 / 10 }
                pixels.setValue(value & 0xFF00_0000 | channels[0] << 16 | channels[1] << 8 | channels[2], at: Point(v: v, h: h))
            }
        }
    }

    /// A pop-up menu's box as the standard definition drew it before the Appearance Manager: framed in
    /// black with a shadow to the right and below, its chosen item's text, and a triangle pointing down.
    private static func drawPopUp(_ bounds: Rect, in port: Port, fonts: FontRegistry?, text: [UInt8]) {
        let box = Rect(top: bounds.top, left: bounds.left, bottom: bounds.bottom - 1, right: bounds.right - 1)
        port.paint(Rect(top: box.top + 2, left: box.right, bottom: box.bottom + 1, right: box.right + 1), color: .black)
        port.paint(Rect(top: box.bottom, left: box.left + 2, bottom: box.bottom + 1, right: box.right + 1), color: .black)
        port.paint(box, color: .black)
        port.paint(box.insetBy(dh: 1, dv: 1), color: .white)
        let middle = box.top + Int16(box.height / 2)
        for row in Int16(0) ..< 6 {
            let left = box.right - 18 + row
            port.paint(Rect(top: middle - 3 + row, left: left, bottom: middle - 2 + row, right: left + 11 - row * 2), color: .black)
        }
        guard let fonts else { return }
        let all = port.clipRegion
        port.clipRegion = all.intersection(Region(rect: Rect(top: box.top + 1, left: box.left + 1, bottom: box.bottom - 1,
                                                            right: box.right - 22)))
        port.foreColor = .black
        port.move(to: Point(v: box.bottom - 5, h: box.left + 8))
        fonts.drawText(macRoman: text, in: port)
        port.clipRegion = all
    }

    /// Where a part of a scroll bar is in its own coordinates: an arrow, or the thumb. The pages aren't
    /// shown pressed.
    static func rect(of part: ControlPart, in record: GuestControlRecord) -> Rect? {
        let bounds = record.bounds
        let isVertical = bounds.height >= bounds.width
        let length = isVertical ? bounds.height : bounds.width
        func rect(_ from: Int, _ to: Int) -> Rect {
            isVertical ? Rect(top: bounds.top &+ Int16(from), left: bounds.left, bottom: bounds.top &+ Int16(to), right: bounds.right)
                       : Rect(top: bounds.top, left: bounds.left &+ Int16(from), bottom: bounds.bottom, right: bounds.left &+ Int16(to))
        }
        switch part {
        case .downButton: return rect(length - 16, length)
        case .upButton: return rect(length - 31, length - 16)
        case .thumb:
            guard let (_, offset, _) = thumbTravel(of: record) else { return nil }
            return rect(offset, offset + 17)
        default: return nil
        }
    }

    /// Draws a visible control of a window that is shown.
    private static func draw(_ record: GuestControlRecord, in windows: GuestWindows) {
        guard record.isVisible, let (port, origin) = windows.contentPort(of: record.owner) else { return }
        let appearance: PlatinumScrollBar.Appearance = switch record.hilite {
        case 254: .disabled
        case 255: .inactive
        default: .active
        }
        PlatinumScrollBar(appearance: appearance, value: Int32(record.value), minimum: Int32(record.minimum),
                          maximum: Int32(record.maximum))
            .draw(bounds: record.bounds.offsetBy(dh: origin.h, dv: origin.v), in: port)
    }

    /// Fills where a control was with white, and has its window draw there again: what the control
    /// covered is the program's to bring back.
    private static func erase(_ record: GuestControlRecord, in windows: GuestWindows) {
        guard let (port, origin) = windows.contentPort(of: record.owner) else { return }
        port.paint(record.bounds.offsetBy(dh: origin.h, dv: origin.v), color: .white)
        windows.invalidate(record.bounds, in: record.owner)
    }

    /// Graphite's control for a record, its rectangle moved by an origin. One of the program's own
    /// definition is a user pane: it keeps a value between its limits and draws nothing.
    private func model(_ record: GuestControlRecord, at origin: Point = .zero) -> Control {
        let control = Control(kind: kinds[record.dataHandle] ?? .userPane,
                              bounds: record.bounds.offsetBy(dh: origin.h, dv: origin.v), title: record.title)
        control.maximum = Int32(record.maximum)
        control.minimum = Int32(record.minimum)
        control.value = Int32(record.value)
        // HiliteControl's 255 and 254 dim a control: it can't be used.
        if record.hilite >= 254 { control.disable() }
        if let items = popUpMenus[record.dataHandle]?.items, items.indices.contains(Int(record.value) - 1) {
            control.text = items[Int(record.value) - 1].text.bytes
        }
        return control
    }

    private static func store(_ control: Control, in record: inout GuestControlRecord) {
        record.value = Int16(truncatingIfNeeded: control.value)
        record.minimum = Int16(truncatingIfNeeded: control.minimum)
        record.maximum = Int16(truncatingIfNeeded: control.maximum)
    }

    private static func string(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> PascalString {
        let length = try heap.memory.read(address, count: 1)[0]
        return PascalString(bytes: length == 0 ? [] : try heap.memory.read(address &+ 1, count: Int(length)))
    }
}
