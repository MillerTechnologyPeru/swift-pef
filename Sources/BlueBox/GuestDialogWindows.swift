import CMORA
import Graphite

/// A dialog of a program that has a Window Manager: a window of its own, made as NewCWindow makes one, with
/// its items kept here. Buttons, checkboxes, radio buttons and 'CNTL' items are controls of that window, so
/// the handle GetDialogItem gives for one is a control's; a text item's is a handle to its characters.
/// ModalDialog draws the items, follows the mouse and the keys, and answers the item that was used.
///
/// An item the program draws itself isn't drawn: its procedure isn't called. The filter procedure isn't
/// either.
struct GuestDialogWindow {
    struct Item {
        var kind: DialogItemKind
        var isEnabled: Bool
        var bounds: Rect
        /// A text item's characters, a control, a picture or an icon, or a user item's procedure.
        var handle: UInt32 = 0
        var isHidden = false

        var isControl: Bool { [.button, .checkBox, .radioButton, .control].contains(kind) }
        var typeByte: UInt8 { DialogItemKind.typeByte(kind, isEnabled: isEnabled) }
    }

    var items: [Item] = []
    /// The editable text item the keys go to, numbered from 0.
    var focus: Int?
    /// The whole of that item's text is selected: the next key replaces it.
    var selectsAll = false
    var needsDraw = true
    /// An item shown chosen: a row of a list.
    var selected: Int?
    /// Boxes drawn around parts of the dialog, such as a list.
    var frames: [Rect] = []
    /// The up and down arrow keys answer with these item numbers, for a dialog with a list.
    var arrowItems: (up: Int, down: Int)?
    /// The files a Navigation Services dialog lists; its background is a theme's grey, as `isShaded` asks.
    var fileList: GuestFileList?
    var isShaded = false
    /// The scroll bar's item, numbered from 0, and the part of it the last press was let go on.
    var scrollBar: Int?
    var part: UInt32 = 0
    /// The last press in the dialog, and the last character typed with no text to edit.
    var click: (point: Point, when: UInt32, modifiers: UInt16)?
    var typed: (character: UInt8, when: UInt32)?

    /// FindDialogItem: the first item a point of the window is in, numbered from 0.
    func item(at point: Point) -> Int? {
        items.indices.first { !items[$0].isHidden && items[$0].bounds.contains(point) }
    }

    /// Where a DLOG's position word puts a box of a size: centered, or a fifth of the way down, on the
    /// screen below the menu bar or over the front window. No word leaves it where its bounds say.
    static func placed(_ bounds: Rect, position: UInt16, parent: Rect?) -> Rect {
        guard position & 0x00FF == 0x0A, position >> 11 != 0 else { return bounds }
        let screen = GuestQuickDrawGlobals.screenBounds
        var area = Rect(top: screen.top + 20, left: screen.left, bottom: screen.bottom, right: screen.right)
        // The high two bits choose the screen or the parent window; the next three the place in it.
        if position >> 14 == 2, let parent { area = parent }
        let (width, height) = (Int16(bounds.width), Int16(bounds.height))
        let isAlert = (position >> 11) & 7 == 6
        var left = area.left + (Int16(area.width) - width) / 2
        var top = area.top + (Int16(area.height) - height) / (isAlert ? 5 : 2)
        left = max(screen.left + 4, min(left, screen.right - width - 4))
        top = max(screen.top + 24, min(top, screen.bottom - height - 4))
        return Rect(top: top, left: left, bottom: top + height, right: left + width)
    }
}

extension ToolboxRuntime {
    static let dialogWindowSymbols: Set<String> = [
        "GetNewDialog", "ModalDialog", "DisposeDialog", "CloseDialog", "GetDialogItem", "SetDialogItem",
        "GetDialogItemText", "SetDialogItemText", "SelectDialogItemText", "HideDialogItem", "ShowDialogItem",
        "FindDialogItem", "CountDITL", "AppendDITL", "DrawDialog", "UpdateDialog",
    ]

    /// Calls what the program could have called itself. Nil for a call that isn't served.
    mutating func toolbox(_ name: String, _ arguments: [UInt32] = [], stack: UInt32 = 0) -> UInt32? {
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { bytes in
            for (index, argument) in arguments.prefix(8).enumerated() {
                bytes.storeBytes(of: argument, toByteOffset: index * 4, as: UInt32.self)
            }
        }
        frame.callerSP = stack
        let symbol = GuestImport(library: "InterfaceLib", symbol: name, symbolClass: .tVector)
        guard dispatchServed(symbol, frame: &frame, readGuest: heap.memory.reader,
                             writeGuest: heap.memory.writer) else { return nil }
        return frame.returnGPR
    }

