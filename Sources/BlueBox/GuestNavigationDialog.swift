import Graphite

/// What a dialog's file list shows, and its location pop-up's box.
struct GuestFileList {
    struct Row {
        var name: [UInt8]
        var date: [UInt8]
        var isFolder: Bool
        var isEnabled: Bool
        var isSelected: Bool
    }

    /// The list without its scroll bar: a row of column titles, then the files.
    var box: Rect
    var place: Rect
    var placeName: [UInt8] = []
    var rows: [Row] = []

    static let rowHeight: Int16 = 16
    private static let dateWidth: Int16 = 142
    private static let shade = RGBColor(red8: 0xDD, green8: 0xDD, blue8: 0xDD)
    private static let dim = RGBColor(red8: 0x88, green8: 0x88, blue8: 0x88)

    var visibleRows: Int { max(0, (box.height - 2) / Int(Self.rowHeight) - 1) }

    /// The row a point is on, numbered from the first that shows; nil for the titles and for none.
    func row(at point: Point) -> Int? {
        guard box.contains(point) else { return nil }
        let row = (Int(point.v) - Int(box.top) - 1) / Int(Self.rowHeight) - 1
        return (0 ..< visibleRows).contains(row) ? row : nil
    }

    func draw(in port: Port, fonts: FontRegistry) {
        GuestControls.drawPopUp(place, in: port, fonts: fonts, text: placeName)
        let all = port.clipRegion
        defer { port.clipRegion = all }
        port.paint(box, color: .white)
        func text(_ bytes: [UInt8], top: Int16, left: Int16, right: Int16, color: RGBColor) {
            let string = MacRoman.decode(bytes)
            port.clipRegion = all.intersection(Region(rect: Rect(top: top, left: left, bottom: top + Self.rowHeight, right: right)))
            let run = TextRun(range: 0 ..< string.unicodeScalars.count, family: 3, size: 10, color: color)
            TextLayout(text: string, runs: [run], fonts: fonts, width: 1000).draw(in: port, at: Point(v: top + 1, h: left))
            port.clipRegion = all
        }
        let dates = box.right - Self.dateWidth
        // The titles stand in two raised boxes.
        let titles = Rect(top: box.top + 1, left: box.left + 1, bottom: box.top + Self.rowHeight, right: box.right - 1)
        port.paint(titles, color: Self.shade)
        port.paint(Rect(top: titles.bottom, left: box.left, bottom: titles.bottom + 1, right: box.right), color: .black)
        port.paint(Rect(top: box.top, left: dates - 4, bottom: titles.bottom, right: dates - 3), color: .black)
        text(Array("Name".utf8), top: titles.top, left: box.left + 24, right: dates - 6, color: .black)
        text(Array("Date Modified".utf8), top: titles.top, left: dates + 2, right: box.right - 2, color: .black)
        for (index, row) in rows.prefix(visibleRows).enumerated() {
            let top = box.top + 1 + Int16(index + 1) * Self.rowHeight
            if row.isSelected {
                port.paint(Rect(top: top, left: box.left + 1, bottom: top + Self.rowHeight, right: box.right - 1), color: .black)
            }
            let color: RGBColor = row.isSelected ? .white : row.isEnabled ? .black : Self.dim
            Self.icon(isFolder: row.isFolder, at: Point(v: top + 1, h: box.left + 5), in: port, outline: row.isEnabled ? .black : Self.dim)
            text(row.name, top: top, left: box.left + 24, right: dates - 6, color: color)
            text(row.date, top: top, left: dates + 2, right: box.right - 2, color: color)
        }
        (port.foreColor, port.backColor) = (.black, .white)
        port.perform(.frame, rect: box)
    }

