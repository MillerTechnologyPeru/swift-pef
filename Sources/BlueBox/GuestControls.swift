import CMORA
import Graphite

/// The guest's controls: each is a record in guest memory, laid out as Mac OS 9.2.2's (Graphite's
/// ReferenceTests/Retro68, ControlRecordCapture.c), in its window's control list, newest first. The record is
/// what is kept, since a program may write it itself; Graphite's `Control` decides how calls change it.
/// Only scroll bars are served. They are drawn when a call changes one or asks for it, as Graphite's
/// `PlatinumScrollBar` draws them.
struct GuestControls {
    static let symbols: Set<String> = [
        "NewControl", "GetNewControl", "DisposeControl", "KillControls", "ShowControl", "HideControl",
        "HiliteControl", "GetControlValue", "SetControlValue", "GetControlMinimum", "SetControlMinimum",
        "GetControlMaximum", "SetControlMaximum", "GetControlReference", "SetControlReference",
        "GetControlTitle", "SetControlTitle", "MoveControl", "SizeControl", "GetControlVariant", "Draw1Control",
        "TestControl",
    ]

    /// Where a window's record holds its control list.
    private static let listOffset: UInt32 = 140

    /// Each control's variation code.
    private var variants: [UInt32: Int16] = [:]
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
                guard windows.contains(a[0]), ControlKind(definitionID: short(7)) == .scrollBar else { return false }
                let bytes = try heap.memory.read(a[1], count: 8)
                func word(_ offset: Int) -> Int16 { Int16(bitPattern: GuestPortCodec.word(bytes, offset)) }
                var record = GuestControlRecord()
                record.owner = a[0]
                record.bounds = Rect(top: word(0), left: word(2), bottom: word(4), right: word(6))
                record.title = try Self.string(at: a[2], heap)
                record.isVisible = a[3] & 0xFF != 0
                (record.value, record.minimum, record.maximum) = (short(4), short(5), short(6))
                record.referenceConstant = try heap.memory.load32(frame.callerSP &+ 56)
                frame.returnGPR = try add(record, variant: short(7) & 0x0F, &heap)
                Self.draw(record, in: windows)
            case "GetNewControl":
                // GetNewControl(controlID, owner): nil for a template that isn't there.
                frame.returnGPR = 0
                guard windows.contains(a[1]) else { return false }
                guard let bytes = try? resources.get(type: "CNTL", id: short(0)).bytes, bytes.count >= 22 else { return true }
                let procID = Int16(bitPattern: GuestPortCodec.word(bytes, 16))
                guard ControlKind(definitionID: procID) == .scrollBar,
                      let template = try? Control.make(bytes: bytes) else { return false }
                var record = GuestControlRecord()
                record.owner = a[1]
                record.bounds = template.bounds
                record.title = template.title
                record.isVisible = template.isVisible
                record.referenceConstant = UInt32(bitPattern: template.reference)
                Self.store(template, in: &record)
                frame.returnGPR = try add(record, variant: procID & 0x0F, &heap)
                Self.draw(record, in: windows)
            case "KillControls":
                guard windows.contains(a[0]) else { return false }
                try killControls(of: a[0], &heap)
            default:
                guard let variant = variants[a[0]] else { return false }
                var record = try self.record(a[0], heap)
                let before = record
                let control = Self.model(record)
                switch symbol {
                case "TestControl":
                    // TestControl(control, point), the point passed by value, v high.
                    let point = Point(v: Int16(truncatingIfNeeded: a[1] >> 16), h: short(1))
                    frame.returnGPR = UInt32(Self.part(at: point, of: record).rawValue)
                    return true
                case "Draw1Control":
                    Self.draw(record, in: windows)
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
                    Self.draw(record, in: windows)
                case "ShowControl", "HiliteControl", "SetControlValue", "SetControlMinimum", "SetControlMaximum":
                    Self.draw(record, in: windows)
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

    private mutating func add(_ template: GuestControlRecord, variant: Int16,
                              _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        if definition == 0 {
            definition = heap.newHandle(size: 4, clear: true)
            guard definition != 0 else { throw .memoryFull }
        }
        var record = template
        record.definitionProc = definition
        record.dataHandle = heap.newHandle(size: 0, clear: false)
        let handle = heap.newHandle(size: Int32(record.bytes.count), clear: false)
        guard record.dataHandle != 0, handle != 0 else { throw .memoryFull }
        record.nextControl = try heap.memory.load32(record.owner &+ Self.listOffset)
        try heap.memory.write(record.bytes, at: try heap.memory.load32(handle))
        try heap.memory.write(GuestPortCodec.bytes(handle), at: record.owner &+ Self.listOffset)
        variants[handle] = variant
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
    static func part(at point: Point, of record: GuestControlRecord) -> ControlPart {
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

    /// Fills where a control was with white.
    private static func erase(_ record: GuestControlRecord, in windows: GuestWindows) {
        guard let (port, origin) = windows.contentPort(of: record.owner) else { return }
        port.paint(record.bounds.offsetBy(dh: origin.h, dv: origin.v), color: .white)
    }

    private static func model(_ record: GuestControlRecord) -> Control {
        let control = Control(kind: .scrollBar, bounds: record.bounds, title: record.title)
        control.maximum = Int32(record.maximum)
        control.minimum = Int32(record.minimum)
        control.value = Int32(record.value)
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