    /// The dialog calls, for a dialog that is a window. Nil for one that isn't: the program has no Window
    /// Manager, or the dialog named isn't one of these.
    mutating func dialogWindowCall(_ name: String, frame: inout MORAInvocationFrame) -> Bool? {
        guard windows != nil else { return nil }
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(6)) }
        heap.memory.clearFault()
        do throws(MacError) {
            switch name {
            case "GetNewDialog":
                // GetNewDialog(dialogID, storage, behind): nil for a template that isn't there.
                frame.returnGPR = try newDialogWindow(id: Int16(truncatingIfNeeded: a[0]), storage: a[1], behind: a[2])
            case "ModalDialog":
                // ModalDialog(filterProc, itemHit), for the front window when it is a dialog.
                guard let window = toolbox("FrontWindow"), dialogWindows[window] != nil else { return nil }
                modalDialogFilter = a[0]
                return try runModalDialog(window, itemHit: a[1])
            case "SetDialogItemText":
                // SetDialogItemText(item, text): the handle is a text item's, of any dialog.
                let length = Int(try heap.memory.read(a[1], count: 1)[0])
                try setText(length == 0 ? [] : try heap.memory.read(a[1] &+ 1, count: length), of: a[0])
                for (window, dialog) in dialogWindows where dialog.items.contains(where: { $0.handle == a[0] }) {
                    dialogWindows[window]?.needsDraw = true
                }
            case "GetDialogItemText":
                return nil
            default:
                guard var dialog = dialogWindows[a[0]] else { return nil }
                let index = Int(Int16(truncatingIfNeeded: a[1])) - 1
                switch name {
                case "DisposeDialog", "CloseDialog":
                    disposeDialogWindow(a[0], freeing: name == "DisposeDialog")
                    return true
                case "CountDITL":
                    frame.returnGPR = UInt32(dialog.items.count)
                    return true
                case "FindDialogItem":
                    // FindDialogItem(dialog, point): numbered from 0, and -1 for none.
                    let point = Point(v: Int16(truncatingIfNeeded: a[1] >> 16), h: Int16(truncatingIfNeeded: a[1]))
                    frame.returnGPR = dialog.item(at: point).map { UInt32($0) } ?? 0xFFFF_FFFF
                    return true
                case "DrawDialog", "UpdateDialog":
                    try drawDialogWindow(a[0])
                    let calls = userItemCalls(a[0])
                    if !calls.isEmpty {
                        _ = toolbox("SetPort", [a[0]])
                        run(calls, result: 0)
                    }
                    return true
                case "AppendDITL":
                    // AppendDITL(dialog, items, method): over the dialog's own, to their right or below them.
                    let size = Int(max(0, heap.handleSize(a[1])))
                    let list = try DialogItemList(bytes: try heap.memory.read(heap.memory.load32(a[1]), count: size))
                    let box = dialog.items.reduce(Rect.zero) { $0.union($1.bounds) }
                    let method = Int16(truncatingIfNeeded: a[2])
                    let offset = Point(v: method == 2 ? box.bottom : 0, h: method == 1 ? box.right : 0)
                    for item in list.items {
                        var item = item
                        item.bounds = item.bounds.offsetBy(dh: offset.h, dv: offset.v)
                        dialog.items.append(try newItem(item, in: a[0]))
                    }
                    dialog.needsDraw = true
                    dialogWindows[a[0]] = dialog
                    return true
                default: break
                }
                guard dialog.items.indices.contains(index) else { return true }
                switch name {
                case "GetDialogItem":
                    // GetDialogItem(dialog, itemNo, itemType, item, box).
                    let item = dialog.items[index]
                    try heap.memory.write(GuestPortCodec.bytes(UInt16(item.typeByte)), at: a[2])
                    try heap.memory.store32(item.handle, at: a[3])
                    try heap.memory.write(GuestPortCodec.bytes(item.bounds), at: a[4])
                case "SetDialogItem":
                    // SetDialogItem(dialog, itemNo, itemType, item, box).
                    let type = DialogItemKind.from(typeByte: UInt8(truncatingIfNeeded: a[2]))
                    (dialog.items[index].kind, dialog.items[index].isEnabled) = (type.kind, type.isEnabled)
                    dialog.items[index].handle = a[3]
                    dialog.items[index].bounds = GuestPortCodec.rect(try heap.memory.read(a[4], count: 8), 0)
                case "SelectDialogItemText":
                    // SelectDialogItemText(dialog, itemNo, start, end): the keys go to the item.
                    guard dialog.items[index].kind == .editText else { break }
                    dialog.focus = index
                    let length = Int(max(0, heap.handleSize(dialog.items[index].handle)))
                    dialog.selectsAll = Int16(truncatingIfNeeded: a[2]) <= 0 && Int(Int16(truncatingIfNeeded: a[3])) >= length
                    dialog.needsDraw = true
                case "HideDialogItem", "ShowDialogItem":
                    dialog.items[index].isHidden = name == "HideDialogItem"
                    if dialog.items[index].isControl {
                        _ = toolbox(name == "HideDialogItem" ? "HideControl" : "ShowControl", [dialog.items[index].handle])
                    }
                    dialog.needsDraw = true
                default: return nil
                }
                dialogWindows[a[0]] = dialog
            }
        } catch {
            heap.keepMemoryFault()
            return false
        }
        return true
    }

    mutating func disposeDialogWindow(_ window: UInt32, freeing: Bool = true) {
        guard let dialog = dialogWindows[window] else { return }
        for item in dialog.items where item.kind == .staticText || item.kind == .editText {
            heap.disposeHandle(item.handle)
        }
        dialogWindows[window] = nil
        _ = toolbox("DisposeWindow", [window])
        if freeing { heap.disposePointer(window) }
        showScreen()
    }

    /// An alert as a dialog: made from its 'ALRT', run until an item answers, and disposed of. Nil for a
    /// template that isn't there; the answer is nil with no input to come.
    mutating func alertWindow(id: Int16) throws(MacError) -> Int?? {
        // ALRT: bounds, item list ID, stages, and a position word.
        guard windows != nil, let resource = try? resourceChain.get(type: "ALRT", id: id).bytes, resource.count >= 12,
              let listBytes = try? resourceChain.get(type: "DITL", id: Int16(bitPattern: GuestPortCodec.word(resource, 8))).bytes,
              let list = try? DialogItemList(bytes: listBytes) else { return nil }
        let position = resource.count >= 14 ? GuestPortCodec.word(resource, 12) : 0
        let window = try makeDialogWindow(bounds: GuestPortCodec.rect(resource, 0), position: position, isVisible: true,
                                          items: list.items)
        guard window != 0 else { return nil }
        defer { disposeDialogWindow(window) }
        while true {
            guard let item = try modalDialog(window) else { return .some(nil) }
            // Only an item that is enabled ends an alert, and typing in one does nothing.
            if let items = dialogWindows[window]?.items, items.indices.contains(item - 1),
               items[item - 1].kind != .editText { return item }
        }
    }

    /// Replaces the characters a text item's handle holds.
    mutating func setText(_ text: [UInt8], of handle: UInt32) throws(MacError) {
        heap.setHandleSize(handle, Int32(text.count))
        guard heap.handleSize(handle) == Int32(text.count) else { throw .memoryFull }
        if !text.isEmpty { try heap.memory.write(text, at: try heap.memory.load32(handle)) }
    }

    mutating func text(of handle: UInt32) throws(MacError) -> [UInt8] {
        let size = Int(max(0, heap.handleSize(handle)))
        return size == 0 ? [] : try heap.memory.read(try heap.memory.load32(handle), count: size)
    }

    private mutating func newDialogWindow(id: Int16, storage: UInt32, behind: UInt32) throws(MacError) -> UInt32 {
        // DLOG: bounds, procID, visible, goAway, refCon, item list ID, title, and a position word.
        guard let resource = try? resourceChain.get(type: "DLOG", id: id).bytes, resource.count >= 21,
              resource.count >= 21 + Int(resource[20]) else { return 0 }
        let titleEnd = 21 + Int(resource[20])
        let positionAt = titleEnd + (titleEnd & 1)
        let position = resource.count >= positionAt + 2 ? GuestPortCodec.word(resource, positionAt) : 0
        let listID = Int16(bitPattern: GuestPortCodec.word(resource, 18))
        guard let listBytes = try? resourceChain.get(type: "DITL", id: listID).bytes else { return 0 }
        let list = try DialogItemList(bytes: listBytes)
        return try makeDialogWindow(bounds: GuestPortCodec.rect(resource, 0), position: position,
                                    procID: Int16(bitPattern: GuestPortCodec.word(resource, 8)),
                                    title: Array(resource[20 ..< titleEnd]), isVisible: resource[10] != 0,
                                    hasGoAway: resource[12] != 0, referenceConstant: GuestPortCodec.long(resource, 14),
                                    items: list.items, storage: storage, behind: behind)
    }

    /// A dialog's window and its items. `title` has its length byte.
    mutating func makeDialogWindow(bounds box: Rect, position: UInt16, procID: Int16 = 1, title: [UInt8] = [0],
                                   isVisible: Bool, hasGoAway: Bool = false, referenceConstant: UInt32 = 0,
                                   items: [DialogItem], storage: UInt32 = 0,
                                   behind: UInt32 = 0xFFFF_FFFF) throws(MacError) -> UInt32 {
        let parent = toolbox("FrontWindow").flatMap { windows?.content(of: $0) }
        let bounds = GuestDialogWindow.placed(box, position: position, parent: parent)

        // The record is a window's and 14 bytes more: the item list, the text being edited and the
        // default item.
        let record = storage != 0 ? storage : heap.newPointer(size: 170, clear: true)
        let scratch = heap.newPointer(size: 8 + 256, clear: true)
        guard record != 0, scratch != 0 else { throw .memoryFull }
        defer { heap.disposePointer(scratch) }
        try heap.memory.write(GuestPortCodec.bytes(bounds), at: scratch)
        try heap.memory.write(title, at: scratch &+ 8)
        // A window definition there is none of here stands as a plain dialog box.
        let definition = ClassicWindowDefinition(procID: procID) == nil ? 1 : UInt32(UInt16(bitPattern: procID))
        guard let window = toolbox("NewCWindow", [record, scratch, scratch &+ 8, 0, definition, behind,
                                                  hasGoAway ? 1 : 0, referenceConstant]),
              window != 0 else {
            if storage == 0 { heap.disposePointer(record) }
            return 0
        }
        // windowKind: a dialog's.
        try heap.memory.write([0, 2], at: window &+ 108)
        var dialog = GuestDialogWindow()
        for item in items { dialog.items.append(try newItem(item, in: window)) }
        dialog.focus = dialog.items.firstIndex { $0.kind == .editText }
        dialog.selectsAll = dialog.focus != nil
        let editField = dialog.focus.map { UInt16($0) } ?? 0xFFFF
        try heap.memory.write(GuestPortCodec.bytes(editField) + [0, 0, 0, 1], at: window &+ 164)
        dialogWindows[window] = dialog
        if isVisible { _ = toolbox("ShowWindow", [window]) }
        return window
    }

    /// Makes what an item of a list needs: its control, or the handle of its text, picture or icon.
    private mutating func newItem(_ item: DialogItem, in window: UInt32) throws(MacError) -> GuestDialogWindow.Item {
        var made = GuestDialogWindow.Item(kind: item.kind, isEnabled: item.isEnabled, bounds: item.bounds)
        switch item.kind {
        case .button, .checkBox, .radioButton:
            let scratch = heap.newPointer(size: 8 + 256 + 64, clear: true)
            guard scratch != 0 else { throw .memoryFull }
            defer { heap.disposePointer(scratch) }
            try heap.memory.write(GuestPortCodec.bytes(item.bounds), at: scratch)
            try heap.memory.write([UInt8(item.text.bytes.count)] + item.text.bytes, at: scratch &+ 8)
            let procID: UInt32 = item.kind == .button ? 0 : item.kind == .checkBox ? 1 : 2
            // NewControl's ninth argument, the reference constant, is on the stack.
            made.handle = toolbox("NewControl", [window, scratch, scratch &+ 8, 1, 0, 0, 1, procID],
                                  stack: scratch &+ 264 &- 56) ?? 0
        case .control:
            made.handle = toolbox("GetNewControl", [UInt32(UInt16(bitPattern: item.resourceID)), window]) ?? 0
            guard made.handle != 0 else { break }
            _ = toolbox("MoveControl", [made.handle, UInt32(UInt16(bitPattern: item.bounds.left)),
                                        UInt32(UInt16(bitPattern: item.bounds.top))])
            try preparePopUp(made.handle)
        case .staticText, .editText:
            made.handle = item.text.bytes.isEmpty ? heap.newHandle(size: 0, clear: false)
                                                  : heap.loadedHandle(bytes: item.text.bytes)
            guard made.handle != 0 else { throw .memoryFull }
        case .picture:
            made.handle = toolbox("GetPicture", [UInt32(UInt16(bitPattern: item.resourceID))]) ?? 0
        case .icon:
            made.handle = toolbox("GetResource", [FourCharCode("ICON").rawValue,
                                                  UInt32(UInt16(bitPattern: item.resourceID))]) ?? 0
        default: break
        }
        return made
    }

    /// A pop-up menu control's menu: the 'MENU' its template's minimum names, with the fonts or the
    /// resources of a type added for the variant that asks. The control's data names the menu, as the
    /// standard definition's does, and its value runs over the menu's items.
    private mutating func preparePopUp(_ control: UInt32) throws(MacError) {
        guard let record = controls.record(of: control, heap), controls.isPopUp(record),
              let variant = controls.variant(of: control), let menuManager else { return }
        let menuID = UInt32(UInt16(bitPattern: record.minimum))
        guard let handle = toolbox("GetMenu", [menuID]), handle != 0, let menu = menuManager.menu(handle) else { return }
        if variant & 4 != 0, !filledPopUpMenus.contains(handle) {
            filledPopUpMenus.insert(handle)
            if FourCharCode(record.referenceConstant) == "FONT" {
                // The fonts there are, by name, as the Font Manager's resources would have listed them.
                for name in initializeFonts().families.values.sorted() { menu.append(MenuItem(classic: name[...])) }
            } else {
                _ = toolbox("AppendResMenu", [handle, record.referenceConstant])
            }
        }
        try heap.memory.write(GuestPortCodec.bytes(handle) + GuestPortCodec.bytes(UInt16(truncatingIfNeeded: menuID)),
                              at: try heap.memory.load32(record.dataHandle))
        controls.popUpMenus[record.dataHandle] = menu
        controls.fonts = initializeFonts()
        _ = toolbox("SetControlMinimum", [control, 1])
        _ = toolbox("SetControlMaximum", [control, UInt32(max(1, menu.count))])
        _ = toolbox("SetControlValue", [control, 1])
    }

    /// Draws a dialog's items in its window, and leaves it with nothing to update.
    mutating func drawDialogWindow(_ window: UInt32) throws(MacError) {
        guard let dialog = dialogWindows[window], let content = windows?.content(of: window) else { return }
        dialogWindows[window]?.needsDraw = false
        let fonts = initializeFonts()
        let parameters = dialogs?.parameterText ?? []
        var texts: [Int: String] = [:]
        var pictures: [Int: Picture] = [:]
        var icons: [Int: [UInt8]] = [:]
        for (index, item) in dialog.items.enumerated() where !item.isHidden && item.handle != 0 {
            switch item.kind {
            case .staticText:
                texts[index] = MacRoman.decode(Self.substituting(parameters, in: try text(of: item.handle)))
            case .editText:
                texts[index] = MacRoman.decode(try text(of: item.handle))
            case .picture:
                pictures[index] = try? Picture(bytes: try text(of: item.handle))
            case .icon:
                icons[index] = try text(of: item.handle)
            default: break
            }
        }
        let size = Rect(top: 0, left: 0, bottom: Int16(content.height), right: Int16(content.width))
        try draw(into: window) { port in
            let all = port.clipRegion
            (port.foreColor, port.backColor) = (.black, .white)
            if dialog.isShaded || dialog.fileList != nil {
                port.paint(size, color: RGBColor(red8: 0xDD, green8: 0xDD, blue8: 0xDD))
            } else {
                port.perform(.erase, rect: size)
            }
            dialog.fileList?.draw(in: port, fonts: fonts)
            for (index, item) in dialog.items.enumerated() where !item.isHidden {
                let rect = item.bounds
                switch item.kind {
                case .picture:
                    pictures[index]?.draw(in: port, destination: rect, text: fonts)
                case .icon:
                    // An 'ICON': 32 rows of 32 bits.
                    guard let bits = icons[index], bits.count >= 128 else { break }
                    for v in 0 ..< 32 {
                        for h in 0 ..< 32 where bits[v * 4 + h / 8] & (0x80 >> UInt8(h % 8)) != 0 {
                            let at = Point(v: rect.top + Int16(v), h: rect.left + Int16(h))
                            port.paint(Rect(top: at.v, left: at.h, bottom: at.v + 1, right: at.h + 1), color: .black)
                        }
                    }
                case .staticText, .editText:
                    guard let string = texts[index] else { break }
                    if item.kind == .editText {
                        port.paint(rect.insetBy(dh: -3, dv: -3), color: .white)
                        port.perform(.frame, rect: rect.insetBy(dh: -3, dv: -3))
                    }
                    let text = string.replacingOccurrences(of: "\r", with: "\n")
                    // One line's room holds one line: text wider than its rectangle, as the system font
                    // here can make it, runs on to the next item or the window's edge and isn't wrapped.
                    var room = rect
                    if item.kind == .staticText, rect.height < 28 {
                        room.right = dialog.items.filter { other in
                            !other.isHidden && other.bounds.left >= rect.right && other.bounds.top < rect.bottom
                                && other.bounds.bottom > rect.top
                        }.map(\.bounds.left).min().map { $0 - 2 } ?? size.right
                    }
                    port.clipRegion = all.intersection(Region(rect: room))
                    let layout = TextLayout(text: text, runs: [TextRun(range: 0 ..< text.unicodeScalars.count, family: 0)],
                                            fonts: fonts, width: Double(max(1, room.width)))
                    layout.draw(in: port, at: Point(v: rect.top, h: rect.left))
                    if dialog.focus == index {
                        let width = Int16(clamping: Int((layout.lines.first?.width ?? 0).rounded(.up)))
                        if dialog.selectsAll, width > 0 {
                            port.perform(.invert, rect: Rect(top: rect.top, left: rect.left, bottom: rect.bottom,
                                                             right: min(rect.right, rect.left + width)))
                        } else {
                            // The insertion point, after the text.
                            let h = min(rect.right - 1, rect.left + width)
                            port.paint(Rect(top: rect.top, left: h, bottom: rect.bottom, right: h + 1), color: .black)
                        }
                    }
                    if dialog.selected == index { port.perform(.invert, rect: rect) }
                    port.clipRegion = all
                default: break
                }
            }
            for box in dialog.frames { port.perform(.frame, rect: box) }
            // The default button's outline: the first item, when it is a button.
            if let first = dialog.items.first, first.kind == .button, !first.isHidden {
                for inset in [Int16(4), 3, 2] {
                    port.perform(.frame, roundRect: first.bounds.insetBy(dh: -inset, dv: -inset),
                                 ovalWidth: 8 + inset * 2, ovalHeight: 8 + inset * 2)
                }
            }
        }
        _ = toolbox("DrawControls", [window])
        _ = toolbox("BeginUpdate", [window])
        _ = toolbox("EndUpdate", [window])
        showScreen()
    }

    /// ParamText's strings in place of ^0 to ^3.
    static func substituting(_ parameters: [PascalString], in text: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        var index = 0
        while index < text.count {
            if text[index] == 94, index + 1 < text.count, (48 ... 51).contains(text[index + 1]) {
                let parameter = Int(text[index + 1] - 48)
                if parameter < parameters.count { output += parameters[parameter].bytes }
                index += 2
            } else {
                output.append(text[index])
                index += 1
            }
        }
        return output
    }

    /// Follows the keys and the mouse until an item is used: its number, or nil with no input to come.
    /// The drawing procedures of a dialog's user items: each is the program's, called with the dialog and
    /// the item's number.
    func userItemCalls(_ window: UInt32) -> [GuestPPCInvocation] {
        guard let dialog = dialogWindows[window] else { return [] }
        let memory = heap.memory
        return dialog.items.enumerated().compactMap { index, item in
            guard item.kind == .userItem, !item.isHidden, item.handle != 0,
                  let vector = try? GuestRoutineDescriptor.resolve(item.handle, expectedProcInfo: nil,
                                                                   read: { try? memory.read($0, count: $1) })
            else { return nil }
            return GuestPPCInvocation(vector: vector, arguments: [window, UInt32(index + 1)], resultSize: 0)
        }
    }

    /// ModalDialog for a program: the item hit is written, unless the program's user items are to be drawn
    /// first, when the dialog goes on after the last of them returns. False with no input left.
    mutating func runModalDialog(_ window: UInt32, itemHit: UInt32) throws(MacError) -> Bool {
        let memory = heap.memory
        let filter = modalDialogFilter == 0 ? nil
            : try? GuestRoutineDescriptor.resolve(modalDialogFilter, expectedProcInfo: nil,
                                                  read: { try? memory.read($0, count: $1) })
        guard let item = try modalDialog(window, pausesForUserItems: true, pausesForFilter: filter != nil) else {
            return false
        }
        if item == Self.filterDue, let filter, let event = modalDialogEvent {
            // filter(dialog, &event, &itemHit): true when it has seen to the event, and said which item.
            if modalDialogEventRecord == 0 { modalDialogEventRecord = heap.newPointer(size: 16, clear: true) }
            guard modalDialogEventRecord != 0 else { throw .memoryFull }
            try heap.memory.write(Array(GuestPostedEvent.bytes(event).dropFirst(6)), at: modalDialogEventRecord)
            pendingAppleEventCallback = GuestPPCInvocation(vector: filter,
                                                           arguments: [window, modalDialogEventRecord, itemHit],
                                                           resultSize: 1)
            callbacks.append(.dialogFilter(window: window, itemHit: itemHit))
            return true
        }
        guard item != Self.userItemsDue else {
            let calls = userItemCalls(window)
            _ = toolbox("SetPort", [window])
            pendingAppleEventCallback = calls[0]
            callbacks.append(.userItems(rest: Array(calls.dropFirst()), window: window, itemHit: itemHit))
            return true
        }
        try heap.memory.write(GuestPortCodec.bytes(UInt16(item)), at: itemHit)
        return true
    }

    /// After a user item's procedure returns: the next one, or the dialog again.
    mutating func continueUserItems(rest: [GuestPPCInvocation], window: UInt32, itemHit: UInt32) {
        if let next = rest.first {
            pendingAppleEventCallback = next
            callbacks.append(.userItems(rest: Array(rest.dropFirst()), window: window, itemHit: itemHit))
            return
        }
        heap.memory.clearFault()
        if (try? runModalDialog(window, itemHit: itemHit)) != true {
            // With no input left there is nobody to answer: the default button does.
            try? heap.memory.write([0, 1], at: itemHit)
        }
    }

    /// After the program's filter returns: done if it saw to the event; otherwise the dialog does what it
    /// would have, and goes on.
    mutating func continueDialogFilter(window: UInt32, itemHit: UInt32, answer: UInt32) {
        guard answer & 0xFF == 0, let event = modalDialogEvent else { return }
        modalDialogEvent = nil
        heap.memory.clearFault()
        do throws(MacError) {
            if let item = try dialogEvent(event, in: window) {
                try heap.memory.write(GuestPortCodec.bytes(UInt16(item)), at: itemHit)
            } else if try !runModalDialog(window, itemHit: itemHit) {
                try heap.memory.write([0, 1], at: itemHit)
            }
        } catch {
            heap.keepMemoryFault()
        }
    }

    /// What `modalDialog` answers with when an event is the program's filter's to see first.
    static let filterDue = -2

    /// What `modalDialog` answers with when the program's user items are to be drawn before it goes on.
    static let userItemsDue = -1

    mutating func modalDialog(_ window: UInt32, pausesForUserItems: Bool = false,
                              pausesForFilter: Bool = false) throws(MacError) -> Int? {
        // The keys and clicks that work the dialog are the dialog's: the program doesn't get them after.
        let inputMask: UInt16 = 0x003E
        while true {
            guard let dialog = dialogWindows[window] else { return 1 }
            if dialog.needsDraw {
                try drawDialogWindow(window)
                if pausesForUserItems, !userItemCalls(window).isEmpty { return Self.userItemsDue }
            }
            while let event = events.next(mask: inputMask) {
                if pausesForFilter {
                    modalDialogEvent = event
                    return Self.filterDue
                }
                if let item = try dialogEvent(event, in: window) { return item }
            }
            if dialogWindows[window]?.needsDraw == true { continue }
            guard let received = waitForInput() else { return nil }
            for event in received { receive(event) }
        }
    }

    /// What a key or a click does to a dialog, and the item it answers with.
    private mutating func dialogEvent(_ event: ClassicEvent, in window: UInt32) throws(MacError) -> Int? {
        guard var dialog = dialogWindows[window], let content = windows?.content(of: window) else { return nil }
        defer { dialogWindows[window] = dialog }
        func answers(_ index: Int) -> Bool {
            dialog.items.indices.contains(index) && dialog.items[index].kind == .button && dialog.items[index].isEnabled
        }
        switch event.what {
        case 3, 5:
            let character = UInt8(truncatingIfNeeded: event.message)
            switch character {
            case 13, 3: return answers(0) ? 1 : nil
            case 27: return answers(1) ? 2 : nil
            case 30 where dialog.arrowItems != nil: return dialog.arrowItems?.up
            case 31 where dialog.arrowItems != nil: return dialog.arrowItems?.down
            case 9:
                // Tab: the next editable text, all of it selected.
                let fields = dialog.items.indices.filter { dialog.items[$0].kind == .editText && !dialog.items[$0].isHidden }
                guard !fields.isEmpty else { return nil }
                let next = fields.first { $0 > dialog.focus ?? -1 } ?? fields[0]
                (dialog.focus, dialog.selectsAll, dialog.needsDraw) = (next, true, true)
                return nil
            default:
                guard let focus = dialog.focus, dialog.items.indices.contains(focus) else {
                    guard dialog.fileList != nil, character > 32, event.modifiers & 0x0100 == 0 else { return nil }
                    dialog.typed = (character, event.when)
                    return Self.typedAtList
                }
                var characters = dialog.selectsAll ? [] : try text(of: dialog.items[focus].handle)
                if character == 8 {
                    if !characters.isEmpty { characters.removeLast() }
                } else if character >= 32, characters.count < 255 {
                    characters.append(character)
                } else {
                    return nil
                }
                try setText(characters, of: dialog.items[focus].handle)
                (dialog.selectsAll, dialog.needsDraw) = (false, true)
                return dialog.items[focus].isEnabled ? focus + 1 : nil
            }
        case 1:
            let point = Point(v: event.where_.v - content.top, h: event.where_.h - content.left)
            guard let index = dialog.item(at: point) else { return nil }
            let item = dialog.items[index]
            dialog.click = (point, event.when, event.modifiers)
            if index == dialog.scrollBar {
                dialog.part = toolbox("TrackControl", [item.handle, UInt32(UInt16(bitPattern: point.v)) << 16
                                                           | UInt32(UInt16(bitPattern: point.h)), 0]) ?? 0
                events.flush(mask: 0x0004)
                return dialog.part == 0 ? nil : index + 1
            }
            if item.kind == .editText {
                (dialog.focus, dialog.selectsAll, dialog.needsDraw) = (index, false, true)
                return item.isEnabled ? index + 1 : nil
            }
            guard item.isControl, item.handle != 0 else { return item.isEnabled ? index + 1 : nil }
            guard let record = controls.record(of: item.handle, heap), record.hilite < 254 else { return nil }
            if let menu = controls.popUpMenus[record.dataHandle] {
                guard let chosen = popUp(menu, over: record.bounds.offsetBy(dh: content.left, dv: content.top),
                                         value: Int(record.value)) else { return nil }
                _ = toolbox("SetControlValue", [item.handle, UInt32(chosen)])
                return item.isEnabled ? index + 1 : nil
            }
            // Held down, the control is drawn pressed while the pointer is on it.
            let box = item.bounds.offsetBy(dh: content.left, dv: content.top)
            let part = controls.part(at: point, of: item.handle, heap)
            var isInside: Bool?
            while true {
                let inside = box.contains(input.mouse)
                if inside != isInside {
                    isInside = inside
                    controls.pressed = inside ? (item.handle, part) : nil
                    _ = toolbox("Draw1Control", [item.handle])
                    showScreen()
                }
                guard input.buttonDown, let more = waitForInput() else { break }
                for event in more { receive(event) }
            }
            controls.pressed = nil
            _ = toolbox("Draw1Control", [item.handle])
            showScreen()
            events.flush(mask: 0x0004)
            return isInside == true && !input.buttonDown && item.isEnabled ? index + 1 : nil
        default:
            return nil
        }
    }

    /// Drops a pop-up's menu down over its control and follows the mouse until the button is let go: the
    /// item it was on, numbered from 1, or nil for none.
    mutating func popUp(_ menu: Menu, over box: Rect, value: Int) -> Int? {
        guard let menuManager else { return nil }
        let fonts = initializeFonts()
        var bounds = menuManager.dropdownBounds(of: menu, title: box, fonts: fonts)
        let screen = GuestQuickDrawGlobals.screenBounds
        let top = max(screen.top + 21, min(box.top, screen.bottom - Int16(bounds.height) - 4))
        bounds = Rect(top: top, left: bounds.left, bottom: top + Int16(bounds.height),
                      right: max(bounds.right, bounds.left + Int16(box.width)))
        func item(at point: Point) -> Int? {
            menu.items.indices.first { index in
                !menu.items[index].isSeparator && menu.items[index].isEnabled
                    && menu.definition.itemRect(at: index, in: bounds, items: menu.items).contains(point)
            }
        }
        var hilited = item(at: input.mouse)
        guard let dropdown = menuManager.open(menu, bounds: bounds, hilited: hilited, fonts: fonts) else { return nil }
        showScreen()
        while input.buttonDown, let more = waitForInput() {
            for event in more { receive(event) }
            let now = item(at: input.mouse)
            if now != hilited {
                hilited = now
                menuManager.draw(dropdown, hilited: hilited, fonts: fonts)
                showScreen()
            }
        }
        menuManager.close(dropdown)
        showScreen()
        events.flush(mask: 0x0004)
        return input.buttonDown ? nil : hilited.map { $0 + 1 }
    }
}