    /// A folder with its tab, or a page with a corner turned down, 14 pixels high.
    private static func icon(isFolder: Bool, at corner: Point, in port: Port, outline: RGBColor) {
        func paint(_ top: Int16, _ left: Int16, _ bottom: Int16, _ right: Int16, _ color: RGBColor) {
            port.paint(Rect(top: corner.v + top, left: corner.h + left, bottom: corner.v + bottom, right: corner.h + right), color: color)
        }
        if isFolder {
            let body = RGBColor(red8: 0xCC, green8: 0xCC, blue8: 0xFF), edge = RGBColor(red8: 0x99, green8: 0x99, blue8: 0xFF)
            paint(1, 1, 4, 7, outline)
            paint(2, 2, 4, 6, body)
            paint(3, 0, 13, 15, outline)
            paint(4, 1, 12, 14, body)
            paint(4, 1, 5, 14, .white)
            paint(11, 1, 12, 14, edge)
        } else {
            paint(0, 2, 14, 13, outline)
            paint(1, 3, 13, 12, .white)
            paint(0, 9, 4, 13, outline)
            paint(0, 10, 3, 13, shade)
            paint(1, 9, 3, 10, .white)
        }
    }

    /// A day and a time, as in "1/2/27, 1:05 PM".
    static func text(of date: MacDate) -> [UInt8] {
        let parts = date.parts
        func two(_ value: Int16) -> String { value < 10 ? "0\(value)" : "\(value)" }
        let hour = parts.hour % 12 == 0 ? 12 : parts.hour % 12
        return Array("\(parts.month)/\(parts.day)/\(two(parts.year % 100)), \(hour):\(two(parts.minute)) \(parts.hour < 12 ? "AM" : "PM")".utf8)
    }
}

/// Navigation Services' file dialogs: a window with a title, laid out as Graphite's `NavDialogLayout` has it
/// and worked as its models say. The list takes a click, Shift or Command for more than one file where the
/// program allows that, two clicks to open, the arrow keys and, where no name is typed, the first letters of
/// a name; the location pop-up leads to the folders above.
extension ToolboxRuntime {
    enum NavigationPicker {
        case get(NavGetFileDialog)
        case put(NavPutFileDialog)

        var browser: FileBrowser {
            get {
                switch self {
                case .get(let dialog): dialog.browser
                case .put(let dialog): dialog.browser
                }
            }
            set {
                switch self {
                case .get(var dialog): dialog.browser = newValue; self = .get(dialog)
                case .put(var dialog): dialog.browser = newValue; self = .put(dialog)
                }
            }
        }

        var layout: NavDialogLayout {
            switch self {
            case .get(let dialog): .getFile(dialog)
            case .put(let dialog): .putFile(dialog)
            }
        }

        var button: (title: String, isEnabled: Bool) {
            switch self {
            case .get(let dialog): (dialog.actionButtonTitle, dialog.isActionButtonEnabled)
            case .put(let dialog): (dialog.actionButtonTitle, dialog.isActionButtonEnabled)
            }
        }

        mutating func act() throws(MacError) -> FilePickerStep<NavReplyRecord> {
            switch self {
            case .get(var dialog):
                let step = try dialog.open()
                self = .get(dialog)
                return step
            case .put(var dialog):
                let step = try dialog.save()
                self = .put(dialog)
                return step
            }
        }
    }

    /// Items that are no item of the dialog: the arrow keys, and a letter typed at the list.
    private static let upArrow = 1000, downArrow = 1001
    static let typedAtList = 1002
    /// Two clicks no further apart than this, in ticks, are a double click.
    private static let doubleClickTicks: UInt32 = 32

