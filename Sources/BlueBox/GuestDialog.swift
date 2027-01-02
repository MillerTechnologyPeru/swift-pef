import CMORA
import Graphite
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// A modal dialog from a 'DLOG' and its item list: GetNewDialog draws it over the screen, and ModalDialog
/// follows the mouse and Return until a button is chosen. Buttons and static text are all it shows.
struct GuestDialog {
    let pointer: UInt32
    let alert: GuestAlert
}

extension GuestAlert {
    /// A dialog's items, its box centered on the screen.
    init(dialog id: Int16, lookup: (GraphiteCore.FourCharCode, Int16) throws(MacError) -> [UInt8],
         parameters: [PascalString]) throws(MacError) {
        // DLOG: boundsRect, procID, visible, goAwayFlag, refCon, itemsID.
        let resource = try lookup("DLOG", id)
        guard resource.count >= 20 else { throw .mapRead }
        let box = GuestPortCodec.rect(resource, 0)
        let screen = GuestQuickDrawGlobals.screenBounds
        let left = (screen.right - (box.right - box.left)) / 2, top = (screen.bottom - (box.bottom - box.top)) / 3
        let list = try DialogItemList(bytes: try lookup("DITL", Int16(bitPattern: GuestPortCodec.word(resource, 18))))
        let items = list.items.map { item in
            var text = item.text.bytes
            for (index, parameter) in parameters.enumerated() {
                var at = 0
                while at + 1 < text.count {
                    if text[at] == 94, text[at + 1] == 48 + UInt8(index) {
                        text.replaceSubrange(at ..< at + 2, with: parameter.bytes)
                        at += parameter.bytes.count
                    } else {
                        at += 1
                    }
                }
            }
            return Item(bounds: item.bounds, isButton: item.kind == .button, enabled: item.isEnabled,
                        text: MacRoman.decode(text))
        }
        self.init(id: id, bounds: Rect(top: top, left: left, bottom: top + (box.bottom - box.top),
                                       right: left + (box.right - box.left)), items: items)
    }

    /// The enabled button at a point of the screen, numbered from 1.
    func button(at point: Point) -> Int? {
        items.indices.first { index in
            let item = items[index]
            return item.isButton && item.enabled && item.bounds.offsetBy(dh: bounds.left, dv: bounds.top).contains(point)
        }.map { $0 + 1 }
    }
}

extension ToolboxRuntime {

    /// GetNewDialog, ModalDialog and DisposeDialog. False for what can't be served: resources that can't be
    /// read, or a modal loop with no window to take input from.
    mutating func dialogCall(_ name: String, frame: inout MORAInvocationFrame) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(5)) }
        heap.memory.clearFault()
        do throws(MacError) {
            switch name {
            case "GetNewDialog":
                // GetNewDialog(dialogID, storage, behind).
                let chain = resourceChain
                let id = Int16(truncatingIfNeeded: a[0])
                let alert = try GuestAlert(dialog: id, lookup: { type, id throws(MacError) in
                    try chain.get(type: type, id: id).bytes ?? []
                }, parameters: dialogs?.parameterText ?? [])
                let pointer = try dialogPort()
                dialog = GuestDialog(pointer: pointer, alert: alert)
                try drawDialog()
                frame.returnGPR = pointer
            case "ModalDialog":
                // ModalDialog(filterProc, itemHit). The filter isn't called.
                guard let dialog, let item = modalLoop(dialog.alert) else { return false }
                try heap.memory.write(GuestPortCodec.bytes(UInt16(item)), at: a[1])
            case "GetDialogItem":
                // GetDialogItem(dialog, itemNo, itemType, item, box). The item is a handle to its text.
                let index = Int(Int16(truncatingIfNeeded: a[1])) - 1
                guard let items = dialog?.alert.items, items.indices.contains(index) else { return false }
                let item = items[index]
                let text = MacRoman.encode(item.text) ?? []
                let handle = heap.newHandle(size: Int32(text.count), clear: false)
                guard handle != 0 else { return false }
                try heap.memory.write(text, at: heap.memory.load32(handle))
                let kind: UInt16 = (item.isButton ? 4 : 8) | (item.enabled ? 0 : 128)
                try heap.memory.write(GuestPortCodec.bytes(kind), at: a[2])
                try heap.memory.store32(handle, at: a[3])
                for (offset, side) in [item.bounds.top, item.bounds.left, item.bounds.bottom, item.bounds.right].enumerated() {
                    try heap.memory.write(GuestPortCodec.bytes(UInt16(bitPattern: side)), at: a[4] + UInt32(offset * 2))
                }
            case "GetDialogItemText":
                // GetDialogItemText(item, text).
                let size = Int(min(255, max(0, heap.handleSize(a[0]))))
                let text = try heap.memory.read(heap.memory.load32(a[0]), count: size)
                try heap.memory.write([UInt8(size)] + text, at: a[1])
            default:
                dialog = nil
            }
        } catch {
            heap.keepMemoryFault()
            return false
        }
        return true
    }

    private mutating func drawDialog() throws(MacError) {
        guard let dialog else { return }
        let fonts = initializeFonts()
        try draw(into: dialog.pointer) { dialog.alert.draw(in: $0, fonts: fonts, font: 0) }
        showScreen()
    }

    mutating func modalLoop(_ alert: GuestAlert) -> Int? {
        // The keys and clicks that answer the alert are the alert's: the program doesn't get them after.
        let inputMask: UInt16 = 0x003E
        var pressed: Int?
        while true {
            if input.isKeyDown(36) || input.isKeyDown(76) {
                events.flush(mask: inputMask)
                return 1
            }
            if input.buttonDown {
                pressed = alert.button(at: input.mouse)
            } else if let item = pressed {
                if alert.button(at: input.mouse) == item {
                    events.flush(mask: inputMask)
                    return item
                }
                pressed = nil
            }
            guard let received = waitForInput() else { return nil }
            for event in received {
                receive(event)
                // Return or Enter struck and let go between two looks at the keyboard still answers.
                if case .key(let code, down: true, _) = event, code == 36 || code == 76 {
                    events.flush(mask: inputMask)
                    return 1
                }
            }
        }
    }
}