    /// Shows the dialog and follows it to its reply: nil with no input to come.
    mutating func run(_ picker: inout NavigationPicker) throws(MacError) -> NavReplyRecord? {
        let layout = picker.layout
        guard let listBox = layout.item(NavDialogItem.fileList)?.bounds,
              let place = layout.item(NavDialogItem.pathPopUp)?.bounds else { throw .parameter }
        let title = Array((MacRoman.encode(layout.title) ?? []).prefix(255))
        // movableDBoxProc.
        let window = try makeDialogWindow(bounds: layout.bounds, position: 0x300A, procID: 5,
                                          title: [UInt8(title.count)] + title, isVisible: false, items: layout.items)
        guard window != 0 else { throw .memoryFull }
        defer { disposeDialogWindow(window) }
        var box = listBox
        box.right -= 15
        let bar = Rect(top: listBox.top, left: box.right - 1, bottom: listBox.bottom, right: listBox.right)
        let scrollBar = try newScrollBar(bar, in: window)
        dialogWindows[window]?.items[Int(NavDialogItem.fileList) - 1].bounds = box
        dialogWindows[window]?.items.append(GuestDialogWindow.Item(kind: .control, isEnabled: true, bounds: bar, handle: scrollBar))
        let scrollItem = layout.items.count + 1
        dialogWindows[window]?.scrollBar = scrollItem - 1
        dialogWindows[window]?.arrowItems = (Self.upArrow, Self.downArrow)
        var list = GuestFileList(box: box, place: place)
        var isShown = false
        var first = 0
        var clicked: (index: Int, when: UInt32)?
        var typed: (text: String, when: UInt32)?

        /// Writes what the model shows into the dialog; `follows` to scroll to what is chosen.
        func refresh(_ runtime: inout ToolboxRuntime, _ picker: NavigationPicker, follows: Bool) throws(MacError) {
            let browser = picker.browser, visible = list.visibleRows
            if follows, let chosen = browser.selection.first {
                if chosen < first { first = chosen }
                if chosen >= first + visible { first = chosen - visible + 1 }
            }
            let last = max(0, browser.entries.count - visible)
            first = max(0, min(first, last))
            _ = runtime.toolbox("SetControlMaximum", [scrollBar, UInt32(min(last, 0x7FFF))])
            _ = runtime.toolbox("SetControlValue", [scrollBar, UInt32(min(first, 0x7FFF))])
            list.placeName = MacRoman.encode(browser.pathMenu.first?.name ?? "") ?? []
            let selection = Set(browser.selection)
            list.rows = browser.entries.indices.dropFirst(first).prefix(visible).map { index in
                let entry = browser.entries[index]
                let date = try? browser.fileSystem.catalogInfo(at: entry.path).contentModified
                return GuestFileList.Row(name: MacRoman.encode(entry.name) ?? [], date: date.map(GuestFileList.text) ?? [],
                                         isFolder: entry.isContainer, isEnabled: entry.isEnabled, isSelected: selection.contains(index))
            }
            runtime.dialogWindows[window]?.fileList = list
            // The default button says what it would do, and is dim with nothing to do.
            let button = picker.button
            if let control = runtime.dialogWindows[window]?.items[0].handle {
                let title = Array((MacRoman.encode(button.title) ?? []).prefix(63))
                let scratch = runtime.heap.newPointer(size: 64, clear: true)
                guard scratch != 0 else { throw .memoryFull }
                defer { runtime.heap.disposePointer(scratch) }
                try runtime.heap.memory.write([UInt8(title.count)] + title, at: scratch)
                _ = runtime.toolbox("SetControlTitle", [control, scratch])
                _ = runtime.toolbox("HiliteControl", [control, button.isEnabled ? 0 : 255])
            }
            runtime.dialogWindows[window]?.items[0].isEnabled = button.isEnabled
            runtime.dialogWindows[window]?.needsDraw = true
        }

        try refresh(&self, picker, follows: true)
        while true {
            if !isShown {
                isShown = true
                _ = toolbox("ShowWindow", [window])
            }
            guard let item = try modalDialog(window), let dialog = dialogWindows[window] else { return nil }
            var step = FilePickerStep<NavReplyRecord>.idle
            var follows = true
            do throws(MacError) {
                switch item {
                // Before the save dialog's items, whose numbers an open dialog's scroll bar can have.
                case scrollItem:
                    guard let record = controls.record(of: scrollBar, heap) else { break }
                    let page = max(1, list.visibleRows - 1)
                    switch dialog.part {
                    case 20: first -= 1
                    case 21: first += 1
                    case 22: first -= page
                    case 23: first += page
                    default: first = Int(record.value)
                    }
                    (follows, step) = (false, .navigated)
                case Int(NavDialogItem.actionButton):
                    step = try picker.act()
                case Int(NavDialogItem.cancelButton):
                    return .canceled
                case Int(NavDialogItem.fileList):
                    guard let click = dialog.click, let row = list.row(at: click.point),
                          picker.browser.entries.indices.contains(first + row) else { break }
                    let index = first + row
                    // Shift or Command adds to what is chosen.
                    let extends = click.modifiers & 0x0300 != 0
                    let isDouble = !extends && clicked.map { $0.index == index && click.when &- $0.when <= Self.doubleClickTicks } ?? false
                    clicked = (index, click.when)
                    try picker.browser.select(index, extending: extends)
                    step = isDouble ? try picker.act() : .navigated
                case Int(NavDialogItem.pathPopUp):
                    guard let content = windows?.content(of: window) else { break }
                    let places = picker.browser.pathMenu
                    let menu = Menu(menuID: 0, title: "")
                    for place in places {
                        menu.append(MenuItem(text: PascalString(bytes: Array((MacRoman.encode(place.name) ?? []).prefix(255)))))
                    }
                    guard let chosen = popUp(menu, over: place.offsetBy(dh: content.left, dv: content.top), value: 1) else { break }
                    try picker.browser.choosePathMenuItem(chosen - 1)
                    first = 0
                    step = .navigated
                case Int(NavDialogItem.newFolderButton):
                    guard case .put(var put) = picker else { break }
                    guard let name = try askFolderName() else { return nil }
                    guard !name.isEmpty else { break }
                    step = try put.newFolder(named: name)
                    picker = .put(put)
                case Int(NavDialogItem.fileName):
                    // The name as it is now; one no file could have isn't taken.
                    guard case .put(var put) = picker else { break }
                    try put.setFileName(MacRoman.decode(try text(of: dialog.items[item - 1].handle)))
                    picker = .put(put)
                    step = .navigated
                case Self.upArrow, Self.downArrow:
                    _ = picker.browser.selectNext(forward: item == Self.downArrow)
                    step = .navigated
                case Self.typedAtList:
                    guard let key = dialog.typed else { break }
                    let letter = MacRoman.decode([key.character])
                    let isMore = typed.map { key.when &- $0.when <= Self.doubleClickTicks * 2 } ?? false
                    typed = (isMore ? (typed?.text ?? "") + letter : letter, key.when)
                    _ = picker.browser.select(typing: typed?.text ?? letter)
                    step = .navigated
                default: break
                }
                if case .confirmReplace(let file) = step, case .put(var put) = picker {
                    // The file is there already: it is replaced only when the program's user says so.
                    let name = MacRoman.decode(file.name.bytes)
                    guard let answer = try confirm("\"\(name)\" already exists. Do you want to replace it?",
                                                   yes: "Replace") else { return nil }
                    step = try put.confirmReplace(answer)
                    picker = .put(put)
                    dialogWindows[window]?.needsDraw = true
                }
            } catch {
                // What can't be done, a name no file could have for one, leaves the dialog as it was.
                step = .idle
            }
            switch step {
            case .finished(let reply): return reply
            case .navigated: try refresh(&self, picker, follows: follows)
            default: break
            }
        }
    }

    private mutating func newScrollBar(_ bounds: Rect, in window: UInt32) throws(MacError) -> UInt32 {
        let scratch = heap.newPointer(size: 80, clear: true)
        guard scratch != 0 else { throw .memoryFull }
        defer { heap.disposePointer(scratch) }
        try heap.memory.write(GuestPortCodec.bytes(bounds), at: scratch)
        // NewControl's ninth argument, the reference constant, is on the stack.
        guard let control = toolbox("NewControl", [window, scratch, scratch &+ 8, 1, 0, 0, 0, 16], stack: scratch &+ 16 &- 56),
              control != 0 else { throw .memoryFull }
        return control
    }

    /// Asks for a new folder's name: empty when it is canceled, nil with no input to come.
    private mutating func askFolderName() throws(MacError) -> String? {
        let layout = NavDialogLayout.newFolderName()
        let window = try makeDialogWindow(bounds: layout.bounds, position: 0x300A, isVisible: true, items: layout.items)
        guard window != 0 else { throw .memoryFull }
        defer { disposeDialogWindow(window) }
        dialogWindows[window]?.isShaded = true
        while true {
            guard let item = try modalDialog(window) else { return nil }
            switch Int16(item) {
            case NavNewFolderItem.cancelButton: return ""
            case NavNewFolderItem.createButton:
                guard let field = dialogWindows[window]?.items[Int(NavNewFolderItem.name) - 1] else { return "" }
                return MacRoman.decode(try text(of: field.handle))
            default: break
            }
        }
    }
}
